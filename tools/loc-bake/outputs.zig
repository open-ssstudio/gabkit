//! Which files a bake owns in its output directory. A run writes `loc-bake.outputs` (one blob name per line) and the
//! next run deletes only what that manifest lists plus `loc.zig` and `missing.txt`, so an output directory that also
//! holds another catalog's blobs or unrelated files keeps them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const manifest_name = "loc-bake.outputs";

/// A name the manifest may list: a plain file name ending in `.gkloc`.
pub fn validName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".gkloc") or name.len == ".gkloc".len) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    return std.mem.indexOfScalar(u8, name, 0) == null;
}

/// Delete the previous run's outputs. Without a manifest only `loc.zig` and `missing.txt` go. Deleting a link removes
/// the link, never what it points at.
pub fn removePrevious(a: Allocator, io: Io, dir: Io.Dir) !void {
    const listed: ?[]u8 = dir.readFileAlloc(io, manifest_name, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (listed) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const name = std.mem.trim(u8, line, "\r ");
            if (validName(name)) try deleteIfPresent(io, dir, name);
        }
    }
    for ([_][]const u8{ "loc.zig", "missing.txt", manifest_name }) |name| try deleteIfPresent(io, dir, name);
}

fn deleteIfPresent(io: Io, dir: Io.Dir, name: []const u8) !void {
    dir.deleteFile(io, name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

pub fn writeManifest(a: Allocator, io: Io, dir: Io.Dir, names: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    for (names) |name| {
        std.debug.assert(validName(name));
        try out.appendSlice(a, name);
        try out.append(a, '\n');
    }
    try dir.writeFile(io, .{ .sub_path = manifest_name, .data = out.items });
}

test "a bake removes only what its manifest lists and never follows links" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = tmp.dir;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "en.gkloc", "other.gkloc", "keep.txt", "loc.zig", "missing.txt", "target.gkloc" }) |name|
        try dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    try dir.symLink(io, "target.gkloc", "link.gkloc", .{});

    // No manifest: only loc.zig and missing.txt go.
    try removePrevious(a, io, dir);
    for ([_][]const u8{ "en.gkloc", "other.gkloc", "keep.txt", "target.gkloc", "link.gkloc" }) |name| try dir.access(io, name, .{});
    try std.testing.expectError(error.FileNotFound, dir.access(io, "loc.zig", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "missing.txt", .{}));

    // A manifest lists this bake's blobs; hostile names in it are ignored, and a listed link is unlinked, not followed.
    try dir.writeFile(io, .{ .sub_path = manifest_name, .data = "en.gkloc\n../escape.gkloc\nsub/x.gkloc\nkeep.txt\nlink.gkloc\n" });
    try removePrevious(a, io, dir);
    try std.testing.expectError(error.FileNotFound, dir.access(io, "en.gkloc", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "link.gkloc", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, manifest_name, .{}));
    for ([_][]const u8{ "other.gkloc", "keep.txt", "target.gkloc" }) |name| try dir.access(io, name, .{});
}

test "manifest names" {
    try std.testing.expect(validName("vi-VN.gkloc"));
    try std.testing.expect(!validName("../x.gkloc"));
    try std.testing.expect(!validName("a/b.gkloc"));
    try std.testing.expect(!validName("a\\b.gkloc"));
    try std.testing.expect(!validName("x.txt"));
    try std.testing.expect(!validName(".gkloc"));
}
