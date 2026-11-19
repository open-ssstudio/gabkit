//! Emit a cached, flat display list. A patch uses the same node emitter as a rebuild.
const std = @import("std");
const draw = @import("draw.zig");
const layout = @import("layout.zig");
const tree = @import("tree.zig");
const schema = @import("schema.zig");
const Allocator = std.mem.Allocator;
const Tree = tree.Tree;
const Node = tree.Node;
const Index = tree.Index;
pub const Error = layout.Error || Allocator.Error;

pub const Paint = struct {
    sx: f64 = 1,
    sy: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,
    border: f64 = 1,

    pub fn compose(parent: Paint, n: *const Node) Paint {
        const p = n.paint;
        const dx = @as(f64, p.dx) + n.position_offset[0];
        const dy = @as(f64, p.dy) + n.position_offset[1];
        if (p.sx == 1 and p.sy == 1 and dx == 0 and dy == 0) return parent;
        const pivot_x = @as(f64, n.rect.x) + @as(f64, p.px) * n.rect.w;
        const pivot_y = @as(f64, n.rect.y) + @as(f64, p.py) * n.rect.h;
        return .{
            .sx = parent.sx * p.sx,
            .sy = parent.sy * p.sy,
            .dx = parent.dx + parent.sx * (pivot_x * (1 - @as(f64, p.sx)) + dx),
            .dy = parent.dy + parent.sy * (pivot_y * (1 - @as(f64, p.sy)) + dy),
            .border = parent.border * @min(@as(f64, p.sx), p.sy),
        };
    }

    pub fn canvasRect(map: Paint, r: draw.Rect) draw.Rect {
        return .{
            .x = @floatCast(@as(f64, r.x) * map.sx + map.dx),
            .y = @floatCast(@as(f64, r.y) * map.sy + map.dy),
            .w = @floatCast(@as(f64, r.w) * map.sx),
            .h = @floatCast(@as(f64, r.h) * map.sy),
        };
    }

    pub fn rect(map: Paint, t: *const Tree, r: draw.Rect) draw.Rect {
        const offset = layout.origin(t);
        const x = @as(f64, r.x) * map.sx + map.dx;
        const y = @as(f64, r.y) * map.sy + map.dy;
        const left = snap(x * t.scale + offset[0]);
        const top = snap(y * t.scale + offset[1]);
        const right = snap((x + @as(f64, r.w) * map.sx) * t.scale + offset[0]);
        const bottom = snap((y + @as(f64, r.h) * map.sy) * t.scale + offset[1]);
        return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
    }
};

fn snap(value: f64) f32 {
    return @floatCast(@floor(value + 0.5));
}

fn alignment(value: anytype, spare: f32) f32 {
    return switch (value) {
        .start => 0,
        .center => spare / 2,
        .end => spare,
    };
}

fn fi(value: u32) f32 {
    return @floatFromInt(value);
}

fn own(t: *Tree, n: *Node, map: Paint, a: Allocator, commands: *std.ArrayList(draw.Command)) Error!void {
    if (n.p.alpha == 0) return;
    if (n.texture) |tex| {
        const asset = t.model.textures[tex];
        const src = if (schema.property(n.p, .region).?.region) |r|
            draw.Rect{ .x = fi(r[0]), .y = fi(r[1]), .w = fi(r[2]), .h = fi(r[3]) }
        else
            draw.Rect{ .x = 0, .y = 0, .w = fi(asset.width), .h = fi(asset.height) };
        if (src.w == 0 or src.h == 0) return;
        const tint = draw.Color.parse(schema.property(n.p, .tint).?.string, n.p.alpha).?;
        const dst = map.rect(t, n.rect);
        if (n.p.nine) |nine| {
            try commands.append(a, .{ .nine_slice = .{
                .texture = tex,
                .src = src,
                .dst = dst,
                .tint = tint,
                .border = nine.border,
                .dst_border = @floatCast(@as(f64, nine.border) * nine.border_scale * map.border * t.scale),
            } });
        } else {
            try commands.append(a, .{ .quad = .{ .texture = tex, .src = src, .dst = dst, .tint = tint } });
        }
    }
    if (n.p.text) |style| {
        const pad = n.p.padding;
        const width = @max(0, n.rect.w - 2 * pad[0]);
        const height = @max(0, n.rect.h - 2 * pad[1]);
        const wrap_width = if (n.fit_text_width) |measured| blk: {
            // Padding addition and subtraction can round a fitted width down by a few ULPs.
            const epsilon = 2 * std.math.floatEps(f32) * @max(measured, 2 * pad[0]);
            break :blk if (@abs(measured - width) <= epsilon) measured else width;
        } else width;
        const block = try t.textLayout(n, wrap_width) orelse return;
        const tint = draw.Color.parse(style.tint, n.p.alpha).?;
        const spare = width - block.metrics.w;
        const start = alignment(style.halign, spare);
        const inset = if (t.view.?.rtl) spare - start else start;
        // Wrapped lines are aligned by the engine, which clamps overflow insets to zero.
        const align_block = style.wrap == .none or (block.metrics.lines == 1 and spare < 0);
        const left = n.rect.x + pad[0] + if (align_block) inset else 0;
        const top = n.rect.y + pad[1] + alignment(style.valign, height - block.metrics.h);
        const outline: ?draw.Glyph.Outline = if (style.outline) |effect| .{
            .width = effect.width,
            .color = .{ .r = effect.color[0], .g = effect.color[1], .b = effect.color[2], .a = n.p.alpha },
        } else null;
        const glyphs = t.engine.?.glyphs(block.id);
        try commands.ensureUnusedCapacity(a, glyphs.len);
        const device_scale: f32 = @floatCast(@min(map.sx, map.sy) * t.scale);
        for (glyphs) |g| {
            const rect: draw.Rect = .{ .x = left + g.dst.x, .y = top + g.dst.y, .w = g.dst.w, .h = g.dst.h };
            const texels = if (g.mode == .sdf and g.dst.h > 0) g.src.h / g.dst.h else 1;
            commands.appendAssumeCapacity(.{ .glyph = .{
                .atlas = g.atlas,
                .mode = g.mode,
                .src = g.src,
                .dst = map.rect(t, rect),
                .tint = tint,
                .outline = outline,
                .sdf_texels_per_canvas = texels,
                .sdf_texels_per_device_pixel = if (device_scale > 0) texels / device_scale else texels,
            } });
        }
    }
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
        if (n.p.clip) try c.commands.append(c.a, .{ .scissor_push = painted.bounds });
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.first;
        while (child) |i| : (child = t.nodes[i].next) try c.walk(t, i, children);
        if (n.p.clip) try c.commands.append(c.a, .scissor_pop);
        n.cmd_end = @intCast(c.commands.items.len);
    }

    fn patch(c: *Cache, t: *Tree) Error!?Span {
        var span: Span = .{ .begin = std.math.maxInt(u32), .end = 0 };
        for (t.paint_dirty.items) |index| {
            const n = &t.nodes[index];
            const scope = patchScope(t, n.parent) orelse continue;
            if (!try c.patchNode(t, index, scope, n.paint_subtree, &span)) return null;
        }
        return if (span.begin < span.end) span else .{ .begin = 0, .end = 0 };
    }

    fn patchNode(c: *Cache, t: *Tree, index: Index, scope: PaintScope, subtree: bool, span: *Span) Error!bool {
        const n = &t.nodes[index];
        const painted = scope.enter(t, n);
        // A subtree crossing a clip edge can change the flattened command ranges.
        if ((painted == null) != n.paint_skipped) return false;
        const p = painted orelse return true;

        c.scratch.clearRetainingCapacity();
        try own(t, n, p.map, c.a, &c.scratch);
        if (c.scratch.items.len != n.cmd_self_end - n.cmd_begin) return false;
        var end = n.cmd_self_end;
        @memcpy(c.commands.items[n.cmd_begin..end], c.scratch.items);
        if (n.p.clip) {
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

pub const PaintScope = struct {
    map: Paint = .{},
    clip: ?draw.Rect = null,

    pub fn enter(scope: PaintScope, t: *const Tree, n: *const Node) ?PaintedNode {
        if (!n.p.visible) return null;
        const map = scope.map.compose(n);
        const bounds = map.rect(t, n.rect);
        if (scope.clip) |clip| {
            if (clip.w <= 0 or clip.h <= 0 or
                bounds.x >= clip.x + clip.w or bounds.x + bounds.w <= clip.x or
                bounds.y >= clip.y + clip.h or bounds.y + bounds.h <= clip.y) return null;
        }
        return .{ .map = map, .bounds = bounds };
    }
};

const PaintedNode = struct {
    map: Paint,
    bounds: draw.Rect,

    pub fn childScope(p: PaintedNode, clip: ?draw.Rect, clips: bool) PaintScope {
        if (!clips) return .{ .map = p.map, .clip = clip };
        const parent = clip orelse return .{ .map = p.map, .clip = p.bounds };
        const left = @max(parent.x, p.bounds.x);
        const top = @max(parent.y, p.bounds.y);
        const right = @min(parent.x + parent.w, p.bounds.x + p.bounds.w);
        const bottom = @min(parent.y + parent.h, p.bounds.y + p.bounds.h);
        return .{ .map = p.map, .clip = .{ .x = left, .y = top, .w = right - left, .h = bottom - top } };
    }
};

fn patchScope(t: *const Tree, ancestor: ?Index) ?PaintScope {
    const index = ancestor orelse return .{};
    const n = &t.nodes[index];
    if (n.paint_subtree) return null;
    const scope = patchScope(t, n.parent) orelse return null;
    const painted = scope.enter(t, n) orelse return null;
    return painted.childScope(scope.clip, n.p.clip);
}

const Geometry = struct { map: Paint, visible: bool };

pub fn paintGeometry(t: *const Tree, index: Index) Geometry {
    const n = &t.nodes[index];
    const parent: Geometry = if (n.parent) |i| paintGeometry(t, i) else .{ .map = .{}, .visible = true };
    return .{ .map = parent.map.compose(n), .visible = parent.visible and n.p.visible };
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
