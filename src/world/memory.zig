//! Walks the containers of a World: the memory report the profiler reads, and release of runtime-capacity storage.

const std = @import("std");
const registry = @import("registry.zig");

/// One container's footprint. `path` is the dotted field path, e.g. `units` or `battle.bullets`.
pub const Entry = struct {
    path: []const u8,
    /// Column bytes at the current capacity.
    bytes: usize,
    /// Per-row bookkeeping bytes (alive mask, generations, free list, spawn stamps); 0 for a list.
    meta_bytes: usize,
    live: u32,
    capacity: u32,
};

fn join(comptime path: []const u8, comptime name: []const u8) []const u8 {
    return if (path.len == 0) name else path ++ "." ++ name;
}

/// Call `ctx.container(comptime path, container_ptr)` for every container reachable from `v` (a pointer to `T`).
pub fn walk(comptime T: type, v: anytype, comptime path: []const u8, ctx: anytype) void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) return ctx.container(path, v);
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (comptime registry.hasContainer(FT)) walk(FT, &@field(v.*, name), join(path, name), ctx);
            }
        },
        .array => |a| inline for (0..a.len) |i| walk(a.child, &v[i], path ++ std.fmt.comptimePrint("[{d}]", .{i}), ctx),
        .optional => |o| if (v.*) |*p| walk(o.child, p, path ++ ".?", ctx),
        .@"union" => switch (v.*) {
            inline else => |*p, tag| walk(@TypeOf(p.*), p, join(path, @tagName(tag)), ctx),
        },
        else => {},
    }
}

/// Number of containers in `World`, counting every array element.
pub fn containerCount(comptime World: type) usize {
    return comptime countIn(World);
}

fn countIn(comptime T: type) usize {
    if (!registry.hasContainer(T)) return 0;
    return switch (@typeInfo(T)) {
        .@"struct" => |s| blk: {
            if (registry.isContainer(T)) break :blk 1;
            var n: usize = 0;
            for (s.field_types, s.field_attrs) |FT, attr| if (!attr.@"comptime") {
                n += countIn(FT);
            };
            break :blk n;
        },
        .array => |a| a.len * countIn(a.child),
        // Optionals and unions hold at most one active payload at a time; count the largest possible set.
        .optional => |o| countIn(o.child),
        .@"union" => |u| blk: {
            var n: usize = 0;
            for (u.field_types) |FT| n += countIn(FT);
            break :blk n;
        },
        else => 0,
    };
}

const Collect = struct {
    out: []Entry,
    n: usize = 0,

    fn container(self: *Collect, comptime path: []const u8, c: anytype) void {
        if (self.n >= self.out.len) return;
        const st = c.stats();
        self.out[self.n] = .{ .path = path, .bytes = st.bytes, .meta_bytes = st.meta_bytes, .live = st.live, .capacity = st.capacity };
        self.n += 1;
    }
};

/// Fill `out` with one entry per container of the World `world` points to (a pointer, const is fine). Returns the
/// filled prefix; `containerCount(World)` entries are enough for all of them. No allocation.
pub fn report(world: anytype, out: []Entry) []const Entry {
    const World = @typeInfo(@TypeOf(world)).pointer.child;
    var c: Collect = .{ .out = out };
    walk(World, world, "", &c);
    return out[0..c.n];
}

const Release = struct {
    gpa: std.mem.Allocator,

    fn container(self: *Release, comptime _: []const u8, c: anytype) void {
        if (comptime @TypeOf(c.*).runtime_capacity) c.release(self.gpa);
    }
};

/// Free every runtime-capacity container's storage. The World stays valid and unstarted.
pub fn releaseRuntime(gpa: std.mem.Allocator, world: anytype) void {
    const World = @typeInfo(@TypeOf(world)).pointer.child;
    var r: Release = .{ .gpa = gpa };
    walk(World, world, "", &r);
}

const AssertUnstarted = struct {
    fn container(_: *AssertUnstarted, comptime _: []const u8, c: anytype) void {
        if (comptime @TypeOf(c.*).runtime_capacity) std.debug.assert(c.capacity() == 0);
    }
};

/// Assert that no runtime-capacity container reachable from `v` (a pointer) holds storage.
pub fn assertUnstarted(v: anytype) void {
    if (!std.debug.runtime_safety) return;
    var a: AssertUnstarted = .{};
    walk(@typeInfo(@TypeOf(v)).pointer.child, v, "", &a);
}

/// Start every runtime-capacity container of `dst` (a fresh World) like the matching started container of `src`, so a
/// container the image lacks keeps the capacity the live World gave it (one the image has takes the saved capacity).
/// Containers inside optionals and unions are not paired: their presence differs between the two Worlds.
pub fn startLike(gpa: std.mem.Allocator, dst: anytype, src: anytype) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    try startLikeOf(World, gpa, dst, src);
}

fn startLikeOf(comptime T: type, gpa: std.mem.Allocator, dst: *T, src: *const T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                if (comptime T.runtime_capacity) if (src.capacity() > 0) try dst.start(gpa, src.capacity());
                return;
            }
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (comptime registry.hasContainer(FT)) try startLikeOf(FT, gpa, &@field(dst.*, name), &@field(src.*, name));
            }
        },
        .array => |a| for (0..a.len) |i| try startLikeOf(a.child, gpa, &dst[i], &src[i]),
        else => {},
    }
}
