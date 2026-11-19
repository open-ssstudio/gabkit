//! Emit a cached, flat display list. A patch uses the same node emitter as a rebuild.
const std = @import("std");
const text = @import("gk_ui_text_api");
const draw = @import("draw.zig");
const layout = @import("layout.zig");
const tree = @import("tree.zig");
const schema = @import("schema.zig");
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

fn own(t: *Tree, n: *Node, map: Paint, a: Allocator, commands: *std.ArrayList(draw.Command)) Error!void {
    if (n.p.alpha == 0) return;
    const affine = map.affine(t, n.rect);
    if (n.texture) |tex| {
        const asset = t.model.textures[tex];
        const src = if (schema.property(n.p, .region).?.region) |r|
            draw.Rect{ .x = fi(r[0]), .y = fi(r[1]), .w = fi(r[2]), .h = fi(r[3]) }
        else
            draw.Rect{ .x = 0, .y = 0, .w = fi(asset.width), .h = fi(asset.height) };
        if (src.w == 0 or src.h == 0) return;
        const tint = draw.Color.parse(schema.property(n.p, .tint).?.string, n.p.alpha).?;
        var rect = n.rect;
        if (map.rotated) {
            rect.x = 0;
            rect.y = 0;
        }
        const dst = map.destination(t, rect);
        if (n.p.nine) |nine| {
            try commands.append(a, .{ .nine_slice = .{
                .texture = tex,
                .src = src,
                .dst = dst,
                .tint = tint,
                .border = nine.border,
                .dst_border = @floatCast(@as(f64, nine.border) * nine.border_scale * map.border * t.scale * t.sprite_unit_scale),
                .affine = affine,
            } });
        } else {
            try commands.append(a, .{ .quad = .{ .texture = tex, .src = src, .dst = dst, .tint = tint, .affine = affine } });
        }
    }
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
        const engine = t.engine.?;
        const glyphs = engine.glyphs(block.id);
        const rich = engine.richGlyphs(block.id);
        try commands.ensureUnusedCapacity(a, glyphs.len);
        const device_scale: f32 = @floatCast(map.minScale() * t.scale);
        var lines = block.cursor(engine);
        for (glyphs, 0..) |g, index| {
            const rect = block.glyphRect(g, lines.offset(index, .glyph_end));
            const dst = map.destination(t, rect);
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
                switch (attrs.kind) {
                    .glyph => {},
                    .icon => {
                        const texture = t.model.textures[attrs.icon];
                        commands.appendAssumeCapacity(.{ .quad = .{
                            .texture = attrs.icon,
                            .src = .{ .x = 0, .y = 0, .w = fi(texture.width), .h = fi(texture.height) },
                            .dst = dst,
                            .affine = affine,
                            .tint = if (attrs.inherit_tint) tint else .{ .r = 255, .g = 255, .b = 255, .a = node_tint.a },
                        } });
                        continue;
                    },
                    .underline, .strike => {
                        commands.appendAssumeCapacity(.{ .solid = .{ .dst = dst, .tint = tint, .affine = affine } });
                        continue;
                    },
                }
                const slope = attrs.slant * @as(f32, @floatCast((if (map.rotated) 1 else map.sx) * t.scale));
                shear = .{ slope * (attrs.baseline - g.dst.y), slope * (attrs.baseline - g.dst.y - g.dst.h) };
                bold = attrs.bold;
                if (attrs.em > 0) em = attrs.em;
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
            commands.appendAssumeCapacity(.{ .glyph = .{
                .atlas = g.atlas,
                .mode = g.mode,
                .src = g.src,
                .dst = dst,
                .shear = shear,
                .affine = affine,
                .sdf_bold = sdf_bold,
                .tint = tint,
                .outline = outline,
                .sdf_texels_per_canvas = texels,
                .sdf_texels_per_device_pixel = if (device_scale > 0) texels / device_scale else texels,
            } });
        }
    }
}

fn multiply(a: u8, b: u8) u8 {
    return @intCast((@as(u16, a) * b + 127) / 255);
}

pub const Cache = struct {
    a: Allocator,
    commands: std.ArrayList(draw.Command) = .empty,
    scratch: std.ArrayList(draw.Command) = .empty,
    identity: u32 = 0,
    revision: u64 = 0,
    epoch: u64 = 0,
    valid: bool = false,
    rebuilds: u64 = 0,
    patches: u64 = 0,

    pub const Span = struct { begin: u32, end: u32 };
    pub const Frame = struct { list: draw.CommandList, changed: bool, patched: ?Span = null };

    pub fn init(a: Allocator) Cache {
        return .{ .a = a };
    }

    pub fn deinit(c: *Cache) void {
        c.commands.deinit(c.a);
        c.scratch.deinit(c.a);
    }

    pub fn invalidate(c: *Cache) void {
        c.valid = false;
    }

    /// Consume the frame before mutating or laying out the tree again. Those operations can
    /// release text layouts and let the engine reuse their atlas regions. A changed get or
    /// an error can also invalidate the command slice.
    pub fn get(c: *Cache, t: *Tree) Error!Frame {
        std.debug.assert(t.laid_out and t.layout_revision == t.revision);
        const same_tree = c.valid and c.identity == t.identity and c.epoch == t.emit_epoch;
        if (same_tree and c.revision == t.revision) return c.frame(t, false, null);
        c.valid = false;
        if (same_tree and !t.paint_full) {
            if (try c.patch(t)) |span| {
                c.record(t);
                if (span.begin == span.end) return c.frame(t, false, null);
                c.patches += 1;
                return c.frame(t, true, span);
            }
        }
        c.commands.clearRetainingCapacity();
        t.emit_epoch +%= 1;
        try c.walk(t, 0, .{});
        c.rebuilds += 1;
        c.record(t);
        return c.frame(t, true, null);
    }

    fn frame(c: Cache, t: *const Tree, changed: bool, span: ?Span) Frame {
        return .{
            .list = .{ .textures = t.model.textures, .commands = c.commands.items },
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

    fn walk(c: *Cache, t: *Tree, index: Index, scope: PaintScope) Error!void {
        const n = &t.nodes[index];
        const begin: u32 = @intCast(c.commands.items.len);
        n.cmd_begin = begin;
        const painted = scope.enter(t, n) orelse {
            n.paint_skipped = true;
            n.cmd_self_end = begin;
            n.cmd_end = begin;
            return;
        };
        n.paint_skipped = false;
        try own(t, n, painted.map, c.a, &c.commands);
        n.cmd_self_end = @intCast(c.commands.items.len);
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.first;
        if (index == 0 and t.has_safe_area_bleed) {
            // Scissors intersect in the renderer. Switch clips between siblings to preserve paint order.
            var current_clip: ?draw.Rect = null;
            while (child) |i| : (child = t.nodes[i].next) {
                const child_scope = children.forNode(t, &t.nodes[i]);
                if (!schema.equal(current_clip, child_scope.clip)) {
                    if (current_clip != null) try c.commands.append(c.a, .scissor_pop);
                    if (child_scope.clip) |clip| try c.commands.append(c.a, .{ .scissor_push = clip });
                    current_clip = child_scope.clip;
                }
                try c.walk(t, i, child_scope);
            }
            if (current_clip != null) try c.commands.append(c.a, .scissor_pop);
        } else {
            if (n.p.clip) try c.commands.append(c.a, .{ .scissor_push = painted.bounds });
            while (child) |i| : (child = t.nodes[i].next) try c.walk(t, i, children);
            if (n.p.clip) try c.commands.append(c.a, .scissor_pop);
        }
        n.cmd_end = @intCast(c.commands.items.len);
    }

    fn patch(c: *Cache, t: *Tree) Error!?Span {
        var span: Span = .{ .begin = std.math.maxInt(u32), .end = 0 };
        for (t.paint_dirty.items) |index| {
            const n = &t.nodes[index];
            switch (patchScope(t, n.parent)) {
                .rebuild => return null,
                .covered => {},
                .active => |scope| if (!try c.patchNode(t, index, scope.forNode(t, n), n.paint_subtree, &span)) return null,
            }
        }
        return if (span.begin < span.end) span else .{ .begin = 0, .end = 0 };
    }

    fn patchNode(c: *Cache, t: *Tree, index: Index, scope: PaintScope, subtree: bool, span: *Span) Error!bool {
        const n = &t.nodes[index];
        const mixed_root = index == 0 and t.has_safe_area_bleed;
        if (mixed_root and subtree) return false;
        const painted = scope.enter(t, n);
        // A subtree crossing a clip edge can change the flattened command ranges.
        if ((painted == null) != n.paint_skipped) return false;
        const p = painted orelse return true;

        c.scratch.clearRetainingCapacity();
        try own(t, n, p.map, c.a, &c.scratch);
        if (c.scratch.items.len != n.cmd_self_end - n.cmd_begin) return false;
        var end = n.cmd_self_end;
        @memcpy(c.commands.items[n.cmd_begin..end], c.scratch.items);
        if (n.p.clip and !mixed_root) {
            c.commands.items[end] = .{ .scissor_push = p.bounds };
            end += 1;
        }
        if (end > n.cmd_begin) {
            span.begin = @min(span.begin, n.cmd_begin);
            span.end = @max(span.end, end);
        }
        if (!subtree) return true;
        const children = p.childScope(scope.clip, n.p.clip);
        var child = n.first;
        while (child) |i| : (child = t.nodes[i].next) {
            if (!try c.patchNode(t, i, children, true, span)) return false;
        }
        return true;
    }
};

fn patchScope(t: *Tree, ancestor: ?Index) paint.PatchScope {
    const n = &t.nodes[ancestor orelse return .{ .active = .{} }];
    if (n.patch_revision == t.revision) return n.patch_scope;
    n.patch_scope = switch (patchScope(t, n.parent)) {
        .rebuild => .rebuild,
        .covered => .covered,
        .active => |parent_scope| blk: {
            const scope = parent_scope.forNode(t, n);
            const entered = scope.enter(t, n);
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
