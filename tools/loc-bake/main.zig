const std = @import("std");
const bake = @import("bake.zig");
const Io = std.Io;

const usage =
    \\Usage: gk-loc-bake SOURCE_DIR OUTPUT_DIR [--fallback source|key] [--missing warn|error] [--pseudo] [--quiet]
    \\
    \\SOURCE_DIR holds Lokate's GabKit-mode output: languages.json, <Table>.csv, dynamic.json, styles.json and
    \\<Table>.links.json. OUTPUT_DIR receives <locale>.gkloc per locale, loc.zig (the generated module) and
    \\missing.txt (every missing cell: table, key, locale).
    \\  --fallback  what a missing cell shows: the source-language text (default) or "#Table.key"
    \\  --missing   report missing cells as warnings (default) or as errors
    \\  --pseudo    also bake a `pseudo` locale (accented Latin, +35% length)
    \\  --quiet     print nothing when the bake succeeds; warnings are only in missing.txt (errors always print)
    \\
;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try Io.File.stdout().writeStreamingAll(init.io, usage);
        return;
    }
    const code = run(a, init.io, args[1..]) catch |err| blk: {
        if (err == error.Usage) Io.File.stderr().writeStreamingAll(init.io, usage) catch {};
        std.log.err("loc-bake: {s}", .{@errorName(err)});
        break :blk @as(u8, if (err == error.Usage) 2 else 1);
    };
    if (code != 0) std.process.exit(code);
}

fn run(a: std.mem.Allocator, io: Io, args: []const [:0]const u8) !u8 {
    if (args.len < 2) return error.Usage;
    var options: bake.Options = .{};
    var quiet = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--pseudo")) {
            options.pseudo = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if (std.mem.eql(u8, arg, "--fallback") and i + 1 < args.len) {
            i += 1;
            options.fallback = if (std.mem.eql(u8, args[i], "source")) .source_language else if (std.mem.eql(u8, args[i], "key")) .key else return error.Usage;
        } else if (std.mem.eql(u8, arg, "--missing") and i + 1 < args.len) {
            i += 1;
            options.missing = if (std.mem.eql(u8, args[i], "warn")) .warn else if (std.mem.eql(u8, args[i], "error")) .err else return error.Usage;
        } else return error.Usage;
    }

    const cwd: Io.Dir = .cwd();
    const dir = try cwd.openDir(io, args[0], .{ .iterate = true });
    defer dir.close(io);

    var tables: std.ArrayList(bake.TableSource) = .empty;
    var links: std.StringHashMapUnmanaged([]const u8) = .empty;
    var languages: ?[]const u8 = null;
    var styles: ?[]const u8 = null;
    var dynamic: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        // Symlinked CSV and JSON files are followed (the read resolves them); directories and the rest are skipped.
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const name = try a.dupe(u8, entry.name);
        if (std.mem.eql(u8, name, "languages.json")) {
            languages = try read(a, io, dir, name);
        } else if (std.mem.eql(u8, name, "styles.json")) {
            styles = try read(a, io, dir, name);
        } else if (std.mem.eql(u8, name, "dynamic.json")) {
            dynamic = try read(a, io, dir, name);
        } else if (std.mem.endsWith(u8, name, ".links.json")) {
            try links.put(a, name[0 .. name.len - ".links.json".len], try read(a, io, dir, name));
        } else if (std.mem.endsWith(u8, name, ".csv")) {
            try tables.append(a, .{ .name = name[0 .. name.len - 4], .csv = try read(a, io, dir, name) });
        }
    }
    var orphans: std.ArrayList([]const u8) = .empty;
    var link_it = links.iterator();
    while (link_it.next()) |kv| {
        var found = false;
        for (tables.items) |*t| if (std.mem.eql(u8, t.name, kv.key_ptr.*)) {
            t.links_json = kv.value_ptr.*;
            found = true;
        };
        if (!found) try orphans.append(a, try std.fmt.allocPrint(a, "{s}.links.json", .{kv.key_ptr.*}));
    }
    std.mem.sort([]const u8, orphans.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);

    try cwd.createDirPath(io, args[1]);
    const out_dir = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer out_dir.close(io);
    // A failed bake must not leave the previous run's blobs or module next to a fresh missing.txt.
    try removeOutputs(a, io, out_dir);
    const stderr = Io.File.stderr();
    var buffer: [4096]u8 = undefined;
    var err_writer = stderr.writer(io, &buffer);
    const w = &err_writer.interface;

    const source: bake.Source = .{
        .languages_json = languages orelse {
            try w.print("error: {s}: languages.json is missing\n", .{args[0]});
            try w.flush();
            return 1;
        },
        .styles_json = styles,
        .dynamic_json = dynamic,
        .tables = tables.items,
        .orphan_links = orphans.items,
    };
    const result = try bake.bake(a, source, options);
    if (!quiet or result.errors != 0) for (result.diags) |d| try d.write(w);
    // The report is written even when the bake fails, so a build can show it.
    try out_dir.writeFile(io, .{ .sub_path = "missing.txt", .data = result.report });
    if (result.errors != 0) {
        try w.print("loc-bake: {d} error(s), {d} warning(s); nothing baked\n", .{ result.errors, result.warnings });
        try w.flush();
        return 1;
    }
    for (result.blobs) |b| try out_dir.writeFile(io, .{ .sub_path = b.file, .data = b.bytes });
    try out_dir.writeFile(io, .{ .sub_path = "loc.zig", .data = result.zig_source });
    if (!quiet) {
        try w.print("loc-bake: {d} locale(s), {d} warning(s), {d} missing cell(s)\n", .{ result.blobs.len, result.warnings, result.missing_cells });
        try w.flush();
    }
    return 0;
}

/// Delete every file a bake writes (`*.gkloc`, `loc.zig`, `missing.txt`) so no failure leaves stale ones behind.
fn removeOutputs(a: std.mem.Allocator, io: Io, dir: Io.Dir) !void {
    var stale: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (std.mem.endsWith(u8, entry.name, ".gkloc") or std.mem.eql(u8, entry.name, "loc.zig") or std.mem.eql(u8, entry.name, "missing.txt"))
            try stale.append(a, try a.dupe(u8, entry.name));
    }
    for (stale.items) |name| dir.deleteFile(io, name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

fn read(a: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, name, a, .limited(256 << 20));
}
