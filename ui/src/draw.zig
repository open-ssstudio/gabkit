//! Renderer-neutral commands in device pixels, except source rectangles in texture texels.
const std = @import("std");
const text = @import("gk_ui_text_api");
const schema = @import("schema.zig");

pub const Rect = text.Rect;
pub const TextureId = u32;

pub const Color = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

    pub fn multiply(base: Color, factor: Color) Color {
        return .{
            .r = channel(base.r, factor.r),
            .g = channel(base.g, factor.g),
            .b = channel(base.b, factor.b),
            .a = channel(base.a, factor.a),
        };
    }

    fn channel(a: u8, b: u8) u8 {
        return @intCast((@as(u16, a) * b + 127) / 255);
    }

    pub fn parse(hex: []const u8, alpha: u8) ?Color {
        if (hex.len != 7 or hex[0] != '#') return null;
        for (hex[1..]) |digit| if (!std.ascii.isHex(digit)) return null;
        const rgb = std.fmt.parseInt(u24, hex[1..], 16) catch return null;
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb), .a = alpha };
    }
};

/// Maps destination vertices (in pixels) to device pixels.
pub const Affine = struct {
    xx: f32,
    xy: f32,
    yx: f32,
    yy: f32,
    dx: f32,
    dy: f32,
    /// Axis-aligned reflection of already snapped vertices.
    snapped: bool = false,

    pub fn point(m: Affine, x: f32, y: f32) [2]f32 {
        return .{ x * m.xx + y * m.xy + m.dx, x * m.yx + y * m.yy + m.dy };
    }
};

/// Soft masks stack at most this deep (a masked descendant of a masked node of a masked node is too deep).
pub const max_mask_depth = 2;
/// One-based `CommandList.mask_table` indices of the masks that scale a command, outermost first; zero is none.
pub const MaskRefs = [max_mask_depth]u16;
pub const no_masks: MaskRefs = @splat(0);

/// Sampling filter of a sprite or nine-slice. `sharp` needs the host to have enabled the sharp filter.
pub const Filter = schema.Filter;

/// What a filled sprite or nine-slice keeps (`schema.Fill`). The kinds are physical here: `from_start` is the left edge
/// and `from_end` the right one, because emission mirrors them in RTL. The geometry is in `fill.zig`.
pub const Fill = schema.Fill;

pub const Solid = struct { dst: Rect, tint: Color, affine: ?Affine = null, paint_slot: u16 = 0, mask: MaskRefs = no_masks };
/// A sprite. `filter` null takes the host default; the node's own value or the nearest ancestor's is already resolved.
/// With `tiled` the host samples with a repeating sampler and `src` may run past the texture (a tiled sprite).
pub const Quad = struct {
    texture: TextureId,
    /// Source rectangle in texels. A negative width or height reads that axis backwards, which mirrors the sprite
    /// (`schema.Node.flip_x`, `flip_y`).
    src: Rect,
    dst: Rect,
    tint: Color,
    affine: ?Affine = null,
    paint_slot: u16 = 0,
    mask: MaskRefs = no_masks,
    filter: ?Filter = null,
    tiled: bool = false,
    fill: ?Fill = null,
    /// One-based index into `CommandList.material_table` (the host turns each entry into a `UiLayer.materials` entry); zero
    /// is the plain sprite shader. A sprite, nine-slice or glyph carries the material of its node (docs/ui-stack.md,
    /// "Materials"); a solid, a rich text icon and a mask's shape never do.
    material: u16 = 0,

    /// True if the quad samples with the repeating sampler (`tiled`).
    pub fn isTiled(q: Quad) bool {
        return q.tiled;
    }
};
pub const NineSlice = struct {
    texture: TextureId,
    /// Source rectangle in texels. A negative width or height mirrors that axis, as for `Quad.src`: the far edge of the
    /// texture is drawn first and the border is read from it (`sourceEdges`).
    src: Rect,
    dst: Rect,
    border: f32,
    dst_border: f32,
    tint: Color,
    affine: ?Affine = null,

    paint_slot: u16 = 0,
    mask: MaskRefs = no_masks,
    /// Sampling filter. Null takes the host default; a node's own value or its nearest ancestor's is already resolved.
    filter: ?Filter = null,
    /// Draws only part of the nine-slice (a progress bar, for example).
    fill: ?Fill = null,
    /// One-based index into `CommandList.material_table`, as for `Quad.material`; every cell draws with it.
    material: u16 = 0,

    /// The texel edges of the three columns (x) and three rows (y), in drawing order. On a mirrored axis they run
    /// backwards, so each cell's source extent is negative there.
    pub fn sourceEdges(q: NineSlice) [2][4]f32 {
        return .{ sourceSlices(q.src.x, q.src.w, q.border), sourceSlices(q.src.y, q.src.h, q.border) };
    }

    pub fn destinationEdges(q: NineSlice) [2][4]f32 {
        // Keep the same device border width when the local axes stretch by different amounts.
        const stretch = if (q.affine) |m| .{ @sqrt(m.xx * m.xx + m.yx * m.yx), @sqrt(m.xy * m.xy + m.yy * m.yy) } else .{ 1, 1 };
        const snapped = if (q.affine) |m| m.snapped else true;
        return .{
            sliceEdges(q.dst.x, q.dst.w, q.dst_border / stretch[0], snapped),
            sliceEdges(q.dst.y, q.dst.h, q.dst_border / stretch[1], snapped),
        };
    }
};

fn sourceSlices(start: f32, extent: f32, border: f32) [4]f32 {
    const inset = std.math.copysign(border, extent);
    return .{ start, start + inset, start + extent - inset, start + extent };
}

fn sliceEdges(start: f32, extent: f32, border: f32, snapped: bool) [4]f32 {
    const inset = @min(extent / 2, border);
    const near = start + inset;
    const far = start + extent - inset;
    return .{ start, if (snapped) @floor(near + 0.5) else near, if (snapped) @floor(far + 0.5) else far, start + extent };
}

/// A UI particle effect at its place in the paint order (docs/ui-stack.md, "UI particles"). The commands carry no
/// instances: the host draws the particles `gk_ui_fx` simulated this frame for `node`, so the cached list stays valid
/// while they move. A point `(x, y)` of an instance is in canvas pixels from the node rectangle's centre, and `affine`
/// takes it to the device pixels the node was emitted at (the node's paint pose, the canvas scale and origin included;
/// it is never null). A paint slot moves the node later, as it does a quad: the drawer composes the slot's pose with
/// `affine`, and with a slot of zero the ancestors' tint is already in `tint`.
pub const Particles = struct {
    /// The node's tree index (`Tree.slot`).
    node: u32,
    affine: Affine,
    /// The node's own alpha and any static ancestor tint; it multiplies every instance.
    tint: Color,
    paint_slot: u16 = 0,
    mask: MaskRefs = no_masks,
};

pub const Glyph = struct {
    atlas: u16,
    mode: text.GlyphMode,
    src: Rect,
    dst: Rect,
    tint: Color,
    affine: ?Affine = null,
    /// Outline width is in canvas pixels.
    outline: ?Outline = null,
    shadow: ?struct { offset: [2]f32, color: Color } = null,
    /// SDF weight in atlas texels and horizontal device-pixel shifts at the top and bottom edges.
    sdf_bold: f32 = 0,
    shear: [2]f32 = .{ 0, 0 },
    sdf_texels_per_canvas: f32 = 1,
    sdf_texels_per_device_pixel: f32 = 1,
    /// One-based index into `CommandList.material_table`, as for `Quad.material`: every glyph of a text node with a
    /// material (and no sprite) carries it. The host draws a glyph with a material without its `shadow`.
    material: u16 = 0,
    /// With a `material`: the text node's rectangle in the space of `dst`, so the material sees one surface across the
    /// whole text (docs/host.md, "Materials on UI nodes").
    node: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    paint_slot: u16 = 0,
    mask: MaskRefs = no_masks,

    pub const Outline = struct { width: f32, color: Color };
};

/// A 3D view: the host draws the scene registered under `id` as a quad over `dst`, tinted and masked like a sprite.
pub const View3d = struct { id: u16, dst: Rect, tint: Color = Color.white, affine: ?Affine = null, paint_slot: u16 = 0, mask: MaskRefs = no_masks };

/// One rectangle of a node's rect list (`Tree.setRects`): canvas pixels relative to the node's top-left.
pub const RectFill = struct { rect: Rect, tint: Color = Color.white };

/// The rect list of one node: many solid rectangles (the bars of a plot) as one command, so a new list re-emits one
/// command and runs no layout. `solid` places item `i` the way the node's own sprite is placed.
pub const Rects = struct {
    /// Borrowed from the caller (`Tree.setRects`).
    items: []const RectFill,
    /// The node's rect in canvas pixels (at the origin when `local`); items are cut to it.
    node: Rect,
    /// Canvas to device pixels: `edge * k + b`, snapped to whole pixels, unless `local`.
    k: [2]f64,
    b: [2]f64,
    /// A rotated node: items are scaled by `k` and placed by `affine`, unsnapped.
    local: bool = false,
    tint: Color = Color.white,
    affine: ?Affine = null,
    paint_slot: u16 = 0,
    mask: MaskRefs = no_masks,

    /// Item `i` as a solid in device pixels, or null when nothing of it lies inside the node.
    pub fn solid(r: *const Rects, i: usize) ?Solid {
        const item = r.items[i];
        for ([_]f32{ item.rect.x, item.rect.y, item.rect.w, item.rect.h }) |v| if (!std.math.isFinite(v)) return null;
        const x0 = @max(0, item.rect.x);
        const y0 = @max(0, item.rect.y);
        const x1 = @min(r.node.w, item.rect.x + item.rect.w);
        const y1 = @min(r.node.h, item.rect.y + item.rect.h);
        if (!(x1 > x0 and y1 > y0)) return null;
        var dst: Rect = undefined;
        if (r.local) {
            dst = .{ .x = @floatCast(x0 * r.k[0]), .y = @floatCast(y0 * r.k[1]), .w = @floatCast((x1 - x0) * r.k[0]), .h = @floatCast((y1 - y0) * r.k[1]) };
        } else {
            const edges = [2][2]f32{ .{ r.node.x + x0, r.node.x + x1 }, .{ r.node.y + y0, r.node.y + y1 } };
            var out: [2][2]f32 = undefined;
            for (edges, &out, 0..) |edge, *axis, i_axis| {
                const near = snap(edge[0] * r.k[i_axis] + r.b[i_axis]);
                const far = snap(edge[1] * r.k[i_axis] + r.b[i_axis]);
                // A mirroring map keeps a positive extent; its affine reflects it back, as for a node's sprite.
                const extent = @abs(far - near);
                axis.* = .{ if (r.k[i_axis] < 0) -far - extent else near, extent };
            }
            dst = .{ .x = out[0][0], .y = out[1][0], .w = out[0][1], .h = out[1][1] };
        }
        return .{ .dst = dst, .tint = item.tint.multiply(r.tint), .affine = r.affine, .paint_slot = r.paint_slot, .mask = r.mask };
    }

    fn snap(value: f64) f32 {
        return @floatCast(@floor(value + 0.5));
    }
};

pub const Command = union(enum) {
    quad: Quad,
    solid: Solid,
    nine_slice: NineSlice,
    glyph: Glyph,
    particles: Particles,
    /// A node's rect list (`Rects`): one command, any number of solids.
    rects: Rects,
    scissor_push: Rect,
    /// Reference bounds translated by the slot’s whole-device-pixel offset.
    paint_scissor_push: struct { bounds: Rect, slot: u16 },
    scissor_pop,
    view3d: View3d,
};

/// Three std430 vec4s. Slot zero bypasses the transform and shares identity across layers.
pub const PaintEntry = extern struct {
    /// The fourth coefficient is the current-to-reference SDF scale ratio.
    x: [4]f32 = .{ 1, 0, 0, 1 },
    y: [4]f32 = .{ 0, 1, 0, 0 },
    color: [4]f32 = @splat(1),

    pub const max_slots = 65536;
};

/// A soft mask: the alpha of a sprite or nine-slice (or 1 inside a plain rectangle) scales every command that lists it
/// in `mask`. The shape is in the destination space of the node's own quad: `edges` and `texels` are the four knots per
/// axis of the piecewise map from destination space to texels (a sprite has no inner knots; a nine-slice maps its
/// borders at their device width), and `affine` takes destination space to the device pixels the node was emitted at.
/// A paint slot moves the node later: the drawer composes the slot's current pose with `affine`. Outside the rectangle
/// the mask is zero, or one when inverted.
pub const MaskEntry = struct {
    /// Null for a rectangle mask (the node has no sprite or nine-slice).
    texture: ?TextureId = null,
    edges: [2][4]f32,
    texels: [2][4]f32 = @splat(@splat(0)),
    affine: ?Affine = null,
    /// The mask node's own `.alpha` property, 0 to 1 (not an ancestor's, and not its sprite's tint).
    alpha: f32 = 1,
    invert: bool = false,
    /// The paint slot that moves the mask node, zero if none.
    slot: u16 = 0,
};

/// The material a node's commands draw with (docs/ui-stack.md, "Materials"): the node's preset and its own parameter block,
/// with the block's `node_size` member already filled. The host fills `time` and turns the entry into its own material.
pub const MaterialEntry = struct {
    /// Index in `Model.materials`.
    material: u16,
    /// 64 bytes, the shader's std140 block in little-endian words.
    block: [16]u32,
};

pub const CommandList = struct {
    paint_table: []const PaintEntry = &.{},
    /// Indexed by `mask - 1` of a command's `MaskRefs`.
    mask_table: []const MaskEntry = &.{},
    /// Indexed by `material - 1` of a quad, nine-slice or glyph: one entry per node that draws with a material, in walk order.
    material_table: []const MaterialEntry = &.{},
    /// Baked assets. The host adds runtime registrations to its own table at their returned IDs.
    textures: []const @import("uib.zig").Texture,
    commands: []const Command,
    /// Whether `commands` holds a `view3d` command. A host that draws no 3D view skips its per-frame scans of the list
    /// when this is false.
    has_view3d: bool = false,
};
