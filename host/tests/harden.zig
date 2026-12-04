//! The check behind `zig build test-harden`: the stripped hardened fixture holds no unsaved World, error or log name, keeps the
//! saved names, and a failure it reports decodes with `gk-crash` and the unstripped binary. Prints the strings and symbol counts
//! of both binaries. Arguments: stripped binary, unstripped binary, gk-crash, fixture source, scratch directory.
const std = @import("std");

const forbidden = [_][]const u8{
    "unsaved_secret_ticker_h3_fixture", // an unsaved World field
    "hp_unique_crate_hp_h3", // a field of an unsaved table's row
    "unsaved_crates",
    "HardenFixtureUniqueError", // an error name
    "HardenFixtureUniqueTickError",
    "harden fixture unique", // log texts
};
const kept = [_][]const u8{ "saved_counter_h3_fixture", "saved_rows", "saved_row_field_h3_fixture" };

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const stripped_path, const full_path, const crash_tool, const source_path, const scratch = .{ args[1], args[2], args[3], args[4], args[5] };
    const dir = std.Io.Dir.cwd();
    const stripped = try dir.readFileAlloc(io, stripped_path, a, .limited(256 << 20));
    const full = try dir.readFileAlloc(io, full_path, a, .limited(512 << 20));

    var failed = false;
    for (forbidden) |name| {
        if (std.mem.indexOf(u8, stripped, name) != null) {
            std.debug.print("harden: the stripped binary still holds \"{s}\"\n", .{name});
            failed = true;
        }
    }
    for (kept) |name| {
        if (std.mem.indexOf(u8, stripped, name) == null) {
            std.debug.print("harden: the stripped binary lost the saved name \"{s}\"\n", .{name});
            failed = true;
        }
    }
    // The unstripped binary is the mapping: it must still have what the stripped one lost.
    for (forbidden[3..5]) |name| if (std.mem.indexOf(u8, full, name) == null) {
        std.debug.print("harden: the unstripped binary does not hold \"{s}\" (the mapping is empty)\n", .{name});
        failed = true;
    };
    var out: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    try w.print("harden counts: unstripped {d} bytes {d} strings {d} symbols; stripped {d} bytes {d} strings {d} symbols; forbidden names in stripped {d}\n", .{
        full.len,                 countStrings(full),     countSymbols(full),
        stripped.len,             countStrings(stripped), countSymbols(stripped),
        countForbidden(stripped),
    });
    try std.Io.File.stdout().writeStreamingAll(io, w.buffered());
    if (args.len > 7) {
        // The same fixture built without `harden`: what a release build holds today.
        const plain = try dir.readFileAlloc(io, args[6], a, .limited(512 << 20));
        var plain_out: [512]u8 = undefined;
        var pw: std.Io.Writer = .fixed(&plain_out);
        const plain_stripped = try dir.readFileAlloc(io, args[7], a, .limited(512 << 20));
        try pw.print("harden counts: plain {d} bytes {d} strings {d} symbols {d} forbidden names; plain stripped {d} bytes {d} strings {d} forbidden names\n", .{
            plain.len,          countStrings(plain),          countSymbols(plain),            countForbidden(plain),
            plain_stripped.len, countStrings(plain_stripped), countForbidden(plain_stripped),
        });
        try std.Io.File.stdout().writeStreamingAll(io, pw.buffered());
    }

    try dir.createDirPath(io, scratch);
    const prefs = try std.fmt.allocPrint(a, "{s}/prefs", .{scratch});
    try dir.createDirPath(io, prefs);
    try init.environ_map.put("XDG_DATA_HOME", prefs);
    if (std.c.setrlimit(.CORE, &.{ .cur = 0, .max = 0 }) != 0) return error.DisableCoreDumps;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } };

    const source = try dir.readFileAlloc(io, source_path, a, .limited(1 << 20));
    const panic_line = lineOf(source, "harden_fixture_panic_line") orelse return error.MissingLineMarker;

    for ([_][]const u8{ "panic", "callback" }) |mode| {
        const crashed = try std.process.run(a, io, .{ .argv = &.{ stripped_path, mode }, .environ_map = init.environ_map, .timeout = timeout });
        if (crashed.term.success()) {
            std.debug.print("harden: {s} did not fail\n", .{mode});
            return error.ChildDidNotFail;
        }
        const pending = try std.process.run(a, io, .{ .argv = &.{ stripped_path, "pending" }, .environ_map = init.environ_map, .timeout = timeout });
        if (!pending.term.success()) {
            std.debug.print("harden: {s}: no report\n{s}", .{ mode, pending.stderr });
            return error.NoReport;
        }
        const report = pending.stdout;
        const report_path = try std.fmt.allocPrint(a, "{s}/{s}.txt", .{ scratch, mode });
        try dir.writeFile(io, .{ .sub_path = report_path, .data = report });
        if (std.mem.indexOf(u8, report, "HardenFixture") != null or std.mem.indexOf(u8, report, "harden_fixture") != null) {
            std.debug.print("harden: {s}: the report itself names the failure:\n{s}", .{ mode, report });
            failed = true;
        }
        const decoded = try std.process.run(a, io, .{ .argv = &.{ crash_tool, report_path, full_path }, .environ_map = init.environ_map, .timeout = timeout });
        if (!decoded.term.success()) {
            std.debug.print("harden: {s}: gk-crash failed\n{s}{s}", .{ mode, decoded.stderr, report });
            return error.DecodeFailed;
        }
        // The panic unwraps the fixture's own error; the callback fails on the host's check of the fixture's invalid config.
        const expected_error = if (std.mem.eql(u8, mode, "panic")) "(error.HardenFixtureUniqueError)" else "(error.InvalidAppConfig)";
        if (std.mem.indexOf(u8, decoded.stdout, expected_error) == null) {
            std.debug.print("harden: {s}: the decoded report does not name {s}\n{s}", .{ mode, expected_error, decoded.stdout });
            failed = true;
        }
        if (std.mem.eql(u8, mode, "panic")) {
            const expected = try std.fmt.allocPrint(a, "harden_fixture.zig:{d}", .{panic_line});
            if (std.mem.indexOf(u8, decoded.stdout, expected) == null) {
                std.debug.print("harden: panic: the decoded stack has no frame at {s}\n{s}", .{ expected, decoded.stdout });
                failed = true;
            }
        }
        try std.Io.File.stdout().writeStreamingAll(io, decoded.stdout);
    }
    if (failed) return error.HardenCheckFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "harden: the stripped fixture holds no unsaved name, and both failures decode.\n");
}

fn lineOf(source: []const u8, marker: []const u8) ?usize {
    const at = std.mem.indexOf(u8, source, marker) orelse return null;
    return std.mem.count(u8, source[0..at], "\n") + 1;
}

fn countForbidden(bytes: []const u8) usize {
    var n: usize = 0;
    for (forbidden) |name| n += std.mem.count(u8, bytes, name);
    return n;
}

/// Runs of at least four printable ASCII bytes, as `strings` counts them.
fn countStrings(bytes: []const u8) usize {
    var count: usize = 0;
    var run: usize = 0;
    for (bytes) |c| {
        if (c >= 0x20 and c < 0x7f) {
            run += 1;
            if (run == 4) count += 1;
        } else run = 0;
    }
    return count;
}

/// Entries of the `.symtab` section; zero in a stripped file.
fn countSymbols(bytes: []const u8) usize {
    if (bytes.len < 64 or !std.mem.eql(u8, bytes[0..4], "\x7fELF") or bytes[4] != 2) return 0;
    const shoff = std.mem.readInt(u64, bytes[0x28..][0..8], .little);
    const shentsize = std.mem.readInt(u16, bytes[0x3a..][0..2], .little);
    const shnum = std.mem.readInt(u16, bytes[0x3c..][0..2], .little);
    var i: usize = 0;
    while (i < shnum) : (i += 1) {
        const at = shoff + i * shentsize;
        if (at + 64 > bytes.len) return 0;
        const kind = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        if (kind != 2) continue; // SHT_SYMTAB
        const size = std.mem.readInt(u64, bytes[at + 32 ..][0..8], .little);
        const entry = std.mem.readInt(u64, bytes[at + 56 ..][0..8], .little);
        return if (entry == 0) 0 else size / entry;
    }
    return 0;
}
