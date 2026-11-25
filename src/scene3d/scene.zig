//! A flat node table: parent index, local TRS, world matrix, dirty flag. Capacity is fixed at `init`; nothing allocates
//! afterwards, so a frame's `update` is a single linear pass with no allocation.
//!
//! A node's parent always has a smaller index than the node (the order `add` and `instantiate` produce), so one pass in
//! index order sees every parent before its children. Nodes are never removed individually; `clear` empties the table.

const std = @import("std");
const m = @import("math.zig");
const Vec3 = m.Vec3;
const Mat4 = m.Mat4;
const Trs = m.Trs;
const gk_mesh = @import("gk_mesh");

pub const none: u32 = 0xFFFF_FFFF;

pub const Error = error{SceneFull};

pub const Scene = struct {
    count: u32 = 0,
    capacity: u32,
    parent: []u32,
    /// Index of the mesh this node draws in the GKMS it was instantiated from, or `none`.
    mesh: []u32,
    local: []Trs,
    world: []Mat4,
    /// The local transform changed since the last `update`.
    dirty: []bool,
    /// After `update`: the world matrix of this node was recomputed in that pass (itself or an ancestor changed).
    moved: []bool,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) std.mem.Allocator.Error!Scene {
        const parent = try allocator.alloc(u32, capacity);
        errdefer allocator.free(parent);
        const mesh = try allocator.alloc(u32, capacity);
        errdefer allocator.free(mesh);
        const local = try allocator.alloc(Trs, capacity);
        errdefer allocator.free(local);
        const world = try allocator.alloc(Mat4, capacity);
        errdefer allocator.free(world);
        const dirty = try allocator.alloc(bool, capacity);
        errdefer allocator.free(dirty);
        const moved = try allocator.alloc(bool, capacity);
        return .{ .capacity = capacity, .parent = parent, .mesh = mesh, .local = local, .world = world, .dirty = dirty, .moved = moved };
    }

    pub fn deinit(s: *Scene, allocator: std.mem.Allocator) void {
        allocator.free(s.parent);
        allocator.free(s.mesh);
        allocator.free(s.local);
        allocator.free(s.world);
        allocator.free(s.dirty);
        allocator.free(s.moved);
        s.* = undefined;
    }

    pub fn clear(s: *Scene) void {
        s.count = 0;
    }

    /// Adds a node under `parent` (`null` for a root) and returns its index. A non-finite transform is stored as identity.
    pub fn add(s: *Scene, parent: ?u32, trs: Trs) Error!u32 {
        if (parent) |p| std.debug.assert(p < s.count);
        if (s.count == s.capacity) return error.SceneFull;
        const i = s.count;
        s.count += 1;
        s.parent[i] = parent orelse none;
        s.mesh[i] = none;
        s.local[i] = if (trs.isFinite()) trs else Trs.identity;
        s.world[i] = Mat4.identity;
        s.dirty[i] = true;
        s.moved[i] = false;
        return i;
    }

    /// Adds the node hierarchy of a baked mesh under `parent` and returns the index of its first node (its first root).
    /// All or nothing: when the table lacks room for every node nothing is added.
    pub fn instantiate(s: *Scene, parent: ?u32, asset: gk_mesh.Mesh) Error!u32 {
        if (parent) |p| std.debug.assert(p < s.count);
        if (asset.node_count > s.capacity - s.count) return error.SceneFull;
        const base = s.count;
        var i: u32 = 0;
        while (i < asset.node_count) : (i += 1) {
            const n = asset.node(i);
            const p: ?u32 = if (n.parent) |q| base + q else parent;
            const idx = s.add(p, .{
                .translation = Vec3.init(n.translation[0], n.translation[1], n.translation[2]),
                .rotation = m.Quat.init(n.rotation[0], n.rotation[1], n.rotation[2], n.rotation[3]),
                .scale = Vec3.init(n.scale[0], n.scale[1], n.scale[2]),
            }) catch unreachable;
            if (n.mesh) |mi| s.mesh[idx] = mi;
        }
        return base;
    }

    pub fn setLocal(s: *Scene, i: u32, trs: Trs) void {
        std.debug.assert(i < s.count);
        if (!trs.isFinite()) return;
        s.local[i] = trs;
        s.dirty[i] = true;
    }

    pub fn setTranslation(s: *Scene, i: u32, t: Vec3) void {
        std.debug.assert(i < s.count);
        if (!t.isFinite()) return;
        s.local[i].translation = t;
        s.dirty[i] = true;
    }

    pub fn setRotation(s: *Scene, i: u32, q: m.Quat) void {
        std.debug.assert(i < s.count);
        if (!q.isFinite()) return;
        s.local[i].rotation = q.normalize();
        s.dirty[i] = true;
    }

    pub fn setScale(s: *Scene, i: u32, v: Vec3) void {
        std.debug.assert(i < s.count);
        if (!v.isFinite()) return;
        s.local[i].scale = v;
        s.dirty[i] = true;
    }

    /// Recomputes the world matrix of every node whose local transform, or an ancestor's, changed since the last call.
    /// Returns how many were recomputed. `moved[i]` tells which.
    pub fn update(s: *Scene) u32 {
        var n: u32 = 0;
        for (0..s.count) |i| {
            const p = s.parent[i];
            const stale = s.dirty[i] or (p != none and s.moved[p]);
            s.moved[i] = stale;
            if (!stale) continue;
            const l = s.local[i].toMat4();
            s.world[i] = if (p == none) l else s.world[p].mul(l);
            s.dirty[i] = false;
            n += 1;
        }
        return n;
    }

    pub fn worldPosition(s: *const Scene, i: u32) Vec3 {
        std.debug.assert(i < s.count);
        return Vec3.init(s.world[i].m[12], s.world[i].m[13], s.world[i].m[14]);
    }
};
