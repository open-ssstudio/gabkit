//! Walks the containers of a World: the memory report the profiler reads, and release of runtime-capacity storage.

const std = @import("std");
const registry = @import("registry.zig");
const schema = @import("schema.zig");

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
    @setEvalBranchQuota(1_000_000);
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

/// Make `dst` a copy of `src`, two Worlds of the same type in the same build, without the snapshot codec: plain data
/// as bytes, and each container's rows into `dst`'s own storage, reallocated only where a runtime capacity differs. So
/// repeated copies between the same two Worlds allocate nothing once their capacities match (the live restart's
/// pre-tick copy, GKIT-D69). Optionals and unions that hold containers are copied fresh every time, since what they
/// hold can change. After `OutOfMemory` `dst` owns all its storage but holds a partial copy.
pub fn copy(gpa: std.mem.Allocator, dst: anytype, src: anytype) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    try copyOf(World, false, gpa, dst, src);
}

const Forget = struct {
    fn container(_: *Forget, comptime _: []const u8, c: anytype) void {
        if (comptime @TypeOf(c.*).runtime_capacity) c.* = .{};
    }
};

/// `fresh`: `dst` already holds `src`'s bytes with every runtime container emptied (`Forget`).
fn copyOf(comptime T: type, comptime fresh: bool, gpa: std.mem.Allocator, dst: *T, src: *const T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) {
        if (!fresh) @memcpy(std.mem.asBytes(dst), std.mem.asBytes(src));
        return;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) return dst.copyFrom(gpa, src);
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                try copyOf(FT, fresh, gpa, &@field(dst.*, name), &@field(src.*, name));
            }
        },
        .array => |a| for (dst, src) |*d, *sv| try copyOf(a.child, fresh, gpa, d, sv),
        .optional, .@"union" => {
            if (!fresh) {
                releaseRuntime(gpa, dst);
                @memcpy(std.mem.asBytes(dst), std.mem.asBytes(src));
                // The bytes name `src`'s storage; empty those containers before any allocation can fail.
                var f: Forget = .{};
                walk(T, dst, "", &f);
            }
            switch (@typeInfo(T)) {
                .optional => |o| if (dst.*) |*d| try copyOf(o.child, true, gpa, d, &src.*.?),
                .@"union" => switch (dst.*) {
                    inline else => |*d, tag| try copyOf(@TypeOf(d.*), true, gpa, d, &@field(src.*, @tagName(tag))),
                },
                else => unreachable,
            }
        },
        else => @compileError("memory.copy: unsupported type " ++ @typeName(T)),
    }
}

/// Start every runtime-capacity container of `dst` (a fresh World) like the matching started container of `src`.
/// Containers inside optionals and unions are not paired: their presence differs between the two Worlds.
pub fn startLike(gpa: std.mem.Allocator, dst: anytype, src: anytype) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    try startLikeOf(World, .start_like, gpa, dst, src);
}

/// How a restore fills the runtime-capacity containers the image lacks from the live World (`RestoreOptions.lacking`).
pub const Lacking = enum {
    /// Started empty at the live container's capacity.
    start_like,
    /// The live container itself, its storage and rows, moved over (the live World's is left empty). No allocation.
    take,
};

fn startLikeOf(comptime T: type, comptime how: Lacking, gpa: std.mem.Allocator, dst: *T, src: *T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                // Only an unstarted one: a member reset in some instances (`Member.reset`) also has instances the read started.
                if (comptime T.runtime_capacity) if (src.capacity() > 0 and dst.capacity() == 0) switch (how) {
                    .start_like => try dst.start(gpa, src.capacity()),
                    .take => {
                        @memcpy(std.mem.asBytes(dst), std.mem.asBytes(src));
                        src.* = .{};
                    },
                };
                return;
            }
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (comptime registry.hasContainer(FT)) try startLikeOf(FT, how, gpa, &@field(dst.*, name), &@field(src.*, name));
            }
        },
        .array => |a| for (0..a.len) |i| try startLikeOf(a.child, how, gpa, &dst[i], &src[i]),
        else => {},
    }
}

/// After a restore has read an image into `dst` (a fresh World), fill every runtime-capacity container the image lacks
/// from the matching started container of `src` (the live World), as `how` says: a field added since the save, at any
/// depth, an array element past the image's array length, or a member reset by `on_field_error = .default`. The
/// containers the image holds were allocated once by the read, at their saved capacity, and are left alone. `node` is
/// the image's type tree for `dst`, resolved by that read. As in `startLike`, containers inside optionals and unions are
/// not paired. `.take` allocates nothing, so it cannot fail.
pub fn startLacking(gpa: std.mem.Allocator, node: *const schema.Node, dst: anytype, src: anytype, how: Lacking) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    switch (how) {
        inline else => |h| try startLackingOf(World, h, gpa, node, dst, src),
    }
}

fn startLackingOf(comptime T: type, comptime how: Lacking, gpa: std.mem.Allocator, node: *const schema.Node, dst: *T, src: *T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) return; // in the image
            // The read converted this struct, so its members are matched to fields (`slot`).
            std.debug.assert(node.kind == .@"struct" and node.resolved);
            inline for (s.field_names, s.field_types, s.field_attrs, 0..) |name, FT, attr, fi| {
                if (comptime attr.@"comptime" or !registry.hasContainer(FT)) continue;
                const d = &@field(dst.*, name);
                const sv = &@field(src.*, name);
                const held: ?*const schema.Member = for (node.members) |*m| {
                    if (m.slot == fi) break m;
                } else null;
                if (held) |m| {
                    if (m.reset) try startLikeOf(FT, how, gpa, d, sv) else try startLackingOf(FT, how, gpa, m.node.?, d, sv);
                } else try startLikeOf(FT, how, gpa, d, sv);
            }
        },
        .array => |a| {
            std.debug.assert(node.kind == .array and node.len <= a.len);
            for (0..a.len) |i| {
                if (i < node.len) try startLackingOf(a.child, how, gpa, node.child.?, &dst[i], &src[i]) else try startLikeOf(a.child, how, gpa, &dst[i], &src[i]);
            }
        },
        else => {},
    }
}
