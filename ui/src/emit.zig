//! Emit a cached, flat display list. A patch uses the same node emitter as a rebuild.
const std = @import("std");
const text = @import("gk_ui_text_api");
const draw = @import("draw.zig");
const layout = @import("layout.zig");
const tree = @import("tree.zig");
const schema = @import("schema.zig");
const text_fx = @import("text_fx.zig");
const Allocator = std.mem.Allocator;
const Tree = tree.Tree;
const Node = tree.Node;
const Index = tree.Index;
pub const Error = layout.Error || Allocator.Error;

const paint = @import("paint.zig");
pub const Paint = paint.Paint;
pub const PaintScope = paint.Scope;

fn fi(value: u32) f32 {
    return @floatFromInt(value);
}

fn own(t: *Tree, n: *Node, map: Paint, slot: u16, masks: draw.MaskRefs, filters: bool, a: Allocator, commands: *std.ArrayList(draw.Command)) Error!void {
    const start = commands.items.len;
    try ownGeometry(t, n, map, filters, a, commands);
    if (slot == 0 and masks[0] == 0 and schema.equal(map.tint, draw.Color.white)) return;
    for (commands.items[start..]) |*command| switch (command.*) {
        inline .quad, .solid, .nine_slice, .glyph, .particles, .view3d, .rects => |*q, tag| {
            q.paint_slot = slot;
            q.mask = masks;
            if (slot == 0) {
                q.tint = q.tint.multiply(map.tint);
                if (tag == .glyph) {
                    if (q.outline) |*effect| effect.color.a = effect.color.multiply(map.tint).a;
                    if (q.shadow) |*effect| effect.color.a = effect.color.multiply(map.tint).a;
                }
            }
        },
        else => unreachable,
    };
}

fn ownGeometry(t: *Tree, n: *Node, map: Paint, filters: bool, a: Allocator, commands: *std.ArrayList(draw.Command)) Error!void {
    if (n.p.alpha == 0) return;
    const affine = map.affine(t, n.rect);
    if (n.p.view3d != 0 and (!n.p.mask or n.p.mask_show_graphic)) {
        var rect = n.rect;
        if (map.rotated) {
            rect.x = 0;
            rect.y = 0;
        }
        try commands.append(a, .{ .view3d = .{
            .id = n.p.view3d,
            .dst = map.destination(t, rect),
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = n.p.alpha },
            .affine = affine,
        } });
    }
    // A mask's sprite is its shape, drawn only when asked.
    if (n.texture) |tex| if (!n.p.mask or n.p.mask_show_graphic) {
        const command = shape(t, n, map, affine, tex) orelse {
            // An empty source draws no sprite, and (as before) no text; the effect and the rect list still draw.
            if (n.rects.len != 0) try commands.append(a, rectsCommand(t, n, map, affine));
            if (n.p.particles != null) try commands.append(a, particlesCommand(t, n, map));
            return;
        };
        try commands.append(a, decorate(t, n, command, filters));
    };
    if (n.rects.len != 0) try commands.append(a, rectsCommand(t, n, map, affine));
    if (n.p.particles != null) try commands.append(a, particlesCommand(t, n, map));
    if (n.p.text) |style| {
        var block = n.text_block orelse return;
        if (map.rotated) {
            block.x -= n.rect.x;
            block.y -= n.rect.y;
        }
        const node_tint = draw.Color.parse(style.tint, n.p.alpha).?;
        const outline: ?draw.Glyph.Outline = if (style.outline) |effect| .{
            .width = effect.width,
            .color = .{ .r = effect.color[0], .g = effect.color[1], .b = effect.color[2], .a = n.p.alpha },
        } else null;
        const icon_filter = if (filters) inheritedFilter(t, n) else null;
        // A text node's material draws its glyphs, each with the node's rectangle (a node has no sprite beside its text).
        const text_material = n.material_entry;
        const node_rect: draw.Rect = if (text_material == 0) .{ .x = 0, .y = 0, .w = 0, .h = 0 } else blk: {
            var rect = n.rect;
            if (map.rotated) {
                rect.x = 0;
                rect.y = 0;
            }
            break :blk map.destination(t, rect);
        };
        const engine = t.engine.?;
        const glyphs = engine.glyphs(block.id);
        const rich = engine.richGlyphs(block.id);
        try commands.ensureUnusedCapacity(a, glyphs.len);
        const device_scale: f32 = @floatCast(map.minScale() * t.scale);
        const xforms = if (t.text_fx) |registry| try textFx(t, n, registry, rich) else &.{};
        var lines = block.cursor(engine);
        for (glyphs, 0..) |slot, index| {
            var fx: text_fx.GlyphXform = .{};
            if (xforms.len != 0) fx = xforms[index].sanitized();
            const from = if (fx.from) |f| substituteSource(rich, index, f) else null;
            const g = if (from) |f| substitute(glyphs, rich, index, f) else slot;
            var rect = block.glyphRect(g, lines.offset(index, .glyph_end));
            if (xforms.len != 0 and !fx.isIdentity()) rect = fxRect(rect, fx);
            const dst = map.destination(t, rect);
            const glyph_affine = if (fx.rotation != 0) rotated(affine, dst, fx.rotation) else affine;
            var glyph_outline = outline;
            if (glyph_outline) |*effect| effect.color.a = fxAlpha(effect.color.a, fx);
            var tint = node_tint;
            var shear: [2]f32 = @splat(0);
            var bold: f32 = 0;
            var em = block.em;
            if (rich.len != 0) {
                const attrs = rich[index];
                tint = .{
                    .r = multiply(node_tint.r, attrs.tint[0]),
                    .g = multiply(node_tint.g, attrs.tint[1]),
                    .b = multiply(node_tint.b, attrs.tint[2]),
                    .a = multiply(node_tint.a, attrs.tint[3]),
                };
                tint = fxColor(tint, fx);
                switch (attrs.kind) {
                    .glyph => {},
                    .icon => {
                        const texture = t.model.textures[attrs.icon];
                        commands.appendAssumeCapacity(.{ .quad = .{
                            .texture = attrs.icon,
                            .src = .{ .x = 0, .y = 0, .w = fi(texture.width), .h = fi(texture.height) },
                            .dst = dst,
                            .affine = glyph_affine,
                            .filter = icon_filter,
                            .tint = if (attrs.inherit_tint) tint else .{ .r = 255, .g = 255, .b = 255, .a = fxAlpha(node_tint.a, fx) },
                        } });
                        continue;
                    },
                    .underline, .strike => {
                        commands.appendAssumeCapacity(.{ .solid = .{ .dst = dst, .tint = tint, .affine = glyph_affine } });
                        continue;
                    },
                }
                // The image is the source quad's, so its weight, size and slant are too; tint and link stay the slot's.
                const look = if (from) |f| rich[f] else attrs;
                const slope = look.slant * @as(f32, @floatCast((if (map.rotated) 1 else @abs(map.sx)) * t.scale));
                shear = .{ slope * (attrs.baseline - g.dst.y), slope * (attrs.baseline - g.dst.y - g.dst.h) };
                bold = look.bold;
                if (look.em > 0) em = look.em;
            }
            // Use the common em size so equal SDF styles produce identical parameters.
            const texels = if (g.mode != .sdf or g.dst.h <= 0)
                1
            else if (block.sdf_base > 0 and em > 0)
                block.sdf_base / em
            else
                g.src.h / g.dst.h;
            const sdf_bold = if (bold == 0 or g.mode != .sdf) 0 else blk: {
                const raster_em = if (block.sdf_base > 0) block.sdf_base else if (em > 0) texels * em else text.sdf_px;
                break :blk bold * (raster_em / 2);
            };
            // A scaled quad covers more or fewer canvas pixels with the same texels (after the bold, which is the style's).
            const canvas_texels = if (g.mode == .sdf) texels / ((fx.scale[0] + fx.scale[1]) / 2) else texels;
            commands.appendAssumeCapacity(.{ .glyph = .{
                .material = text_material,
                .node = node_rect,
                .atlas = g.atlas,
                .mode = g.mode,
                .src = g.src,
                .dst = dst,
                .shear = shear,
                .affine = glyph_affine,
                .sdf_bold = sdf_bold,
                .tint = tint,
                .outline = glyph_outline,
                .sdf_texels_per_canvas = canvas_texels,
                .sdf_texels_per_device_pixel = if (device_scale > 0) canvas_texels / device_scale else canvas_texels,
            } });
        }
    }
}

/// Run the text's effects for this emission and return one transform per quad, or none when the text uses no effect.
/// The scratch grows only while a text is larger than any seen before.
fn textFx(t: *Tree, n: *Node, registry: *const text_fx.Registry, rich: []const text.RichGlyph) Error![]const text_fx.GlyphXform {
    if (!text_fx.hasFx(rich)) {
        t.setFxState(n, .none);
        return &.{};
    }
    try t.fx_scratch.resize(t.a, rich.len);
    if (!n.fx_started) {
        n.fx_started = true;
        n.fx_start = t.fx_start_at orelse t.fx_clock;
    }
    const state = text_fx.applyRuns(registry, rich, t.fx_scratch.items, .{
        .time = t.fx_clock,
        .start_time = n.fx_start,
        .reduced_motion = t.fx_reduced_motion,
    }, &t.fx_stats);
    t.setFxState(n, state);
    return t.fx_scratch.items;
}

/// `from` when quad `slot` may show quad `from`'s glyph (`GlyphXform.from`): both are plain glyph quads, `from` is in the
/// text and is not the slot itself.
fn substituteSource(rich: []const text.RichGlyph, slot: usize, from: u32) ?u32 {
    if (from >= rich.len or from == slot or rich[slot].kind != .glyph or rich[from].kind != .glyph) return null;
    return from;
}

/// Quad `from`'s glyph image in the place of quad `slot`: centred on the slot's ink, on its baseline.
fn substitute(glyphs: []const text.Glyph, rich: []const text.RichGlyph, slot: usize, from: u32) text.Glyph {
    std.debug.assert(rich.len == glyphs.len);
    const s = glyphs[slot];
    var g = glyphs[from];
    g.dst.x = s.dst.x + (s.dst.w - g.dst.w) / 2;
    g.dst.y = rich[slot].baseline + (g.dst.y - rich[from].baseline);
    return g;
}

/// The quad rectangle after the offset and the scale about its centre (canvas pixels).
fn fxRect(rect: draw.Rect, x: text_fx.GlyphXform) draw.Rect {
    const w = rect.w * x.scale[0];
    const h = rect.h * x.scale[1];
    return .{
        .x = rect.x + x.offset[0] + (rect.w - w) / 2,
        .y = rect.y + x.offset[1] + (rect.h - h) / 2,
        .w = w,
        .h = h,
    };
}

fn fxAlpha(a: u8, x: text_fx.GlyphXform) u8 {
    if (!x.visible) return 0;
    if (x.alpha == 1) return a;
    return @intFromFloat(@round(@as(f32, @floatFromInt(a)) * x.alpha));
}

fn fxColor(c: draw.Color, x: text_fx.GlyphXform) draw.Color {
    const r = c.r;
    const g = c.g;
    const b = c.b;
    return .{
        .r = if (x.color[0] == 1) r else @intFromFloat(@round(@as(f32, @floatFromInt(r)) * x.color[0])),
        .g = if (x.color[1] == 1) g else @intFromFloat(@round(@as(f32, @floatFromInt(g)) * x.color[1])),
        .b = if (x.color[2] == 1) b else @intFromFloat(@round(@as(f32, @floatFromInt(b)) * x.color[2])),
        .a = fxAlpha(c.a, x),
    };
}

/// `base` (the node's affine, or none) after a turn of the quad `dst` by `angle` radians about its centre. A mirrored base
/// stays mirrored; the result is no longer an axis-aligned reflection of snapped vertices, so `snapped` is false.
fn rotated(base: ?draw.Affine, dst: draw.Rect, angle: f32) draw.Affine {
    const c = @cos(angle);
    const s = @sin(angle);
    const cx = dst.x + dst.w / 2;
    const cy = dst.y + dst.h / 2;
    // p' = R (p - centre) + centre, as a matrix and a translation.
    const tx = cx - (c * cx - s * cy);
    const ty = cy - (s * cx + c * cy);
    const m = base orelse return .{ .xx = c, .xy = -s, .yx = s, .yy = c, .dx = tx, .dy = ty };
    return .{
        .xx = m.xx * c + m.xy * s,
        .xy = -m.xx * s + m.xy * c,
        .yx = m.yx * c + m.yy * s,
        .yy = -m.yx * s + m.yy * c,
        .dx = m.xx * tx + m.xy * ty + m.dx,
        .dy = m.yx * tx + m.yy * ty + m.dy,
    };
}

/// The command of a node's rect list: its items sit on the node's rect, in its paint transform (local when rotated).
fn rectsCommand(t: *const Tree, n: *const Node, map: Paint, affine: ?draw.Affine) draw.Command {
    const offset = layout.origin(t);
    const local = map.rotated;
    const scale: f64 = t.scale;
    return .{ .rects = .{
        .items = n.rects,
        .node = if (local) .{ .x = 0, .y = 0, .w = n.rect.w, .h = n.rect.h } else n.rect,
        .k = if (local) @splat(scale) else .{ map.sx * scale, map.sy * scale },
        .b = if (local) @splat(0) else .{ map.dx * scale + offset[0], map.dy * scale + offset[1] },
        .local = local,
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = n.p.alpha },
        .affine = affine,
    } };
}

/// The command of a UI particle node: instances live in canvas pixels from the node rectangle's centre.
fn particlesCommand(t: *const Tree, n: *const Node, map: Paint) draw.Command {
    const at = layout.origin(t);
    const cx = @as(f64, n.rect.x) + @as(f64, n.rect.w) / 2;
    const cy = @as(f64, n.rect.y) + @as(f64, n.rect.h) / 2;
    const scale: f64 = t.scale;
    const x = cx * map.sx + cy * map.xy + map.dx;
    const y = cx * map.yx + cy * map.sy + map.dy;
    return .{ .particles = .{
        .node = @intCast((@intFromPtr(n) - @intFromPtr(t.nodes.ptr)) / @sizeOf(Node)),
        .affine = .{
            .xx = @floatCast(map.sx * scale),
            .xy = @floatCast(map.xy * scale),
            .yx = @floatCast(map.yx * scale),
            .yy = @floatCast(map.sy * scale),
            .dx = @floatCast(x * scale + at[0]),
            .dy = @floatCast(y * scale + at[1]),
        },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = n.p.alpha },
    } };
}

/// The sprite or nine-slice command of a textured node; null when its source is empty.
fn shape(t: *const Tree, n: *const Node, map: Paint, affine: ?draw.Affine, tex: draw.TextureId) ?draw.Command {
    const r = t.textureSource(n).?;
    if (r[2] == 0 or r[3] == 0) return null;
    const src = mirrored(.{ .x = fi(r[0]), .y = fi(r[1]), .w = fi(r[2]), .h = fi(r[3]) }, n.p);
    const tint = draw.Color.parse(schema.property(n.p, .tint).?.string, n.p.alpha).?;
    var rect = n.rect;
    if (map.rotated) {
        rect.x = 0;
        rect.y = 0;
    }
    const dst = map.destination(t, rect);
    if (n.p.nine) |nine| return .{ .nine_slice = .{
        .texture = tex,
        .src = src,
        .dst = dst,
        .tint = tint,
        .border = nine.border,
        .dst_border = @floatCast(@as(f64, nine.border) * nine.border_scale * map.border * t.scale * t.sprite_unit_scale),
        .affine = affine,
    } };
    return .{ .quad = .{ .texture = tex, .src = src, .dst = dst, .tint = tint, .affine = affine } };
}

/// `src` read backwards on each axis the node flips; applying it twice gives `src` back.
fn mirrored(src: draw.Rect, p: schema.Node) draw.Rect {
    var out = src;
    if (p.flip_x) {
        out.x += out.w;
        out.w = -out.w;
    }
    if (p.flip_y) {
        out.y += out.h;
        out.h = -out.h;
    }
    return out;
}

/// A node's sampling filter: its own, or the nearest ancestor's.
fn inheritedFilter(t: *const Tree, n: *const Node) ?schema.Filter {
    var at: ?*const Node = n;
    while (at) |node| : (at = if (node.parent) |p| &t.nodes[p] else null) {
        if (node.p.filter) |filter| return filter;
    }
    return null;
}

fn anyFilter(t: *const Tree) bool {
    for (t.nodes) |n| if (n.p.filter != null) return true;
    return false;
}

/// Adds the filter, fill and tile of a node to its sprite or nine-slice command. A soft mask's shape skips this.
fn decorate(t: *const Tree, n: *const Node, command: draw.Command, filters: bool) draw.Command {
    var out = command;
    const filter = if (filters) inheritedFilter(t, n) else null;
    var fill = n.p.fill;
    // The command's kinds are physical: from_start is the left edge.
    if (fill) |*f| if (t.view.?.rtl) switch (f.kind) {
        .from_start => f.kind = .from_end,
        .from_end => f.kind = .from_start,
        else => {},
    };
    switch (out) {
        .quad => |*q| {
            q.filter = filter;
            q.fill = fill;
            q.material = n.material_entry;
            if (n.p.tile) |tile| {
                q.tiled = true;
                // The window onto the texture is the node's size in texels, moved by the wrapped offset in repeats.
                const texels = tile.scale * @as(f32, @floatCast(t.sprite_unit_scale));
                // A flipped axis reads the window backwards, so its offset runs backwards too: the picture scrolls the
                // same way on screen flipped or not, as a mirrored world sprite's pattern does (host/src/gpu/batch.zig).
                const whole = mirrored(q.src, n.p);
                q.src = mirrored(.{
                    .x = whole.x + wrap(if (n.p.flip_x) -tile.offset[0] else tile.offset[0]) * whole.w,
                    .y = whole.y + wrap(if (n.p.flip_y) -tile.offset[1] else tile.offset[1]) * whole.h,
                    .w = n.rect.w / texels,
                    .h = n.rect.h / texels,
                }, n.p);
            }
        },
        .nine_slice => |*q| {
            q.filter = filter;
            q.fill = fill;
            q.material = n.material_entry;
        },
        else => unreachable,
    }
    return out;
}

fn wrap(offset: f32) f32 {
    return offset - @floor(offset);
}

/// The mask table entry of a mask node, emitted at `map` inside paint slot `slot`.
fn maskEntry(t: *const Tree, n: *const Node, map: Paint, slot: u16) draw.MaskEntry {
    const affine = map.affine(t, n.rect);
    var entry: draw.MaskEntry = .{ .edges = undefined, .affine = affine, .invert = n.p.mask_invert, .slot = slot, .alpha = fi(n.p.alpha) / 255 };
    const command = if (n.texture) |tex| shape(t, n, map, affine, tex) else null;
    if (command) |c| switch (c) {
        .quad => |q| {
            entry.texture = q.texture;
            const x = [4]f32{ q.dst.x, q.dst.x, q.dst.x + q.dst.w, q.dst.x + q.dst.w };
            const y = [4]f32{ q.dst.y, q.dst.y, q.dst.y + q.dst.h, q.dst.y + q.dst.h };
            entry.edges = .{ x, y };
            entry.texels = .{
                .{ q.src.x, q.src.x, q.src.x + q.src.w, q.src.x + q.src.w },
                .{ q.src.y, q.src.y, q.src.y + q.src.h, q.src.y + q.src.h },
            };
        },
        .nine_slice => |q| {
            entry.texture = q.texture;
            entry.edges = q.destinationEdges();
            entry.texels = q.sourceEdges();
        },
        else => unreachable,
    } else {
        var rect = n.rect;
        if (map.rotated) {
            rect.x = 0;
            rect.y = 0;
        }
        const dst = map.destination(t, rect);
        entry.edges = .{
            .{ dst.x, dst.x, dst.x + dst.w, dst.x + dst.w },
            .{ dst.y, dst.y, dst.y + dst.h, dst.y + dst.h },
        };
        // A textured node with an empty source has no shape: it hides what it masks.
        if (n.texture != null) entry.alpha = 0;
    }
    return entry;
}

/// The masks above `n`, outermost first (`draw.max_mask_depth` at most; a deeper mask never gets an entry).
fn maskChain(t: *const Tree, n: *const Node) draw.MaskRefs {
    var inner_first: draw.MaskRefs = draw.no_masks;
    var count: usize = 0;
    var at = n.parent;
    while (at) |i| : (at = t.nodes[i].parent) {
        const entry = t.nodes[i].mask_entry;
        if (entry == 0) continue;
        if (count == inner_first.len) break;
        inner_first[count] = entry;
        count += 1;
    }
    var refs = draw.no_masks;
    for (0..count) |k| refs[k] = inner_first[count - 1 - k];
    return refs;
}

/// Whether the node draws with its material: it has one, and a sprite or nine-slice (filled or tiled too) or text to draw
/// it on.
fn drawsMaterial(n: *const Node) bool {
    return n.material != 0 and (n.texture != null or n.p.text != null);
}

/// A node's material entry: the node's own block with `node_size` set to the node's size in device pixels.
fn materialEntry(t: *const Tree, n: *const Node, map: Paint) draw.MaterialEntry {
    const material = t.model.materials[n.material - 1];
    var entry: draw.MaterialEntry = .{ .material = n.material - 1, .block = t.material_blocks.items[n.material_slot] };
    if (material.node_size != @import("uib.zig").no_index) {
        const dst = map.destination(t, n.rect);
        const size: [2]f32 = .{ @abs(dst.w), @abs(dst.h) };
        @memcpy(std.mem.asBytes(&entry.block)[material.node_size..][0..8], std.mem.asBytes(&size));
    }
    return entry;
}

fn anyMask(t: *const Tree) bool {
    for (t.nodes) |n| if (n.p.mask) return true;
    return false;
}

fn multiply(a: u8, b: u8) u8 {
    return @intCast((@as(u16, a) * b + 127) / 255);
}

pub const Cache = struct {
    const Slot = struct {
        index: Index,
        reference: Paint,
        margin: ?[2]f64,
        cull: ?draw.Rect = null,
    };

    a: Allocator,
    table_enabled: bool = false,
    /// The list holds a `view3d` command. A rebuild recounts, and so does a patch that spliced a node's commands.
    has_view3d: bool = false,
    table_active: bool = false,
    table_saturated: bool = false,
    slots: std.ArrayList(Slot) = .empty,
    entries: std.ArrayList(draw.PaintEntry) = .empty,
    /// Soft masks of the cached list, in walk order, and whether the tree had any at the last rebuild.
    masks: std.ArrayList(draw.MaskEntry) = .empty,
    mask_active: bool = false,
    /// Materials of the cached list's sprites, in walk order (`Node.material_entry`).
    materials: std.ArrayList(draw.MaterialEntry) = .empty,
    /// Some node has a `filter`, so a command resolves it through its ancestors.
    filter_active: bool = false,
    mask_warned: bool = false,
    margin_rebuilds: u64 = 0,
    next_guard: ?struct { index: Index, delta: [2]f64 } = null,
    commands: std.ArrayList(draw.Command) = .empty,
    scratch: std.ArrayList(draw.Command) = .empty,
    identity: u32 = 0,
    revision: u64 = 0,
    epoch: u64 = 0,
    valid: bool = false,
    rebuilds: u64 = 0,
    patches: u64 = 0,
    /// Patches that changed a node's own command count (a label with more or fewer glyphs) in place.
    splices: u64 = 0,
    /// The current patch spliced: the list's length and later nodes' ranges moved.
    spliced: bool = false,
    /// Splices in the current patch; past `max_splices` the pass rebuilds instead. Each splice moves the rest of the
    /// list and every node's range: about 1/95 of a rebuild (measured on 4100 commands). A capped pass does 128 splices
    /// (about 1.35 rebuilds) and then the full rebuild, so the worst pass costs about 2.3 rebuilds.
    pass_splices: u32 = 0,
    max_splices: u32 = 128,

    pub const Span = struct { begin: u32, end: u32 };
    pub const Frame = struct { list: draw.CommandList, changed: bool, patched: ?Span = null };

    pub fn init(a: Allocator) Cache {
        return .{ .a = a };
    }

    pub fn deinit(c: *Cache) void {
        c.commands.deinit(c.a);
        c.scratch.deinit(c.a);
        c.slots.deinit(c.a);
        c.entries.deinit(c.a);
        c.masks.deinit(c.a);
        c.materials.deinit(c.a);
    }

    pub fn invalidate(c: *Cache) void {
        c.valid = false;
    }

    /// Consume the frame before mutating or laying out the tree again. Those operations can
    /// release text layouts and let the engine reuse their atlas regions. A changed get or
    /// an error can also invalidate the command slice.
    pub fn get(c: *Cache, t: *Tree) Error!Frame {
        return c.getPaint(t, false);
    }

    pub fn getPaint(c: *Cache, t: *Tree, enabled: bool) Error!Frame {
        std.debug.assert(t.laid_out and t.layout_revision == t.revision);
        const same_tree = c.valid and c.identity == t.identity and c.epoch == t.emit_epoch and c.table_enabled == enabled;
        if (same_tree and c.revision == t.revision) return c.frame(t, false, null);
        c.valid = false;
        c.next_guard = null;
        c.table_enabled = enabled;
        if (same_tree and !t.paint_full) {
            c.spliced = false;
            c.pass_splices = 0;
            if (try c.patch(t)) |span| {
                c.record(t);
                if (c.spliced) {
                    c.splices += 1;
                    c.has_view3d = hasView3d(c.commands.items);
                    // Every command after the splice moved: the list is new to its consumers, as after a rebuild.
                    return c.frame(t, true, null);
                }
                if (span.begin == span.end) return c.frame(t, false, null);
                c.patches += 1;
                return c.frame(t, true, span);
            }
        }
        c.commands.clearRetainingCapacity();
        c.slots.clearRetainingCapacity();
        c.entries.clearRetainingCapacity();
        c.masks.clearRetainingCapacity();
        c.materials.clearRetainingCapacity();
        c.mask_active = anyMask(t);
        c.filter_active = anyFilter(t);
        c.table_active = false;
        c.table_saturated = false;
        if (enabled) {
            const metadata = classify(t, 0, false);
            c.table_saturated = metadata.count >= draw.PaintEntry.max_slots;
            c.table_active = !c.table_saturated and metadata.count > 0;
            if (c.table_active) {
                try c.slots.ensureTotalCapacity(c.a, metadata.count);
                try c.entries.ensureTotalCapacity(c.a, metadata.count + 1);
                c.entries.appendAssumeCapacity(.{});
            }
        }
        t.emit_epoch +%= 1;
        try c.walk(t, 0, .{}, 0, null);
        c.has_view3d = hasView3d(c.commands.items);
        c.rebuilds += 1;
        c.record(t);
        return c.frame(t, true, null);
    }

    fn frame(c: Cache, t: *const Tree, changed: bool, span: ?Span) Frame {
        return .{
            .list = .{ .textures = t.model.textures, .commands = c.commands.items, .paint_table = c.entries.items, .mask_table = c.masks.items, .material_table = c.materials.items, .has_view3d = c.has_view3d },
            .changed = changed,
            .patched = span,
        };
    }

    fn record(c: *Cache, t: *Tree) void {
        c.identity = t.identity;
        c.revision = t.revision;
        c.epoch = t.emit_epoch;
        t.clearPaint();
        c.valid = true;
    }

    fn refreshSlot(c: *Cache, t: *Tree, id: u16, own_geometry_changed: bool, span: *Span) Error!bool {
        const slot = &c.slots.items[id - 1];
        const entry = &c.entries.items[id];
        const n = &t.nodes[slot.index];
        const parent = if (n.parent) |index| paintGeometry(t, index).map else Paint{};
        const map = parent.compose(n, t.view.?.rtl);
        const reference = slot.reference;
        // A slot root's layout rect is also its rotation and scale pivot.
        if (own_geometry_changed and (reference.rotated or map.rotated or
            reference.sx != 1 or reference.sy != 1 or map.sx != 1 or map.sy != 1 or
            n.paint.sx != 1 or n.paint.sy != 1)) return false;
        const rotation_changed = reference.rotated != map.rotated;
        const same_linear = sameLinear(reference, map);
        if (rotation_changed or !same_linear) {
            if (slot.margin != null) {
                c.margin_rebuilds += 1;
                return false;
            }
            // Clippers must be reclassified when their bounds change by more than translation.
            if (n.table_clip) return false;
            // Re-emit snapped edges and nine-slice borders at their new device scale.
            if (rotation_changed or !reference.rotated or n.table_nine) {
                if (n.table_nested or !try c.patchNode(t, slot.index, .{ .map = parent }, true, id, false, span)) return false;
                slot.reference = map;
                entry.* = (Delta{}).entry(map.tint);
                return true;
            }
        }
        const shift = slotDelta(t, reference, map);
        if (slot.margin) |margin| {
            if (@abs(shift.dx) > margin[0] or @abs(shift.dy) > margin[1]) {
                c.margin_rebuilds += 1;
                c.next_guard = .{ .index = slot.index, .delta = .{ @abs(shift.dx), @abs(shift.dy) } };
                return false;
            }
        }
        if (n.table_clip and map.rotated and (shift.dx != @floor(shift.dx) or shift.dy != @floor(shift.dy))) return false;
        entry.* = shift.entry(map.tint);
        return true;
    }

    fn walk(c: *Cache, t: *Tree, index: Index, scope: PaintScope, inherited_slot: u16, inherited_cull: ?draw.Rect) Error!void {
        const n = &t.nodes[index];
        const begin: u32 = @intCast(c.commands.items.len);
        n.cmd_begin = begin;
        n.enclosing_slot = inherited_slot;
        n.mask_entry = 0;
        n.material_entry = 0;
        var cull = scope;
        if (c.table_active) {
            if (inherited_slot != 0) cull.clip = inherited_cull;
            if (n.table_subtree) cull.clip = null;
        }
        const painted = cull.enter(t, n) orelse {
            n.paint_skipped = true;
            n.cmd_self_end = begin;
            n.cmd_end = begin;
            return;
        };
        n.paint_skipped = false;
        var slot = inherited_slot;
        var child_cull = inherited_cull;
        if (c.table_active and eligible(t, n)) {
            slot = @intCast(c.entries.items.len);
            n.table_slot = slot;
            var margin: ?[2]f64 = null;
            child_cull = null;
            if (n.table_scroll_margin and !painted.map.rotated) {
                // Use the full viewport even when an outer scissor hides part of it.
                const clip = if (t.ignoresSafeArea(n)) scope.clip.? else scope.map.scissor(t, t.nodes[n.parent.?].rect);
                if (clip.w > 0 and clip.h > 0) {
                    const viewport = [2]f64{ clip.w, clip.h };
                    var guard = viewport;
                    if (c.next_guard) |exit| if (exit.index == index) {
                        // A jump much larger than the usual boundary crossing can keep
                        // leaving a one-viewport guard. Bound its extra geometry to four.
                        for (&guard, viewport, exit.delta) |*extent, size, delta| {
                            if (delta > size * 1.125) extent.* = @min(size * 4, delta * 2);
                        }
                    };
                    const x: f32 = @floatCast(guard[0] + 2);
                    const y: f32 = @floatCast(guard[1] + 2);
                    child_cull = .{ .x = clip.x - x, .y = clip.y - y, .w = clip.w + 2 * x, .h = clip.h + 2 * y };
                    margin = guard;
                }
            }
            c.slots.appendAssumeCapacity(.{ .index = index, .reference = painted.map, .margin = margin, .cull = child_cull });
            c.entries.appendAssumeCapacity((Delta{}).entry(painted.map.tint));
        }
        n.enclosing_slot = slot;
        const masks = if (c.mask_active) maskChain(t, n) else draw.no_masks;
        if (c.mask_active and n.p.mask) {
            // A mask the table cannot index (too deep, or the 65535th) never gets an entry, so it masks nothing.
            if (masks[draw.max_mask_depth - 1] != 0 or c.masks.items.len >= std.math.maxInt(u16)) {
                if (!c.mask_warned) std.log.scoped(.gk_ui).err("soft mask '{s}' is ignored: nested deeper than {d}, or more than {d} masks", .{ n.p.name, draw.max_mask_depth, std.math.maxInt(u16) });
                c.mask_warned = true;
            } else {
                try c.masks.append(c.a, maskEntry(t, n, painted.map, slot));
                n.mask_entry = @intCast(c.masks.items.len);
            }
        }
        if (drawsMaterial(n) and c.materials.items.len < std.math.maxInt(u16)) {
            try c.materials.append(c.a, materialEntry(t, n, painted.map));
            n.material_entry = @intCast(c.materials.items.len);
        }
        try own(t, n, painted.map, slot, masks, c.filter_active, c.a, &c.commands);
        n.cmd_self_end = @intCast(c.commands.items.len);
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.first;
        if (index == 0 and t.has_safe_area_bleed) {
            // Scissors intersect in the renderer. Switch clips between siblings to preserve paint order.
            var current_clip: ?draw.Rect = null;
            var current_slot: u16 = 0;
            while (child) |i| : (child = t.nodes[i].next) {
                const child_scope = children.forNode(t, &t.nodes[i]);
                const child_slot = if (n.p.clip and !t.ignoresSafeArea(&t.nodes[i])) slot else 0;
                if (!schema.equal(current_clip, child_scope.clip) or child_slot != current_slot) {
                    if (current_clip != null) try c.commands.append(c.a, .scissor_pop);
                    if (child_scope.clip) |clip| try c.commands.append(c.a, scissor(clip, child_slot));
                    current_clip = child_scope.clip;
                    current_slot = child_slot;
                }
                try c.walk(t, i, child_scope, slot, child_cull);
            }
            if (current_clip != null) try c.commands.append(c.a, .scissor_pop);
        } else {
            if (n.p.clip) {
                try c.commands.append(c.a, scissor(painted.bounds, slot));
                if (slot != 0) child_cull = painted.childScope(child_cull, true).clip;
            }
            while (child) |i| : (child = t.nodes[i].next) try c.walk(t, i, children, slot, child_cull);
            if (n.p.clip) try c.commands.append(c.a, .scissor_pop);
        }
        n.cmd_end = @intCast(c.commands.items.len);
    }

    fn patch(c: *Cache, t: *Tree) Error!?Span {
        var span: Span = .{ .begin = std.math.maxInt(u32), .end = 0 };
        var refresh = false;
        for (t.paint_dirty.items) |index| {
            const n = &t.nodes[index];
            if (!n.p.visible) continue;
            const id = if (c.table_active) enclosingSlot(t, n) else 0;
            if (id != 0) {
                if (!visible(t, n)) continue;
                if (n.table_slot != 0) {
                    if (n.paint_subtree) {
                        if (n.table_nested) refresh = true;
                        if (!n.table_nested or n.paint_geometry_dirty) {
                            if (!try c.refreshSlot(t, id, n.paint_geometry_dirty, &span)) return null;
                        }
                    }
                    if (n.paint_geometry_dirty) {
                        const root = slotRoot(t, c.slots.items[id - 1]);
                        const mixed_root = index == 0 and t.has_safe_area_bleed;
                        // A resized clip can expose descendants omitted from the cached range.
                        if (n.paint_subtree and n.p.clip and n.first != null and
                            (mixed_root or !schema.equal(c.commands.items[n.cmd_self_end], scissor(root.bounds, id)))) return null;
                        if (!try c.patchOwn(t, n, root, mixed_root, id, &span)) return null;
                    }
                } else {
                    const slot = c.slots.items[id - 1];
                    if (n.paint_subtree and (n.table_subtree or eligible(t, n))) return null;
                    switch (c.slotScope(t, n.parent.?, slot)) {
                        .rebuild => return null,
                        .covered => {},
                        .active => |scope| if (!try c.patchNode(t, index, scope, n.paint_subtree, id, false, &span)) return null,
                    }
                }
                continue;
            }
            switch (patchScope(t, n.parent, c.table_active)) {
                .rebuild => return null,
                .covered => {},
                .active => |scope| {
                    if (c.table_active and n.paint_subtree and n.table_subtree) return null;
                    const current = scope.forNode(t, n);
                    if (c.table_enabled and !c.table_saturated and n.paint_subtree and eligible(t, n)) {
                        if (!try c.enroll(t, index, current, &span)) return null;
                        continue;
                    }
                    if (!try c.patchNode(t, index, current, n.paint_subtree, 0, false, &span)) return null;
                },
            }
        }
        if (refresh) {
            for (1..c.entries.items.len) |id| {
                if (!try c.refreshSlot(t, @intCast(id), false, &span)) return null;
            }
        }
        return if (span.begin < span.end) span else .{ .begin = 0, .end = 0 };
    }

    fn slotRoot(t: *const Tree, slot: Slot) paint.Painted {
        return .{ .map = slot.reference, .bounds = slot.reference.scissor(t, t.nodes[slot.index].rect) };
    }

    fn slotScope(c: *Cache, t: *const Tree, index: Index, slot: Slot) paint.PatchScope {
        const n = &t.nodes[index];
        if (index == slot.index) {
            const mixed_root = index == 0 and t.has_safe_area_bleed;
            return .{ .active = slotRoot(t, slot).childScope(slot.cull, n.p.clip and !mixed_root) };
        }
        switch (c.slotScope(t, n.parent.?, slot)) {
            .active => |parent| {
                var cull = parent;
                if (n.table_subtree) cull.clip = null;
                const entered = cull.enter(t, n);
                if ((entered == null) != n.paint_skipped) return .rebuild;
                const p = entered orelse return .covered;
                return .{ .active = p.childScope(parent.clip, n.p.clip) };
            },
            else => |result| return result,
        }
    }

    fn enroll(c: *Cache, t: *Tree, index: Index, scope: PaintScope, span: *Span) Error!bool {
        const n = &t.nodes[index];
        // A clipped ancestor may have omitted rows the new slot needs to retain.
        if (scope.clip != null or n.table_subtree or c.entries.items.len == draw.PaintEntry.max_slots) return false;
        const painted = scope.enter(t, n) orelse return true;
        const id: u16 = @intCast(@max(c.entries.items.len, 1));
        if (!try c.patchNode(t, index, scope, true, id, true, span)) return false;
        try c.slots.append(c.a, .{ .index = index, .reference = painted.map, .margin = null });
        if (c.entries.items.len == 0) try c.entries.append(c.a, .{});
        try c.entries.append(c.a, (Delta{}).entry(painted.map.tint));
        n.table_slot = id;
        n.table_subtree = true;
        var parent = n.parent;
        while (parent) |i| : (parent = t.nodes[i].parent) {
            t.nodes[i].table_subtree = true;
            t.nodes[i].table_nested = true;
        }
        c.table_active = true;
        return true;
    }

    fn patchNode(c: *Cache, t: *Tree, index: Index, scope: PaintScope, subtree: bool, slot: u16, assign_slot: bool, span: *Span) Error!bool {
        const n = &t.nodes[index];
        const mixed_root = index == 0 and t.has_safe_area_bleed;
        if (mixed_root and subtree) return false;
        var cull = scope;
        if (c.table_active and n.table_subtree) cull.clip = null;
        const painted = cull.enter(t, n);
        // A subtree crossing a clip edge can change the flattened command ranges.
        if ((painted == null) != n.paint_skipped) return false;
        if (assign_slot) n.enclosing_slot = slot;
        const p = painted orelse return true;

        if (!try c.patchOwn(t, n, p, mixed_root, slot, span)) return false;
        if (!subtree) return true;
        const children = p.childScope(scope.clip, n.p.clip);
        var child = n.first;
        while (child) |i| : (child = t.nodes[i].next) {
            if (!try c.patchNode(t, i, children, true, slot, assign_slot, span)) return false;
        }
        return true;
    }

    fn patchOwn(c: *Cache, t: *Tree, n: *Node, p: paint.Painted, mixed_root: bool, slot: u16, span: *Span) Error!bool {
        c.scratch.clearRetainingCapacity();
        const masks = if (c.mask_active) maskChain(t, n) else draw.no_masks;
        if (n.mask_entry != 0) c.masks.items[n.mask_entry - 1] = maskEntry(t, n, p.map, slot);
        if (n.material_entry != 0) {
            c.materials.items[n.material_entry - 1] = materialEntry(t, n, p.map);
        } else if (drawsMaterial(n)) return false; // a sprite that gained a texture needs an entry: rebuild
        const stats = t.fx_stats;
        try own(t, n, p.map, slot, masks, c.filter_active, c.a, &c.scratch);
        const count = n.cmd_self_end - n.cmd_begin;
        if (c.scratch.items.len != count) {
            // Only plain lists splice: paint slots and masks refer to the walk's layout of the list. A node with no
            // commands has a range that may coincide with its neighbours' bounds, so shifting by position is ambiguous.
            if (count == 0 or c.table_active or c.mask_active or mixed_root or slot != 0 or c.pass_splices == c.max_splices) {
                // The caller rebuilds and emits this node again: count its text effects once.
                t.fx_stats = stats;
                return false;
            }
            try c.splice(t, n);
        } else @memcpy(c.commands.items[n.cmd_begin..n.cmd_self_end], c.scratch.items);
        var end = n.cmd_self_end;
        if (n.p.clip and !mixed_root) {
            c.commands.items[end] = scissor(p.bounds, slot);
            end += 1;
        }
        if (end > n.cmd_begin) {
            span.begin = @min(span.begin, n.cmd_begin);
            span.end = @max(span.end, end);
        }
        return true;
    }

    /// Replaces `n`'s own commands with `scratch`'s, then moves every range bound at or after their old end by the
    /// difference. `n`'s own range is not empty, so the bounds at its old end are exactly those of `n` itself (its own
    /// end, its subtree's end) and of the nodes after it in walk order (later siblings, descendants, ancestors' ends).
    fn splice(c: *Cache, t: *Tree, n: *Node) Error!void {
        const old_end = n.cmd_self_end;
        const count: u32 = @intCast(c.scratch.items.len);
        try c.commands.replaceRange(c.a, n.cmd_begin, old_end - n.cmd_begin, c.scratch.items);
        const grow = count > old_end - n.cmd_begin;
        const delta: u32 = if (grow) count - (old_end - n.cmd_begin) else (old_end - n.cmd_begin) - count;
        for (t.nodes) |*m| {
            inline for (.{ "cmd_begin", "cmd_self_end", "cmd_end" }) |field| {
                const bound = &@field(m, field);
                if (bound.* >= old_end) bound.* = if (grow) bound.* + delta else bound.* - delta;
            }
        }
        c.spliced = true;
        c.pass_splices += 1;
    }
};

fn hasView3d(commands: []const draw.Command) bool {
    for (commands) |*cmd| if (cmd.* == .view3d) return true;
    return false;
}

fn isScrollContent(t: *const Tree, n: *const Node) bool {
    return if (n.parent) |parent| t.nodes[parent].p.clip else false;
}

fn candidate(t: *const Tree, n: *const Node) bool {
    const p = n.paint;
    return n.p.dynamic.enabled() or ((n.position_offset[0] != 0 or n.position_offset[1] != 0) and isScrollContent(t, n)) or
        p.dx != 0 or p.dy != 0 or p.sx != 1 or p.sy != 1 or (p.rotation != 0 and @rem(p.rotation, 360) != 0) or
        !schema.equal(p.tint, draw.Color.white);
}

fn eligible(t: *const Tree, n: *const Node) bool {
    if (!candidate(t, n)) return false;
    if (!n.table_clip) return true;
    const p = n.paint;
    return p.sx == 1 and p.sy == 1 and (p.rotation == 0 or @rem(p.rotation, 360) == 0) and
        (!n.table_rotated or (p.dx == 0 and p.dy == 0 and n.position_offset[0] == 0 and n.position_offset[1] == 0));
}

fn visible(t: *const Tree, node: *const Node) bool {
    var n = node;
    while (n.p.visible) n = &t.nodes[n.parent orelse return true];
    return false;
}

fn enclosingSlot(t: *const Tree, node: *const Node) u16 {
    var n = node;
    // The walk stops at a culled ancestor before visiting any of its descendants.
    while (n.enclosing_slot == 0) n = &t.nodes[n.parent orelse return 0];
    return n.enclosing_slot;
}

fn scissor(bounds: draw.Rect, slot: u16) draw.Command {
    return if (slot == 0) .{ .scissor_push = bounds } else .{ .paint_scissor_push = .{ .bounds = bounds, .slot = slot } };
}

const Metadata = struct {
    count: usize = 0,
    clip: bool = false,
    nine: bool = false,
};

fn classify(t: *Tree, id: Index, ancestor_rotated: bool) Metadata {
    const n = &t.nodes[id];
    n.table_slot = 0;
    n.enclosing_slot = 0;
    if (!n.p.visible) return .{};
    n.table_rotated = ancestor_rotated or (n.p.rotation != 0 or n.paint.rotation != 0) and
        @rem(@rem(@as(f64, n.p.rotation), 360) + @rem(@as(f64, n.paint.rotation), 360), 360) != 0;
    var result: Metadata = .{ .clip = n.p.clip, .nine = n.p.nine != null };
    var child = n.first;
    while (child) |i| : (child = t.nodes[i].next) {
        const info = classify(t, i, n.table_rotated);
        result.count += info.count;
        result.clip = result.clip or info.clip;
        result.nine = result.nine or info.nine;
    }
    n.table_scroll_margin = result.count == 0 and isScrollContent(t, n);
    n.table_clip = result.clip;
    n.table_nine = result.nine;
    n.table_nested = result.count != 0;
    if (eligible(t, n)) result.count += 1;
    n.table_subtree = result.count != 0;
    return result;
}

const Delta = struct {
    xx: f64 = 1,
    xy: f64 = 0,
    yx: f64 = 0,
    yy: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,
    scale: f64 = 1,

    fn entry(d: Delta, tint: draw.Color) draw.PaintEntry {
        const channels = [4]u8{ tint.r, tint.g, tint.b, tint.a };
        var color: [4]f32 = undefined;
        for (&color, channels) |*out, channel| out.* = @as(f32, @floatFromInt(channel)) / 255;
        return .{
            .x = .{ @floatCast(d.xx), @floatCast(d.xy), @floatCast(d.dx), @floatCast(d.scale) },
            .y = .{ @floatCast(d.yx), @floatCast(d.yy), @floatCast(d.dy), 0 },
            .color = color,
        };
    }
};

fn sameLinear(reference: Paint, current: Paint) bool {
    return reference.sx == current.sx and reference.sy == current.sy and reference.xy == current.xy and reference.yx == current.yx;
}

fn slotDelta(t: *const Tree, reference: Paint, current: Paint) Delta {
    if (sameLinear(reference, current)) {
        var dx = (current.dx - reference.dx) * t.scale;
        var dy = (current.dy - reference.dy) * t.scale;
        if (!current.rotated) {
            // Reference geometry is already snapped. Preserve the origin's pixel phase
            // when a margin rebuild captures a fractional scroll offset.
            const origin = layout.origin(t);
            dx = @floor(current.dx * t.scale + origin[0] + 0.5) - @floor(reference.dx * t.scale + origin[0] + 0.5);
            dy = @floor(current.dy * t.scale + origin[1] + 0.5) - @floor(reference.dy * t.scale + origin[1] + 0.5);
        }
        return .{ .dx = dx, .dy = dy };
    }
    const det = reference.sx * reference.sy - reference.xy * reference.yx;
    const xx = (current.sx * reference.sy - current.xy * reference.yx) / det;
    const xy = (current.xy * reference.sx - current.sx * reference.xy) / det;
    const yx = (current.yx * reference.sy - current.sy * reference.yx) / det;
    const yy = (current.sy * reference.sx - current.yx * reference.xy) / det;
    const origin = layout.origin(t);
    const x = reference.dx * t.scale + origin[0];
    const y = reference.dy * t.scale + origin[1];
    return .{
        .xx = xx,
        .xy = xy,
        .yx = yx,
        .yy = yy,
        .dx = current.dx * t.scale + origin[0] - xx * x - xy * y,
        .dy = current.dy * t.scale + origin[1] - yx * x - yy * y,
        .scale = current.minScale() / reference.minScale(),
    };
}

fn patchScope(t: *Tree, ancestor: ?Index, table_active: bool) paint.PatchScope {
    const n = &t.nodes[ancestor orelse return .{ .active = .{} }];
    if (n.patch_revision == t.revision) return n.patch_scope;
    n.patch_scope = switch (patchScope(t, n.parent, table_active)) {
        .rebuild => .rebuild,
        .covered => .covered,
        .active => |parent_scope| blk: {
            const scope = parent_scope.forNode(t, n);
            var cull = scope;
            if (table_active and n.table_subtree) cull.clip = null;
            const entered = cull.enter(t, n);
            // Descendants of a previously skipped node have no current command ranges.
            if ((entered == null) != n.paint_skipped) break :blk .rebuild;
            const p = entered orelse break :blk .covered;
            if (n.paint_subtree) break :blk .covered;
            break :blk .{ .active = p.childScope(scope.clip, n.p.clip) };
        },
    };
    n.patch_revision = t.revision;
    return n.patch_scope;
}

const Geometry = struct { map: Paint, visible: bool };

pub fn paintGeometry(t: *const Tree, index: Index) Geometry {
    const n = &t.nodes[index];
    const parent: Geometry = if (n.parent) |i| paintGeometry(t, i) else .{ .map = .{}, .visible = true };
    return .{ .map = parent.map.compose(n, t.view.?.rtl), .visible = parent.visible and n.p.visible };
}

/// Descendants of a skipped node share its empty range. Their own cached ranges may be from an earlier frame.
pub fn commandNode(t: *const Tree, index: Index) *const Node {
    var owner = &t.nodes[index];
    var ancestor = owner.parent;
    while (ancestor) |i| : (ancestor = t.nodes[i].parent) {
        if (t.nodes[i].paint_skipped) owner = &t.nodes[i];
    }
    return owner;
}
