//! Per-node material parameters (docs/ui-stack.md, "Materials"). A node whose screen file names a material keeps its own
//! copy of the preset's 64-byte parameter block, so changing or animating a value changes that node only (the shared-material
//! mistake of uGUI is not possible). Nodes whose blocks hold the same bytes still draw in one batch.
//!
//! The tree calls `init` when it creates a node; `write` is the one path that changes a block afterwards: `Tree.setMaterialParam`
//! for game code and `writeTrack` for a clip's `.material` track.
const std = @import("std");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const Tree = tree.Tree;
const Node = tree.Node;
const Index = tree.Index;

/// Gives a node created from model record `index` its material and its own copy of the parameter block.
pub fn init(node: *Node, model: uib.Model, index: u32) void {
    const record = model.nodes[index];
    if (record.material == uib.no_index) {
        node.material = 0;
        return;
    }
    node.material = @intCast(record.material + 1);
    node.material_block = if (record.material_block != uib.no_index)
        model.material_blocks[record.material_block]
    else
        model.materials[record.material].block;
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
    const block = std.mem.asBytes(&t.nodes[index].material_block);
    if (std.mem.eql(u8, block[offset..][0..bytes.len], bytes)) return;
    @memcpy(block[offset..][0..bytes.len], bytes);
    t.revision +%= 1;
    t.markPaint(index);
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
    const block = std.mem.asBytes(&t.nodes[index].material_block);
    @memcpy(std.mem.sliceAsBytes(out[0..p.lanes]), block[p.offset..][0 .. 4 * @as(usize, p.lanes)]);
    return out;
}
