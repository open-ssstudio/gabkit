//! The World as the dev tools see it: a table of functions the game's engine Loop installs (`engine/world_agent.zig`),
//! so the console and the World panel read and write the World by path without knowing its type. Paths and value
//! conversion are `gk_world.path` (docs/world.md "Paths"). Everything runs on the host thread at the frame boundary.
const std = @import("std");
const world_path = @import("gk_world").path;

pub const Entry = world_path.Entry;
pub const Listing = world_path.Listing;
pub const Diag = world_path.Diag;
pub const Error = world_path.Error;
const Writer = std.Io.Writer;

pub const Source = struct {
    userdata: ?*anyopaque,
    /// The children of a node from `offset`, at most `out.len` (the World panel's page).
    list: *const fn (?*anyopaque, path: []const u8, offset: u32, out: []Entry, d: *Diag) Error!Listing,
    /// The value at a path as JSON.
    get: *const fn (?*anyopaque, path: []const u8, w: *Writer, d: *Diag) Error!void,
    /// Writes a field; `value` is a number, a bool, an enum name or quoted text.
    set: *const fn (?*anyopaque, path: []const u8, value: []const u8, d: *Diag) Error!void,
    /// Adds a row to a table or list from JSON (empty is a default row); writes `{"id":"units#12@3"}`.
    spawn: *const fn (?*anyopaque, table: []const u8, json: []const u8, w: *Writer, d: *Diag) Error!void,
    despawn: *const fn (?*anyopaque, path: []const u8, d: *Diag) Error!void,
};

/// A source over a World the caller keeps at a stable address: for a host that has the World (not the engine Loop, which
/// installs its own over its core) and for tests.
pub fn of(comptime W: type, world: *W) Source {
    const B = struct {
        fn w(userdata: ?*anyopaque) *W {
            return @ptrCast(@alignCast(userdata));
        }
        fn list(u: ?*anyopaque, p: []const u8, offset: u32, out: []Entry, d: *Diag) Error!Listing {
            return world_path.list(w(u), p, offset, out, d);
        }
        fn get(u: ?*anyopaque, p: []const u8, out: *Writer, d: *Diag) Error!void {
            return world_path.get(w(u), p, out, d);
        }
        fn set(u: ?*anyopaque, p: []const u8, value: []const u8, d: *Diag) Error!void {
            return world_path.set(w(u), p, value, d);
        }
        fn spawn(u: ?*anyopaque, table: []const u8, json: []const u8, out: *Writer, d: *Diag) Error!void {
            var scratch: [8192]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&scratch);
            return world_path.spawn(w(u), table, json, fba.allocator(), out, d);
        }
        fn despawn(u: ?*anyopaque, p: []const u8, d: *Diag) Error!void {
            return world_path.despawn(w(u), p, d);
        }
    };
    return .{ .userdata = world, .list = B.list, .get = B.get, .set = B.set, .spawn = B.spawn, .despawn = B.despawn };
}

/// The path one level up: `units#12.flags` is `units#12`, `units#12` is `units`, `units` is the World (empty).
pub fn parent(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) {
        i -= 1;
        switch (path[i]) {
            '.', '#', '[' => return path[0..i],
            else => {},
        }
    }
    return "";
}

/// `path` plus a listing entry's suffix (`.hp`, `#12`, `[3]`) into `buf`; the World's own children drop the dot.
pub fn child(buf: []u8, path: []const u8, suffix: []const u8) ?[]const u8 {
    const piece = if (path.len == 0 and suffix.len != 0 and suffix[0] == '.') suffix[1..] else suffix;
    if (path.len + piece.len > buf.len) return null;
    @memcpy(buf[0..path.len], path);
    @memcpy(buf[path.len..][0..piece.len], piece);
    return buf[0 .. path.len + piece.len];
}

test "parent and child paths" {
    try std.testing.expectEqualStrings("units#12", parent("units#12.flags"));
    try std.testing.expectEqualStrings("units", parent("units#12"));
    try std.testing.expectEqualStrings("", parent("units"));
    try std.testing.expectEqualStrings("grid[4]", parent("grid[4].cost"));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("battle", child(&buf, "", ".battle").?);
    try std.testing.expectEqualStrings("units#3", child(&buf, "units", "#3").?);
    try std.testing.expectEqualStrings("units#3.hp", child(&buf, "units#3", ".hp").?);
}
