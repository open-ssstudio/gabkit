const std = @import("std");
const ui = @import("gk_ui");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    try rejectNativeSources(init.io, a, args[2]);
    const argv = try a.alloc([]const u8, args.len - 1);
    argv[0..4].* = .{ args[1], args[3], "-o", args[4] };
    for (args[6..], argv[4 .. argv.len - 1]) |arg, *dest| dest.* = arg;
    argv[argv.len - 1] = "--summary";
    var child = try std.process.spawn(init.io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const result = try child.wait(init.io);
    if (result != .exited or result.exited != 0) return error.GumImportFailed;

    // The build overlays these documents on a copy of the Gum tree.
    // Rewrite the asset root so the resulting paths are package-relative and cache-independent.
    const dir = try std.Io.Dir.cwd().openDir(init.io, args[4], .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walk(init.gpa);
    defer walk.deinit();
    while (try walk.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ui.zon")) continue;
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const temp = arena.allocator();
        const data = try dir.readFileAlloc(init.io, entry.path, temp, .limited(64 << 20));
        var diag: ui.zon.Diagnostics = .{ .arena = temp };
        var doc = try ui.zon.parse(init.gpa, entry.path, try temp.dupeSentinel(u8, data, 0), &diag);
        doc.asset_root = args[5];
        const normalized = try ui.zon.writeAlloc(temp, doc);
        try dir.writeFile(init.io, .{ .sub_path = entry.path, .data = normalized });
    }
}

fn rejectNativeSources(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walk = try dir.walk(allocator);
    defer walk.deinit();
    while (try walk.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".ui.zon")) continue;
        std.log.err("addUiBake cannot mix a .gumx import with native UI source {s}", .{entry.path});
        return error.MixedGumAndNativeUi;
    }
}
