const std = @import("std");
const bake = @import("bake.zig");
const outputs = @import("outputs.zig");
const source_io = @import("source.zig");
const Io = std.Io;

const usage =
    \\Usage: gk-loc-bake SOURCE_DIR OUTPUT_DIR [--fallback source|key] [--missing warn|error] [--pseudo] [--length] [--quiet]
    \\
    \\SOURCE_DIR holds Lokate's GabKit-mode output: languages.json, <Table>.csv, dynamic.json, styles.json and
    \\<Table>.links.json. OUTPUT_DIR receives <locale>.gkloc per locale, loc.zig (the generated module) and
    \\missing.txt (every missing cell: table, key, locale).
    \\  --fallback  what a missing cell shows: the source-language text (default) or "#Table.key"
    \\  --missing   report missing cells as warnings (default) or as errors
    \\  --pseudo    also bake a `pseudo` locale (accented Latin, +35% length)
    \\  --length    also bake a `length` locale (the source text padded by 35%, for layout checks)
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
        } else if (std.mem.eql(u8, arg, "--length")) {
            options.length = true;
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

    const loaded = try source_io.load(a, io, dir);

    const out_dir = try cwd.createDirPathOpen(io, args[1], .{});
    defer out_dir.close(io);
    // A failed bake must not leave the previous run's blobs or module next to a fresh missing.txt. Only files the last
    // run's manifest lists are removed, so OUT may hold other files.
    try outputs.removePrevious(a, io, out_dir);
    const stderr = Io.File.stderr();
    var buffer: [4096]u8 = undefined;
    var err_writer = stderr.writer(io, &buffer);
    const w = &err_writer.interface;

    const source = loaded orelse {
        try w.print("error: {s}: languages.json is missing\n", .{args[0]});
        try w.flush();
        return 1;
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
    const blob_names = try a.alloc([]const u8, result.blobs.len);
    for (blob_names, result.blobs) |*n, b| n.* = b.file;
    try outputs.writeManifest(a, io, out_dir, blob_names);
    if (!quiet) {
        try w.print("loc-bake: {d} locale(s), {d} warning(s), {d} missing cell(s)\n", .{ result.blobs.len, result.warnings, result.missing_cells });
        try w.flush();
    }
    return 0;
}
