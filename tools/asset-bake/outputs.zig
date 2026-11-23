//! Which files a bake owns in a directory (the output directory and the cache directory each have one). A run
//! writes `asset-bake.outputs` (one relative path per line) and the next run deletes only what that manifest lists and
//! the new run no longer produces, so a directory that also holds other files keeps them. Same idea as
//! `loc-bake.outputs`, with relative paths (`gen/x.zig`) allowed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const manifest_name = "asset-bake.outputs";

/// A path the manifest may list: relative, no empty, `.` or `..` segments, no backslash, no NUL.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/') return false;
    if (std.mem.indexOfAny(u8, name, "\\\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return !std.mem.eql(u8, name, manifest_name);
}

/// The names the previous run listed (empty without a manifest). Invalid lines are dropped.
pub fn readPrevious(a: Allocator, io: Io, dir: Io.Dir) ![]const []const u8 {
    const text = dir.readFileAlloc(io, manifest_name, a, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, "\r ");
        if (validName(name)) try out.append(a, name);
    }
    return out.items;
}

/// Deletes every previously listed file that `keep` (sorted) no longer contains; returns how many went. Deleting a
/// link removes the link, never its target.
pub fn removeStale(io: Io, dir: Io.Dir, previous: []const []const u8, keep: []const []const u8) !u32 {
    var removed: u32 = 0;
    for (previous) |name| {
        if (contains(keep, name)) continue;
        if (!plainParents(io, dir, name)) continue;
        dir.deleteFile(io, name) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        removed += 1;
    }
    return removed;
}

/// True when no directory component of `name` is a symbolic link: a manifest line must never reach outside `dir`
/// through a link that replaced a directory like `gen`.
pub fn plainParents(io: Io, dir: Io.Dir, name: []const u8) bool {
    var end: usize = 0;
    while (std.mem.indexOfScalarPos(u8, name, end, '/')) |slash| {
        const stat = dir.statFile(io, name[0..slash], .{ .follow_symlinks = false }) catch return true; // not there: nothing to delete
        if (stat.kind != .directory) return false;
        end = slash + 1;
    }
    return true;
}

fn contains(sorted: []const []const u8, name: []const u8) bool {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, sorted[mid], name)) {
            .eq => return true,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return false;
}

pub fn write(a: Allocator, io: Io, dir: Io.Dir, names: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    for (names) |name| {
        std.debug.assert(validName(name));
        try out.appendSlice(a, name);
        try out.append(a, '\n');
    }
    try dir.writeFile(io, .{ .sub_path = manifest_name, .data = out.items });
}

pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

test "removeStale deletes only listed files and never follows links" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = tmp.dir;
    for ([_][]const u8{ "a.gkpack", "b.gkpack", "keep.txt", "target" }) |n| try dir.writeFile(io, .{ .sub_path = n, .data = "x" });
    try dir.symLink(io, "target", "link", .{});
    try write(a, io, dir, &.{ "a.gkpack", "b.gkpack", "link" });
    const prev = try readPrevious(a, io, dir);
    try std.testing.expectEqual(@as(usize, 3), prev.len);
    const removed = try removeStale(io, dir, prev, &.{"b.gkpack"});
    try std.testing.expectEqual(@as(u32, 2), removed);
    try dir.access(io, "b.gkpack", .{});
    try dir.access(io, "keep.txt", .{});
    try dir.access(io, "target", .{});
    try std.testing.expectError(error.FileNotFound, dir.access(io, "a.gkpack", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "link", .{}));
}

test "removeStale does not follow a directory link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/x.zig", .data = "keep me" });
    try tmp.dir.createDirPath(io, "out");
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try out.symLink(io, "../elsewhere", "gen", .{});
    try write(a, io, out, &.{"gen/x.zig"});
    const removed = try removeStale(io, out, try readPrevious(a, io, out), &.{});
    try std.testing.expectEqual(@as(u32, 0), removed);
    try tmp.dir.access(io, "elsewhere/x.zig", .{});
}

test "hostile manifest names are ignored" {
    try std.testing.expect(validName("gen/x.zig"));
    try std.testing.expect(!validName("../x"));
    try std.testing.expect(!validName("/etc/passwd"));
    try std.testing.expect(!validName("a//b"));
    try std.testing.expect(!validName("a\\b"));
    try std.testing.expect(!validName(manifest_name));
}
