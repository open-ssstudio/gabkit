//! Per-node material parameters (docs/ui-stack.md, "Materials"). A node whose screen file names a material keeps its own
//! copy of the preset's 64-byte parameter block, so changing or animating a value changes that node only (the shared-material
//! mistake of uGUI is not possible). Nodes whose blocks hold the same bytes still draw in one batch.
//!
//! The tree calls `init` when it creates a node; `write` is the one path that changes a block afterwards: `Tree.setMaterialParam`
//! for game code and `writeTrack` for a clip's `.material` track.
const std = @import("std");
const uib = @import("uib.zig");
const material_layout = @import("material_layout.zig");
const tree = @import("tree.zig");
const Tree = tree.Tree;
const Node = tree.Node;
const Index = tree.Index;

/// `Node.material_slot` of a node without a material.
pub const no_slot = std.math.maxInt(u16);

/// Gives a node created from model record `index` its material and its own copy of the parameter block, appended to `blocks`
/// (the tree's `material_blocks` while it is built).
pub fn init(node: *Node, model: uib.Model, index: u32, a: std.mem.Allocator, blocks: *std.ArrayList([16]u32)) tree.Error!void {
    const record = model.nodes[index];
    if (record.material == uib.no_index) {
        node.material = 0;
        node.material_slot = no_slot;
        return;
    }
    if (blocks.items.len >= no_slot) return error.ExpansionLimit;
    node.material = @intCast(record.material + 1);
    node.material_slot = @intCast(blocks.items.len);
    try blocks.append(a, if (record.material_block != uib.no_index)
        model.material_blocks[record.material_block]
    else
        model.materials[record.material].block);
}

/// Makes room in `t.material_blocks` for `items` more instances of the component whose template tree is `template`, so that
/// `assign` cannot fail.
pub fn reserve(t: *Tree, template: *const Tree, items: usize) tree.Error!void {
    const per_item = template.material_blocks.items.len;
    if (per_item == 0) return;
    if (items > (no_slot - t.material_blocks.items.len) / per_item) return error.ExpansionLimit;
    try t.material_blocks.ensureUnusedCapacity(t.a, items * per_item);
}

/// Gives the fresh nodes of one pooled instance, starting at `root`, their slots for good: a slot stays with its nodes while
/// the instance is recycled. Capacity comes from `reserve`.
pub fn assign(t: *Tree, template: *const Tree, root: Index) void {
    if (template.material_blocks.items.len == 0) return;
    for (template.nodes, t.nodes[root..][0..template.nodes.len]) |base, *node| {
        if (base.material_slot == no_slot) continue;
        node.material_slot = @intCast(t.material_blocks.items.len);
        t.material_blocks.appendAssumeCapacity(template.material_blocks.items[base.material_slot]);
    }
}

/// After an instance's node was overwritten with its template node: keeps the node's own `slot` and resets its block to the
/// template's values.
pub fn copy(t: *Tree, template: *const Tree, node: *Node, slot: u16) void {
    const from = node.material_slot;
    node.material_slot = slot;
    if (from == no_slot) return;
    std.debug.assert(slot != no_slot);
    t.material_blocks.items[slot] = template.material_blocks.items[from];
}

/// The node's parameter block; the node must have a material.
pub fn blockOf(t: *const Tree, index: Index) *const [16]u32 {
    return &t.material_blocks.items[t.nodes[index].material_slot];
}

/// The preset a node draws with, or null for a node without a material.
pub fn preset(t: *const Tree, index: Index) ?*const uib.Material {
    const m = t.nodes[index].material;
    return if (m == 0) null else &t.model.materials[m - 1];
}

/// Writes `bytes` at byte `offset` of the node's parameter block. Only this node is painted again, and only when a byte
/// changed. Allocation-free. Fails with `error.InvalidProperty` for a node without a material and `error.InvalidValue` when
/// the bytes run past the shader's block.
pub fn write(t: *Tree, index: Index, offset: usize, bytes: []const u8) tree.Error!void {
    const material = preset(t, index) orelse return error.InvalidProperty;
    if (offset + bytes.len > material.size) return error.InvalidValue;
    const bytes_of = std.mem.asBytes(&t.material_blocks.items[t.nodes[index].material_slot]);
    if (std.mem.eql(u8, bytes_of[offset..][0..bytes.len], bytes)) return;
    @memcpy(bytes_of[offset..][0..bytes.len], bytes);
    t.revision +%= 1;
    t.markPaint(index);
}

/// The lane type of a `Tree.setMaterialParam` value and how many lanes it has.
fn lanesOf(comptime T: type) struct { type, comptime_int } {
    return switch (@typeInfo(T)) {
        .array => |a| .{ a.child, a.len },
        .vector => |v| .{ v.child, v.len },
        else => .{ T, 1 },
    };
}

/// The layout kind of a `Tree.setMaterialParam` value: `f32`, `i32` or `u32`, or an array or vector of 2 to 4 of one.
pub fn kindOf(comptime T: type) material_layout.Kind {
    const Lane, const lanes = lanesOf(T);
    const first: material_layout.Kind = switch (Lane) {
        f32 => .float,
        i32 => .int,
        u32 => .uint,
        else => @compileError("a material parameter is f32, i32 or u32, or 2 to 4 of one, not " ++ @typeName(T)),
    };
    if ((lanes == 1) != (Lane == T) or lanes > 4) @compileError("a material parameter has 2 to 4 lanes in an array or vector, not " ++ @typeName(T));
    return @enumFromInt(@intFromEnum(first) + lanes - 1);
}

/// `Tree.setMaterialParam`: writes a typed value. A vector writes its lanes only (a `@Vector(3, f32)` is 16 bytes in memory).
pub fn writeValue(t: *Tree, index: Index, offset: usize, value: anytype) tree.Error!void {
    const T = @TypeOf(value);
    const kind = comptime kindOf(T);
    std.debug.assert(offset % 4 == 0);
    // A safe build only: the name lookup is not free in a hot write loop.
    if (std.debug.runtime_safety) if (preset(t, index)) |m| if (material_layout.builtin(m.shader)) |b| {
        // Only the built-ins' members are known at run time; a game shader's come from its generated `Params`.
        std.debug.assert(for (b.layout.members) |member| {
            if (member.offset == offset) break member.kind == kind;
        } else false);
    };
    const Lane, const count = lanesOf(T);
    const lanes: [count]Lane = switch (@typeInfo(T)) {
        .array, .vector => value,
        else => .{value},
    };
    return write(t, index, offset, std.mem.asBytes(&lanes));
}

/// The write a clip player makes for a `.material` track: the first lanes of `value` at the place `Track.param` packs
/// (`uib.materialParam`). A loaded track always fits its node's block (the reader checks it), so this cannot fail; the
/// player calls it with node `index` of the tree the clip plays on.
pub fn writeTrack(t: *Tree, index: Index, param: u32, value: [4]f32) void {
    const p = uib.MaterialParam.of(param).?;
    write(t, index, p.offset, std.mem.sliceAsBytes(value[0..p.lanes])) catch unreachable;
}

/// Reads `lanes` floats at the place `Track.param` packs, as `writeTrack` writes them: what a clip block captures as its
/// `from` when the source leaves it out.
pub fn readTrack(t: *const Tree, index: Index, param: u32) [4]f32 {
    const p = uib.MaterialParam.of(param).?;
    var out: [4]f32 = @splat(0);
    const bytes_of = std.mem.asBytes(blockOf(t, index));
    @memcpy(std.mem.sliceAsBytes(out[0..p.lanes]), bytes_of[p.offset..][0 .. 4 * @as(usize, p.lanes)]);
    return out;
}
