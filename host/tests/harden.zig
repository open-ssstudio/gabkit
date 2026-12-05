//! The check behind `zig build test-harden`: the stripped hardened fixture holds no unsaved World, error or log name, keeps the
//! saved names, and the failures it reports (a panic, a SIGSEGV and a failed callback) decode with `gk-crash` and the unstripped
//! binary to the right error and line, also for log lines that are tail calls or go through a wrapper. A report of another build is
//! refused. Prints the strings and symbol counts of both binaries. Arguments: stripped binary, unstripped binary, gk-crash, fixture
//! source, scratch directory.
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

    try dir.createDirPath(io, scratch);
    const prefs = try std.fmt.allocPrint(a, "{s}/prefs", .{scratch});
    try dir.createDirPath(io, prefs);
    try init.environ_map.put("XDG_DATA_HOME", prefs);
    if (std.c.setrlimit(.CORE, &.{ .cur = 0, .max = 0 }) != 0) return error.DisableCoreDumps;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } };

    const source = try dir.readFileAlloc(io, source_path, a, .limited(1 << 20));
    const panic_line = try markerLine(a, source, "panic");
    const segv_line = try markerLine(a, source, "segv");
    // The log lines of the fixture's functions, all in the reports of a panic and of a SIGSEGV.
    const logged = [_]usize{
        try markerLine(a, source, "tail"),
        try markerLine(a, source, "wrapped"),
        try markerLine(a, source, "switch_a"),
        try markerLine(a, source, "switch_b"),
        try markerLine(a, source, "if_a"),
        try markerLine(a, source, "if_b"),
    };

    const Case = struct { mode: []const u8, error_name: ?[]const u8, line: ?usize };
    const cases = [_]Case{
        .{ .mode = "panic", .error_name = "(error.HardenFixtureUniqueError)", .line = panic_line },
        .{ .mode = "segv", .error_name = null, .line = segv_line },
        // The host's own check of the fixture's invalid config fails it.
        .{ .mode = "callback", .error_name = "(error.InvalidAppConfig)", .line = null },
    };
    for (cases) |case| {
        const mode = case.mode;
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
        if (case.error_name) |name| if (std.mem.indexOf(u8, decoded.stdout, name) == null) {
            std.debug.print("harden: {s}: the decoded report does not name {s}\n{s}", .{ mode, name, decoded.stdout });
            failed = true;
        };
        var expected_lines: std.ArrayList(usize) = .empty;
        if (case.line) |line| {
            try expected_lines.append(a, line);
            try expected_lines.appendSlice(a, &logged);
        }
        for (expected_lines.items) |line| {
            const expected = try std.fmt.allocPrint(a, "harden_fixture.zig:{d})", .{line});
            if (std.mem.indexOf(u8, decoded.stdout, expected) == null) {
                std.debug.print("harden: {s}: the decoded report has nothing at {s}\n{s}", .{ mode, expected, decoded.stdout });
                failed = true;
            }
        }
        try std.Io.File.stdout().writeStreamingAll(io, decoded.stdout);

        if (std.mem.eql(u8, mode, "panic")) {
            // A report of another build is refused: change the first digits of its build ID.
            const marker = "build-id: ";
            const at = (std.mem.indexOf(u8, report, marker) orelse return error.BadReport) + marker.len;
            const tampered = try a.dupe(u8, report);
            tampered[at] = if (tampered[at] == '0') '1' else '0';
            const tampered_path = try std.fmt.allocPrint(a, "{s}/tampered.txt", .{scratch});
            try dir.writeFile(io, .{ .sub_path = tampered_path, .data = tampered });
            const refused = try std.process.run(a, io, .{ .argv = &.{ crash_tool, tampered_path, full_path }, .environ_map = init.environ_map, .timeout = timeout });
            if (refused.term.success() or std.mem.indexOf(u8, refused.stderr, "BuildIdMismatch") == null) {
                std.debug.print("harden: gk-crash accepted a report of another build:\n{s}{s}", .{ refused.stderr, refused.stdout });
                failed = true;
            }
        }
    }
    if (failed) return error.HardenCheckFailed;
    try std.Io.File.stdout().writeStreamingAll(io, "harden: the stripped fixture holds no unsaved name, and its failures decode.\n");
}

/// The line of the fixture's `harden_fixture_<name>_line` marker.
fn markerLine(a: std.mem.Allocator, source: []const u8, name: []const u8) !usize {
    const marker = try std.fmt.allocPrint(a, "// harden_fixture_{s}_line", .{name});
    const at = std.mem.indexOf(u8, source, marker) orelse return error.MissingLineMarker;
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
