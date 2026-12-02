//! Walks the containers of a World: the memory report the profiler reads, and release of runtime-capacity storage.

const std = @import("std");
const registry = @import("registry.zig");
const schema = @import("schema.zig");
const codec = @import("codec.zig");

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
        .@"union" => {
            codec.assertValid(T, v); // an undefined tag is illegal behaviour in the switch below (GKIT-63)
            switch (v.*) {
                inline else => |*p, tag| walk(@TypeOf(p.*), p, join(path, @tagName(tag)), ctx),
            }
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
/// pre-tick copy, GKIT-D69). An optional or union holding containers copies into what `dst` holds while the presence or
/// tag is the same, and is released and copied fresh when it changes. After `OutOfMemory` `dst` owns all its storage
/// but holds a partial copy.
pub fn copy(gpa: std.mem.Allocator, dst: anytype, src: anytype) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    try copyOf(World, false, gpa, dst, src);
}

/// `copy`, all or nothing: on `OutOfMemory` `dst` is exactly as it was. Same contract otherwise (two Worlds of the same
/// type, `dst` keeps its address). When no runtime capacity differs and every optional and union holding runtime
/// containers has the same presence or tag, `copy` would reuse `dst`'s storage: this is then exactly `copy`, allocates
/// nothing and cannot fail. Otherwise every allocation comes first, into a scratch World made like `src`; `dst`'s
/// storage is released and the scratch swapped in only after they all succeeded. The peak is then `dst` plus one `src`.
/// This is the live World's rewind: a ring image copied back in place (D1).
pub fn copyWhole(gpa: std.mem.Allocator, dst: anytype, src: anytype) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    if (comptime !hasRuntime(World)) return copyOf(World, false, gpa, dst, src) catch unreachable;
    if (!needsAlloc(World, dst, src)) return copyOf(World, false, gpa, dst, src) catch unreachable; // reuses `dst`'s storage

    const scratch = try gpa.create(World);
    defer gpa.destroy(scratch);
    scratch.* = .{};
    copyOf(World, false, gpa, scratch, src) catch |err| {
        releaseRuntime(gpa, scratch);
        return err;
    };
    releaseRuntime(gpa, dst);
    // A byte copy, not `dst.* = scratch.*`: a Debug build copies an aggregate through a World-sized stack temporary.
    // `dst` now owns the scratch World's storage, so the scratch is destroyed without releasing it.
    @memcpy(std.mem.asBytes(dst), std.mem.asBytes(scratch));
}

/// True when `T` holds a runtime-capacity container anywhere inside.
fn hasRuntime(comptime T: type) bool {
    @setEvalBranchQuota(1_000_000);
    return comptime switch (@typeInfo(T)) {
        .array => |a| hasRuntime(a.child),
        .optional => |o| hasRuntime(o.child),
        .@"struct" => |s| blk: {
            if (registry.isContainer(T)) break :blk T.runtime_capacity;
            for (s.field_types, s.field_attrs) |FT, attr| if (!attr.@"comptime" and hasRuntime(FT)) break :blk true;
            break :blk false;
        },
        .@"union" => |u| blk: {
            for (u.field_types) |FT| if (hasRuntime(FT)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// Whether `copyOf(T, false, ..)` of `src` over `dst` may allocate: it pairs exactly as `copyOf` does. A runtime
/// container whose capacity differs reallocates; an optional or union whose presence or tag differs is released and
/// copied fresh.
fn needsAlloc(comptime T: type, dst: *const T, src: *const T) bool {
    if (comptime !hasRuntime(T)) return false;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) return dst.capacity() != src.capacity();
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (needsAlloc(FT, &@field(dst.*, name), &@field(src.*, name))) return true;
            }
            return false;
        },
        .array => |a| {
            for (dst, src) |*d, *sv| if (needsAlloc(a.child, d, sv)) return true;
            return false;
        },
        .optional => |o| {
            if ((dst.* == null) != (src.* == null)) return true;
            if (dst.*) |*d| return needsAlloc(o.child, d, &src.*.?);
            return false;
        },
        .@"union" => {
            if (std.meta.activeTag(dst.*) != std.meta.activeTag(src.*)) return true;
            switch (dst.*) {
                inline else => |*d, tag| return needsAlloc(@TypeOf(d.*), d, &@field(src.*, @tagName(tag))),
            }
        },
        else => return false,
    }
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
                // The same presence or tag: copy into what `dst` holds, so its containers keep their storage.
                const kept = switch (@typeInfo(T)) {
                    .optional => (dst.* == null) == (src.* == null),
                    .@"union" => std.meta.activeTag(dst.*) == std.meta.activeTag(src.*),
                    else => unreachable,
                };
                if (kept) {
                    switch (@typeInfo(T)) {
                        .optional => |o| if (dst.*) |*d| try copyOf(o.child, false, gpa, d, &src.*.?),
                        .@"union" => switch (dst.*) {
                            inline else => |*d, tag| try copyOf(@TypeOf(d.*), false, gpa, d, &@field(src.*, @tagName(tag))),
                        },
                        else => unreachable,
                    }
                    return;
                }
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
    try startLikeOf(World, gpa, dst, src);
}

/// How a restore fills what the image lacks from the World it restores over (`RestoreOptions.lacking`).
pub const Lacking = enum {
    /// Runtime-capacity containers the image lacks (a field added since the save, an array element past the saved
    /// length, a member `.default` reset) start empty at the live container's capacity; every other value the image
    /// lacks takes its default. Exact for a rewind or `snapshot load`.
    start_like,
    /// GKIT-D82, the live restart ("start, then restore"): the image overwrites only what it holds. A field or array
    /// element it lacks takes the live World's value, containers moved over with their storage and rows; a runtime
    /// container it holds but saved unstarted is the live one, and one saved smaller than the live one is read into
    /// the live capacity. Inside an optional or a union this holds only when the live World has it present with the
    /// same tag; otherwise, and inside packed structs and flags, an added field takes its default. A value `.default`
    /// reset keeps its default plain data and empty comptime-capacity containers, but takes the live World's runtime
    /// containers and the fields added since the save.
    take,
};

fn startLikeOf(comptime T: type, gpa: std.mem.Allocator, dst: *T, src: *const T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                // Only an unstarted one: a member reset in some instances (`Member.reset`) also has instances the read started.
                if (comptime T.runtime_capacity) if (src.capacity() > 0 and dst.capacity() == 0) try dst.start(gpa, src.capacity());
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

/// After a restore has read an image into `dst` (a fresh World), fill what the image lacks from `src` (the live World)
/// as `how` says (`Lacking`). The containers the image holds were allocated once by the read, at their saved capacity.
/// `node` is the image's type tree for `dst`, resolved by that read. `.start_like` does not pair optionals and unions;
/// `.take` pairs those present on both sides with the same tag. Under `.take` every allocation comes first, then the
/// moves, which cannot fail: a restore that fails here leaves `src` whole.
pub fn startLacking(gpa: std.mem.Allocator, node: *const schema.Node, dst: anytype, src: anytype, comptime how: Lacking) std.mem.Allocator.Error!void {
    const World = @typeInfo(@TypeOf(dst)).pointer.child;
    switch (how) {
        .start_like => try startLackingOf(World, gpa, node, dst, src),
        .take => {
            try growHeld(World, gpa, dst, src);
            takeLacking(World, node, dst, src);
        },
    }
}

fn heldMember(node: *const schema.Node, fi: usize) ?*const schema.Member {
    for (node.members) |*m| {
        if (m.slot == fi) return m;
    }
    return null;
}

fn startLackingOf(comptime T: type, gpa: std.mem.Allocator, node: *const schema.Node, dst: *T, src: *const T) std.mem.Allocator.Error!void {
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
                if (heldMember(node, fi)) |m| {
                    if (m.reset) try startLikeOf(FT, gpa, d, sv) else try startLackingOf(FT, gpa, m.node.?, d, sv);
                } else try startLikeOf(FT, gpa, d, sv);
            }
        },
        .array => |a| {
            std.debug.assert(node.kind == .array and node.len <= a.len);
            for (0..a.len) |i| {
                if (i < node.len) try startLackingOf(a.child, gpa, node.child.?, &dst[i], &src[i]) else try startLikeOf(a.child, gpa, &dst[i], &src[i]);
            }
        },
        else => {},
    }
}

/// `.take`, first pass: a runtime container the read started at a capacity below the live one's is regrown to the live
/// capacity (what `start` sized it to), keeping the rows read. Needs no schema: whatever the image lacks is still
/// unstarted here, so only containers the image holds grow, in every instance (`Member.reset` is per member, not per
/// instance). Optionals present on both sides and unions with the same tag are paired. Not charged to the restore
/// budget: the size is not image state.
fn growHeld(comptime T: type, gpa: std.mem.Allocator, dst: *T, src: *const T) std.mem.Allocator.Error!void {
    if (comptime !registry.hasContainer(T)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                if (comptime T.runtime_capacity) if (dst.capacity() > 0 and dst.capacity() < src.capacity()) {
                    dst.resize(gpa, src.capacity()) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.CapacityExceeded => unreachable, // the rows fit the smaller capacity
                    };
                };
                return;
            }
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime" or !registry.hasContainer(FT)) continue;
                try growHeld(FT, gpa, &@field(dst.*, name), &@field(src.*, name));
            }
        },
        .array => |a| for (0..a.len) |i| try growHeld(a.child, gpa, &dst[i], &src[i]),
        .optional => |o| if (dst.*) |*d| if (src.*) |*sv| try growHeld(o.child, gpa, d, sv),
        .@"union" => if (std.meta.activeTag(dst.*) == std.meta.activeTag(src.*)) switch (dst.*) {
            inline else => |*d, tag| try growHeld(@TypeOf(d.*), gpa, d, &@field(src.*, @tagName(tag))),
        },
        else => {},
    }
}

/// The node a `.take` walk can follow for a struct or array of type `T`: matched by the read. A member some instance
/// failed to read (`Member.reset`) may have a node of another kind, or one no instance resolved; then only the
/// unstarted runtime containers are taken.
fn followable(comptime T: type, node: ?*const schema.Node) ?*const schema.Node {
    const n = node orelse return null;
    return switch (@typeInfo(T)) {
        .@"struct" => if (n.kind == .@"struct" and n.resolved) n else null,
        .array => |a| if (n.kind == .array and n.len <= a.len and n.child != null) n else null,
        else => n,
    };
}

/// `.take`, second pass (no allocation): what the image lacks comes from `src`; see `Lacking.take`. A struct read as
/// unchanged (`node.same`) lacks nothing; ids, text, flags and packed structs are read whole. Optionals present on
/// both sides and unions with the same tag are paired; a payload the live World does not have keeps its defaults.
fn takeLacking(comptime T: type, node: ?*const schema.Node, dst: *T, src: *T) void {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (comptime registry.isContainer(T)) {
                // Saved unstarted (capacity 0), or reset: the live one, as `start` made it.
                if (comptime T.runtime_capacity) if (dst.capacity() == 0 and src.capacity() > 0) move(T, dst, src);
                return;
            }
            if (comptime registry.tagOf(T) != .@"struct" or s.layout == .@"packed") return;
            if (followable(T, node)) |n| {
                if (n.same) return;
                inline for (s.field_names, s.field_types, s.field_attrs, 0..) |name, FT, attr, fi| {
                    if (comptime attr.@"comptime") continue;
                    const d = &@field(dst.*, name);
                    const sv = &@field(src.*, name);
                    // A reset member is walked too: its instances that read fine get the live World's added fields.
                    if (heldMember(n, fi)) |m| takeLacking(FT, m.node, d, sv) else move(FT, d, sv);
                }
            } else inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime" or !registry.hasContainer(FT)) continue;
                takeLacking(FT, null, &@field(dst.*, name), &@field(src.*, name));
            }
        },
        .array => |a| {
            if (followable(T, node)) |n| {
                if (n.same) return;
                for (0..a.len) |i| {
                    if (i < n.len) takeLacking(a.child, n.child, &dst[i], &src[i]) else move(a.child, &dst[i], &src[i]);
                }
            } else if (comptime registry.hasContainer(a.child)) {
                for (0..a.len) |i| takeLacking(a.child, null, &dst[i], &src[i]);
            }
        },
        .optional => |o| if (dst.*) |*d| if (src.*) |*sv| {
            // A `?X` field over an image's plain `X` is read against `X` (codec `convertInto`).
            const payload: ?*const schema.Node = if (node) |n| (if (n.kind == .optional) n.child else n) else null;
            takeLacking(o.child, payload, d, sv);
        },
        .@"union" => if (std.meta.activeTag(dst.*) == std.meta.activeTag(src.*)) switch (dst.*) {
            inline else => |*d, tag| takeLacking(@TypeOf(d.*), variantNode(node, @tagName(tag)), d, &@field(src.*, @tagName(tag))),
        },
        else => {},
    }
}

fn variantNode(node: ?*const schema.Node, name: []const u8) ?*const schema.Node {
    const n = node orelse return null;
    if (n.kind != .@"union") return null;
    for (n.members) |m| if (std.mem.eql(u8, m.name, name)) return m.node;
    return null;
}

/// Move `src`'s value into `dst` (which owns no storage), containers with their storage; `src`'s runtime containers
/// are left empty, so releasing `src` afterwards frees nothing `dst` holds. Byte copies: a Debug build copies an
/// aggregate through a stack temporary.
fn move(comptime T: type, dst: *T, src: *T) void {
    if (comptime registry.hasContainer(T)) assertUnstarted(dst);
    @memcpy(std.mem.asBytes(dst), std.mem.asBytes(src));
    if (comptime registry.hasContainer(T)) {
        var f: Forget = .{};
        walk(T, src, "", &f);
    }
}
