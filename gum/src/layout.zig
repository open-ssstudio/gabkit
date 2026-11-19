//! Gum layout for the supported subset, ported from `GraphicalUiElement.cs` (`UpdateLayout`, `UpdateWidth`,
//! `UpdateHeight`, `UpdatePosition`, `GetMaxCellWidth/Height`, `GetRequiredParentWidth/Height`) and the text sizing
//! of `Text.cs`.
//!
//! The Gum update order is kept: a node sizes itself from its parent's dimensions, a children-dependent dimension
//! first sizes the children that do not depend on the parent ("absolute" children, per axis), ratio children are
//! sized after their siblings, and positions are assigned in child order so stacks see the previous sibling.
//! Positions stored on a node are relative to the parent's top-left corner.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const font = @import("font.zig");
const tree = @import("tree.zig");
const text_cache = @import("text_cache.zig");
const Node = tree.Node;
const Tree = tree.Tree;

pub const Error = error{ MissingFont, NameTooLong, OutOfMemory };

const Axis = enum { x, y };

const wu_absolute = 0;
const wu_percent_parent = 1;
const wu_relative_parent = 2;
const wu_percent_file = 3;
const wu_relative_children = 4;
const wu_percent_other = 5;
const wu_maintain_aspect = 6;
const wu_ratio = 7;
const wu_relative_max = 10;

const Gen = enum { small, large, middle, middle_inv, percentage, baseline };

fn gen(u: u8) Gen {
    return switch (u) {
        2, 3 => .percentage,
        4, 5 => .large,
        6, 7 => .middle,
        8 => .middle_inv,
        9 => .baseline,
        else => .small,
    };
}

const Dep = enum { none, parent, children, siblings };

fn dep(u: u8) Dep {
    return switch (u) {
        wu_percent_parent, wu_relative_parent, wu_relative_max => .parent,
        wu_relative_children => .children,
        wu_ratio => .siblings,
        else => .none,
    };
}

pub const TextBlock = struct {
    font: *const data.Font,
    wrapped: font.Wrapped,
    /// `Text.WrappedTextWidth` / `WrappedTextHeight` (font scale applied, line height multiplier in the height).
    w: f32,
    h: f32,
};

const Ctx = struct {
    t: *Tree,
    a: Allocator,

    fn texSize(c: Ctx, n: *const Node) ?struct { w: f32, h: f32 } {
        if (n.p.source.len == 0) return null;
        const i = c.t.tex_index.get(n.p.source) orelse return null;
        const tx = c.t.data.textures[i];
        return .{ .w = @floatFromInt(tx.w), .h = @floatFromInt(tx.h) };
    }

    fn hasTexture(n: *const Node) bool {
        return n.kind == .sprite or n.kind == .nine_slice;
    }

    /// `SourceRectangle` set by Gum for TextureAddress.Custom (before dimensions are known).
    fn customRect(n: *const Node) ?struct { w: f32, h: f32 } {
        if (!hasTexture(n) or n.p.tex_addr != 1) return null;
        return .{ .w = @floatFromInt(n.p.tex_w), .h = @floatFromInt(n.p.tex_h) };
    }
};

/// Measures and wraps a text node's string at `wrap_w` (null: unconstrained), `Text.UpdateLines` and
/// `GetRequiredWidthAndHeight`. Served from the node's cache (text_cache.zig) when the text, its font properties and
/// the effective wrap width are unchanged; `a` holds only temporaries. The result is valid until the next
/// measurement of `n`.
pub fn measureText(t: *Tree, a: Allocator, n: *Node, wrap_w: ?f32) Error!TextBlock {
    const c = try textCache(t, n);
    var ww: ?i32 = null;
    if (wrap_w) |w| {
        if (n.p.font_scale > 0 and std.math.isFinite(w)) {
            ww = data.sat(i32, @ceil(w / n.p.font_scale), 1e7);
        }
    }
    const e = c.find(ww) orelse blk: {
        const max_lines: ?usize = if (n.p.max_lines) |m| @intCast(@max(m, 0)) else null;
        const lines = try font.wrap(a, c.font.?, c.codepoints(), ww, max_lines);
        break :blk try c.store(t.arena.allocator(), ww, lines, n.p.font_scale, n.p.line_mult);
    };
    return .{ .font = c.font.?, .wrapped = e.wrapped, .w = e.w, .h = e.h };
}

/// The node's text cache, refilled when its text or font properties changed.
fn textCache(t: *Tree, n: *Node) Error!*text_cache.TextCache {
    const p = &n.p;
    const key: text_cache.Key = .{
        .font = p.font,
        .font_size = p.font_size,
        .bold = p.bold,
        .italic = p.italic,
        .outline = p.outline,
        .use_custom = p.use_custom,
        .custom_font = p.custom_font,
        .smooth = p.smooth,
        .font_scale = p.font_scale,
        .line_mult = p.line_mult,
        .max_lines = p.max_lines,
    };
    const c = &n.text_cache;
    if (c.matches(p.text, &key)) return c;
    var buf: [256]u8 = undefined;
    const f = t.fontFor(n, &buf) catch |e| {
        c.valid = false;
        return switch (e) {
            error.MissingFont => error.MissingFont,
            error.NameTooLong => error.NameTooLong,
        };
    };
    try c.reset(t.arena.allocator(), p.text, key, f);
    return c;
}

// ── sizing ───────────────────────────────────────────────────────────────────────────────────

/// True when the child's size and position along `axis` do not depend on the parent
/// (`GetChildLayoutType(XOrY, parent) == Absolute`), so the parent may measure them first.
fn isAbsolute(n: *const Node, axis: Axis) bool {
    const p = &n.p;
    const unit = if (axis == .x) p.wu else p.hu;
    const not_parent_dep = dep(unit) != .parent or unit == wu_relative_max;
    if (!not_parent_dep) return false;
    return switch (gen(if (axis == .x) p.xu else p.yu)) {
        .small, .large, .middle, .middle_inv => true,
        .baseline => axis == .y,
        .percentage => false,
    };
}

fn dimFromEdges(small_in: f32, big_in: f32, g: Gen) f32 {
    switch (g) {
        .small => return @max(0, big_in),
        .middle, .middle_inv => return 2 * @max(@abs(small_in), @abs(big_in)),
        .large, .baseline => return -@min(0, small_in),
        .percentage => return 0,
    }
}

fn requiredParentW(n: *const Node, parent: *const Node) f32 {
    const p = &n.p;
    if (parent.p.layout == 2 and gen(p.xu) != .small) return n.w;
    var small = p.x;
    if (p.xo == 1) small = p.x - n.w / 2 else if (p.xo == 2) small = p.x - n.w;
    var big = p.x;
    if (p.xo == 1) big = p.x + n.w / 2;
    if (p.xo == 0) big = p.x + n.w;
    return dimFromEdges(small, big, gen(p.xu));
}

fn descender(c: Ctx, n: *Node) f32 {
    var buf: [256]u8 = undefined;
    const f = c.t.fontFor(n, &buf) catch return 0;
    return @floatFromInt(f.line_height - f.base);
}

fn requiredParentH(c: Ctx, n: *Node, parent: *const Node) f32 {
    const p = &n.p;
    if (parent.p.layout == 1 and gen(p.yu) != .small) return n.h;
    var small = p.y;
    const g = gen(p.yu);
    if (g == .middle_inv) small *= -1;
    if (p.yo == 1) {
        small = p.y - n.h / 2;
    } else if (p.yo == 3) {
        small = if (n.kind == .text) p.y - n.h + descender(c, n) * p.font_scale else p.y - n.h;
    } else if (p.yo == 2) {
        small = p.y - n.h;
    }
    var big = p.y;
    if (p.yo == 1) big = p.y + n.h / 2;
    if (p.yo == 0) big = p.y + n.h;
    return dimFromEdges(small, big, g);
}

fn considered(n: *const Node, axis: Axis) bool {
    return isAbsolute(n, axis) and !n.p.ignored and n.p.visible;
}

fn maxCellW(c: Ctx, n: *const Node, start: f32) f32 {
    var cell = start;
    var counted = false;
    for (n.children.items) |ch| {
        if (!considered(ch, .x)) continue;
        var ew = requiredParentW(ch, n);
        if (ch.p.wu == wu_relative_max) ew = maxCellW(c, ch, 0) + ch.p.w;
        if (n.p.layout == 2) {
            if (counted) {
                const with_spacing = cell + n.p.spacing;
                if (n.p.max_w != null and with_spacing > n.p.max_w.?) break;
                cell = with_spacing;
            }
            const with_el = cell + ew;
            if (n.p.max_w != null and with_el > n.p.max_w.?) break;
            cell = with_el;
        } else {
            cell = @max(cell, ew);
        }
        counted = true;
    }
    return cell;
}

fn maxCellH(c: Ctx, n: *const Node, start: f32) f32 {
    var cell = start;
    var counted = false;
    for (n.children.items) |ch| {
        if (!considered(ch, .y)) continue;
        var eh = requiredParentH(c, ch, n);
        if (ch.p.hu == wu_relative_max) eh = maxCellH(c, ch, 0) + ch.p.h;
        if (n.p.layout == 1) {
            if (counted) {
                const with_spacing = cell + n.p.spacing;
                if (n.p.max_h != null and with_spacing > n.p.max_h.?) break;
                cell = with_spacing;
            }
            const with_el = cell + eh;
            if (n.p.max_h != null and with_el > n.p.max_h.?) break;
            cell = with_el;
        } else {
            cell = @max(cell, eh);
        }
        counted = true;
    }
    return cell;
}

/// Sizes the children that a children-dependent dimension of `n` measures (absolute along `axis`).
fn sizeMeasuredChildren(c: Ctx, n: *Node, axis: Axis) Error!void {
    for (n.children.items) |ch| {
        if (isAbsolute(ch, axis)) try updateDimensions(c, ch, n.w, n.h);
    }
}

fn ratioSize(n: *const Node, axis: Axis, pdim: f32) f32 {
    const p = &n.p;
    const v = if (axis == .x) p.w else p.h;
    if (v == 0) return 0;
    const parent = n.parent orelse return 0;
    var split = pdim;
    var visible: f32 = 0;
    var total_ratio: f32 = 0;
    for (parent.children.items) |s| {
        if (s == n or !s.p.visible) continue;
        visible += 1;
        const unit = if (axis == .x) s.p.wu else s.p.hu;
        const sv = if (axis == .x) s.p.w else s.p.h;
        switch (unit) {
            wu_absolute => split -= sv,
            wu_relative_parent => split -= pdim + sv,
            wu_percent_parent => split -= pdim * sv / 100,
            wu_ratio => total_ratio += sv,
            else => split -= if (axis == .x) s.w else s.h,
        }
    }
    const stacks_here = (axis == .x and parent.p.layout == 2) or (axis == .y and parent.p.layout == 1);
    if (stacks_here and parent.p.spacing != 0) split -= visible * parent.p.spacing;
    total_ratio += v;
    return if (total_ratio > 0) split * (v / total_ratio) else split;
}

fn sizeAxis(c: Ctx, n: *Node, axis: Axis, pw: f32, ph: f32) Error!f32 {
    const p = &n.p;
    const v = if (axis == .x) p.w else p.h;
    const unit = if (axis == .x) p.wu else p.hu;
    const pdim = if (axis == .x) pw else ph;
    var out: f32 = v;
    switch (unit) {
        wu_percent_parent => out = pdim * v / 100,
        wu_relative_parent => out = pdim + v,
        wu_percent_file => {
            out = 64 * v / 100;
            if (Ctx.hasTexture(n)) {
                if (p.tex_addr != 0) {
                    const tv = if (axis == .x) p.tex_w else p.tex_h;
                    if (tv > 0) out = @as(f32, @floatFromInt(tv)) * v / 100;
                }
                if (c.texSize(n)) |s| out = (if (axis == .x) s.w else s.h) * v / 100;
                if (Ctx.customRect(n)) |r| out = (if (axis == .x) r.w else r.h) * v / 100;
            }
        },
        wu_percent_other => out = (if (axis == .x) n.h else n.w) * v / 100,
        wu_maintain_aspect => {
            out = 64 * v / 100;
            if (Ctx.hasTexture(n)) {
                const ts = c.texSize(n);
                const aspect: f32 = if (ts) |s| s.w / s.h else 1;
                if (axis == .x) {
                    out = n.h * aspect * v / 100;
                    if (Ctx.customRect(n)) |r| {
                        const scale: f32 = if (r.h != 0) n.h / r.h else 1;
                        out = r.w * scale * v / 100;
                    }
                } else {
                    out = n.w * (v / 100) / aspect;
                    if (Ctx.customRect(n)) |r| {
                        const scale: f32 = if (r.w != 0) n.w / r.w else 1;
                        out = r.h * scale * v / 100;
                    }
                }
            }
        },
        wu_ratio => out = ratioSize(n, axis, pdim),
        wu_relative_children => {
            var start: f32 = 0;
            if (n.kind == .text and n.p.text.len != 0) {
                if (axis == .x) {
                    start = (try measureText(c.t, c.a, n, null)).w;
                } else {
                    const wrap_w: ?f32 = if (p.wu == wu_relative_children) p.max_w else n.w;
                    start = (try measureText(c.t, c.a, n, wrap_w)).h;
                }
            }
            try sizeMeasuredChildren(c, n, axis);
            out = (if (axis == .x) maxCellW(c, n, start) else maxCellH(c, n, start)) + v;
        },
        wu_relative_max => {
            try sizeMeasuredChildren(c, n, axis);
            const children = (if (axis == .x) maxCellW(c, n, 0) else maxCellH(c, n, 0)) + v;
            out = @max(pdim, children);
        },
        else => {},
    }
    const mx = if (axis == .x) p.max_w else p.max_h;
    const mn = if (axis == .x) p.min_w else p.min_h;
    if (mx) |m| if (out > m) {
        out = m;
    };
    if (mn) |m| if (out < m) {
        out = m;
    };
    return out;
}

fn updateDimensions(c: Ctx, n: *Node, pw: f32, ph: f32) Error!void {
    const wu = n.p.wu;
    const hu = n.p.hu;
    if ((wu == wu_percent_other and hu == wu_percent_other) or (wu == wu_maintain_aspect and hu == wu_maintain_aspect)) {
        n.w = n.p.w;
        n.h = n.p.h;
    } else if (wu == wu_percent_other or wu == wu_maintain_aspect) {
        n.h = try sizeAxis(c, n, .y, pw, ph);
        n.w = try sizeAxis(c, n, .x, pw, ph);
    } else {
        n.w = try sizeAxis(c, n, .x, pw, ph);
        n.h = try sizeAxis(c, n, .y, pw, ph);
    }
}

// ── positioning ──────────────────────────────────────────────────────────────────────────────

fn position(c: Ctx, n: *Node, parent: ?*Node, pw: f32, ph: f32) void {
    const p = &n.p;
    var idx: usize = 0;
    var prev: ?*Node = null;
    var stacks = false;
    var parent_layout: u8 = 0;
    if (parent) |pr| {
        parent_layout = pr.p.layout;
        stacks = parent_layout == 1 or parent_layout == 2;
        for (pr.children.items, 0..) |s, i| if (s == n) {
            idx = i;
            break;
        };
        var j = idx;
        while (j > 0) {
            j -= 1;
            if (pr.children.items[j].p.visible) {
                prev = pr.children.items[j];
                break;
            }
        }
    }

    // stack offset
    var pox: f32 = 0;
    var poy: f32 = 0;
    if (stacks) if (prev) |pv| {
        if (parent_layout == 2) {
            pox = pv.x + pv.w + parent.?.p.spacing;
        } else {
            poy = pv.y + pv.h + parent.?.p.spacing;
        }
    };

    // AdjustParentOriginOffsetsByUnits: Large/Middle/Baseline replace the stack offset unless forced to small
    const gx = gen(p.xu);
    const gy = gen(p.yu);
    {
        const force = (gx == .middle or gx == .middle_inv or gx == .large) and parent_layout == 2 and idx > 0;
        var value: f32 = 0;
        if (!force) {
            if (gx == .large) value = pw else if (gx == .middle or gx == .middle_inv) value = pw / 2;
        }
        if (gx != .small and !force) pox = value;
    }
    {
        const force = (gy == .middle or gy == .middle_inv or gy == .large or gy == .baseline or gy == .percentage) and parent_layout == 1 and idx > 0;
        var value: f32 = 0;
        if (!force) {
            switch (gy) {
                .large => value = ph,
                .middle, .middle_inv => value = ph / 2,
                .baseline => value = ph,
                else => {},
            }
        }
        if (gy != .small and !force) poy = value;
    }

    // AdjustOffsetsByUnits
    const ux: f32 = if (gx == .percentage) pw * p.x / 100 else p.x;
    const uy: f32 = switch (gy) {
        .percentage => ph * p.y / 100,
        .middle_inv => -p.y,
        else => p.y,
    };

    // AdjustOffsetsByOrigin
    var ox: f32 = 0;
    if (p.xo == 1) ox = -n.w / 2 else if (p.xo == 2) ox = -n.w;
    var oy: f32 = 0;
    if (p.yo == 1) {
        oy = -n.h / 2;
    } else if (p.yo == 3) {
        oy = if (n.kind == .text) -n.h + descender(c, n) * p.font_scale else -n.h;
    } else if (p.yo == 2) {
        oy = -n.h;
    }

    n.x = ux + ox + pox;
    n.y = uy + oy + poy;
}

fn sizeChildren(c: Ctx, n: *Node) Error!void {
    // children that do not depend on siblings first, then ratio children
    for (n.children.items) |ch| {
        if (ch.p.wu != wu_ratio and ch.p.hu != wu_ratio) try updateDimensions(c, ch, n.w, n.h);
    }
    for (n.children.items) |ch| {
        if (ch.p.wu == wu_ratio or ch.p.hu == wu_ratio) try updateDimensions(c, ch, n.w, n.h);
    }
}

fn layoutChildren(c: Ctx, n: *Node) Error!void {
    try sizeChildren(c, n);
    for (n.children.items) |ch| {
        position(c, ch, n, n.w, n.h);
        try layoutChildren(c, ch);
    }
}

/// Lays out the whole tree against a canvas of `canvas_w` x `canvas_h`. Results are in `Node.x/y/w/h`, and
/// `Tree.layout_key` records what they were computed from.
pub fn layout(t: *Tree, canvas_w: f32, canvas_h: f32) Error!void {
    t.layout_key = null;
    _ = t.scratch.reset(.retain_capacity);
    const c: Ctx = .{ .t = t, .a = t.scratch.allocator() };
    const root = t.root;
    try fullPass(c, root, canvas_w, canvas_h);
    probeSave(root);
    try fullPass(c, root, canvas_w, canvas_h);
    t.layout_settled = probeRestore(root);
    t.clearLayoutDirty();
    t.paint_full = true; // anything may have moved
    t.layout_key = .{ .rev = t.rev, .w = canvas_w, .h = canvas_h };
}

fn fullPass(c: Ctx, root: *Node, canvas_w: f32, canvas_h: f32) Error!void {
    try updateDimensions(c, root, canvas_w, canvas_h);
    position(c, root, null, canvas_w, canvas_h);
    try layoutChildren(c, root);
}

/// Records `n`'s subtree rectangles before a probe pass.
fn probeSave(n: *Node) void {
    n.probe_rect = .{ n.x, n.y, n.w, n.h };
    for (n.children.items) |ch| probeSave(ch);
}

/// Puts back the rectangles `probeSave` recorded; true when the probe pass reproduced every one bit for bit.
fn probeRestore(n: *Node) bool {
    const r = n.probe_rect;
    var same = @as(u32, @bitCast(r[0])) == @as(u32, @bitCast(n.x)) and @as(u32, @bitCast(r[1])) == @as(u32, @bitCast(n.y)) and
        @as(u32, @bitCast(r[2])) == @as(u32, @bitCast(n.w)) and @as(u32, @bitCast(r[3])) == @as(u32, @bitCast(n.h));
    n.x = r[0];
    n.y = r[1];
    n.w = r[2];
    n.h = r[3];
    for (n.children.items) |ch| same = probeRestore(ch) and same;
    return same;
}

/// Lays out when the tree changed or the canvas size differs from the last layout. Returns true when it ran.
/// After changes made through the setters at the same canvas size it re-lays out only the subtrees they can
/// affect (`relayout`), with the same result as `layout`. Used by `controls.Ui` and by hosts without it.
///
/// Every pass is followed by a probe pass whose result is discarded: when it differs, the layout is not a fixed point
/// (`Tree.layout_settled`), and laying out only part of it would leave the rest where a full layout no longer puts
/// it, so `ensure` lays out everything until a pass settles. The kept result is always the first pass, as before.
pub fn ensure(t: *Tree, canvas_w: f32, canvas_h: f32) Error!bool {
    if (t.layout_key) |k| {
        if (k.eql(.{ .rev = t.rev, .w = canvas_w, .h = canvas_h })) return false;
        if (!t.layout_full and t.layout_settled and k.w == canvas_w and k.h == canvas_h and try relayout(t)) {
            t.layout_key = .{ .rev = t.rev, .w = canvas_w, .h = canvas_h };
            return true;
        }
    }
    try layout(t, canvas_w, canvas_h);
    return true;
}

/// True when `n`'s own size depends on its children (Gum re-lays out the parent of a changed child for these).
fn sizedByChildren(n: *const Node) bool {
    return n.p.wu == wu_relative_children or n.p.hu == wu_relative_children or
        n.p.wu == wu_relative_max or n.p.hu == wu_relative_max;
}

/// Re-lays out the subtrees `Tree.layout_dirty` can affect. A changed node can move its siblings (stacks, ratio
/// sizes, visibility) and resize every ancestor sized by its children, so the unit is the parent of the highest
/// such ancestor: a node whose size does not depend on what changed, laid out again from its unchanged size exactly
/// as `layout` would (`layoutChildren`). Nodes whose geometry changed are queued for re-emission with their
/// descendants. Returns false, laying out nothing, when a unit would be the root: then `layout` runs instead.
fn relayout(t: *Tree) Error!bool {
    // A failure leaves geometry half updated and moved nodes unqueued: the retry lays out and emits everything.
    errdefer t.layout_full = true;
    _ = t.scratch.reset(.retain_capacity);
    const c: Ctx = .{ .t = t, .a = t.scratch.allocator() };
    var units: std.ArrayList(*Node) = .empty;
    defer for (units.items) |u| {
        u.relayout_unit = false;
    };
    for (t.layout_dirty.items) |d| {
        var u = d;
        while (u.parent) |p| {
            if (!sizedByChildren(p)) break;
            u = p;
        }
        const unit = u.parent orelse return false;
        if (unit.relayout_unit) continue;
        unit.relayout_unit = true;
        try units.append(c.a, unit);
    }
    for (units.items) |unit| {
        var up = unit.parent;
        const covered = while (up) |a| : (up = a.parent) {
            if (a.relayout_unit) break true;
        } else false;
        if (covered) continue; // an ancestor unit lays this one out too
        for (unit.children.items) |ch| saveRects(ch);
        try layoutChildren(c, unit);
        for (unit.children.items) |ch| probeSave(ch);
        try layoutChildren(c, unit);
        for (unit.children.items) |ch| {
            if (!probeRestore(ch)) t.layout_settled = false;
        }
        for (unit.children.items) |ch| markMoved(t, ch, false);
    }
    t.clearLayoutDirty();
    return true;
}

fn saveRects(n: *Node) void {
    n.old_rect = .{ n.x, n.y, n.w, n.h };
    for (n.children.items) |ch| saveRects(ch);
}

/// Queues for re-emission every node whose rectangle changed, and all descendants of one (their absolute position
/// moved with it).
fn markMoved(t: *Tree, n: *Node, parent_moved: bool) void {
    if (t.paint_full) return;
    const r = n.old_rect;
    const moved = parent_moved or r[0] != n.x or r[1] != n.y or r[2] != n.w or r[3] != n.h;
    if (moved) t.markPaint(n);
    for (n.children.items) |ch| markMoved(t, ch, moved);
}

/// Absolute top-left corner of `n` in canvas pixels.
pub fn absolutePos(n: *const Node) struct { x: f32, y: f32 } {
    var x: f32 = 0;
    var y: f32 = 0;
    var cur: ?*const Node = n;
    while (cur) |c| : (cur = c.parent) {
        x += c.x;
        y += c.y;
    }
    return .{ .x = x, .y = y };
}

// ── tests ────────────────────────────────────────────────────────────────────────────────────

/// Builds a Data with Gum's four standards and one screen `S` whose instances (of any standard) are configured by
/// per-instance variable lists. Textures: `Kit/t.png` 64x32, `Kit/n.png` 48x48, a font page. Font: `Test` at size 10
/// (`FontCache/Font10Test.fnt`): line height 12, base 10, glyphs A-Z and space, advance 6, 5x8 pixels, yoffset 2.
/// Used by the layout, emit and tree fixtures.
pub const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    d: data.Data = .{},

    pub const container = 0;
    pub const text = 1;
    pub const sprite = 2;
    pub const nine_slice = 3;

    pub fn init(gpa: Allocator) Fixture {
        return .{ .arena = .init(gpa) };
    }
    pub fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    pub const Spec = struct {
        name: []const u8,
        parent: []const u8 = "",
        base: u32 = container,
        vars: []const struct { []const u8, data.Value } = &.{},
    };

    fn v(name: []const u8, value: data.Value) data.Var {
        return .{ .inst = "", .name = name, .prop = data.Prop.parse(name), .value = value };
    }

    pub fn build(f: *Fixture, specs: []const Spec) !void {
        const a = f.arena.allocator();
        const std_container = [_]data.Var{ v("Width", .{ .float = 150 }), v("Height", .{ .float = 150 }), v("HasEvents", .{ .boolean = true }) };
        const std_text = [_]data.Var{
            v("Width", .{ .float = 100 }),  v("Height", .{ .float = 50 }),
            v("Font", .{ .str = "Test" }),  v("FontSize", .{ .int = 10 }),
            v("Text", .{ .str = "Hello" }), v("LineHeightMultiplier", .{ .float = 1 }),
        };
        const std_sprite = [_]data.Var{
            v("Width", .{ .float = 100 }),  v("Height", .{ .float = 100 }),
            v("WidthUnits", .{ .int = 3 }), v("HeightUnits", .{ .int = 3 }),
        };
        const std_nine = [_]data.Var{ v("Width", .{ .float = 64 }), v("Height", .{ .float = 64 }), v("BorderScale", .{ .float = 1 }) };
        const standards = [_]struct { []const u8, data.Kind, []const data.Var }{
            .{ "Container", .container, &std_container },
            .{ "Text", .text, &std_text },
            .{ "Sprite", .sprite, &std_sprite },
            .{ "NineSlice", .nine_slice, &std_nine },
        };
        var els: std.ArrayList(data.Element) = .empty;
        for (standards) |st| {
            try els.append(a, .{ .name = st[0], .kind = st[1], .root_kind = st[1], .default = .{ .vars = try a.dupe(data.Var, st[2]) } });
        }
        var vars: std.ArrayList(data.Var) = .empty;
        var insts: std.ArrayList(data.Instance) = .empty;
        for (specs) |sp| {
            try insts.append(a, .{ .name = sp.name, .base = sp.base });
            if (sp.parent.len != 0) try vars.append(a, .{ .inst = sp.name, .name = "Parent", .prop = .Parent, .value = .{ .str = sp.parent } });
            for (sp.vars) |kv| {
                try vars.append(a, .{ .inst = sp.name, .name = kv[0], .prop = data.Prop.parse(kv[0]), .value = kv[1] });
            }
        }
        try els.append(a, .{ .name = "S", .kind = .screen, .default = .{ .vars = vars.items }, .instances = insts.items });
        f.d.elements = els.items;

        f.d.textures = try a.dupe(data.Texture, &.{
            .{ .path = "Kit/t.png", .w = 64, .h = 32 },
            .{ .path = "Kit/n.png", .w = 48, .h = 48 },
            .{ .path = "FontCache/Font10Test_0.png", .w = 64, .h = 64 },
        });
        var chars: std.ArrayList(data.Char) = .empty;
        try chars.append(a, .{ .id = ' ', .x = 0, .y = 0, .w = 0, .h = 0, .xoffset = 0, .yoffset = 0, .xadvance = 6, .page = 0 });
        var c: u32 = 'A';
        while (c <= 'Z') : (c += 1) {
            try chars.append(a, .{ .id = c, .x = @intCast((c - 'A') * 2), .y = 0, .w = 5, .h = 8, .xoffset = 0, .yoffset = 2, .xadvance = 6, .page = 0 });
        }
        f.d.fonts = try a.dupe(data.Font, &.{.{ .name = "FontCache/Font10Test.fnt", .line_height = 12, .base = 10, .outline = 0, .pages = &.{2}, .chars = chars.items }});
    }
};

fn expectRect(n: *const Node, x: f32, y: f32, w: f32, h: f32) !void {
    const eps = 0.001;
    try std.testing.expectApproxEqAbs(x, n.x, eps);
    try std.testing.expectApproxEqAbs(y, n.y, eps);
    try std.testing.expectApproxEqAbs(w, n.w, eps);
    try std.testing.expectApproxEqAbs(h, n.h, eps);
}

fn vf(v: f32) data.Value {
    return .{ .float = v };
}
fn vi(v: i32) data.Value {
    return .{ .int = v };
}

fn run(fx: *Fixture, specs: []const Fixture.Spec) !*Tree {
    try fx.build(specs);
    const t = try Tree.init(std.testing.allocator, &fx.d, "S");
    errdefer t.deinit();
    try layout(t, 540, 960);
    return t;
}

test "units: absolute, percentage and relative to parent, origins" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "P", .vars = &.{ .{ "Width", vf(200) }, .{ "Height", vf(100) }, .{ "X", vf(10) }, .{ "Y", vf(20) } } },
        .{ .name = "Pct", .parent = "P", .vars = &.{ .{ "WidthUnits", vi(1) }, .{ "Width", vf(50) }, .{ "HeightUnits", vi(2) }, .{ "Height", vf(-10) } } },
        .{ .name = "Centered", .parent = "P", .vars = &.{ .{ "Width", vf(40) }, .{ "Height", vf(20) }, .{ "XUnits", vi(6) }, .{ "XOrigin", vi(1) }, .{ "YUnits", vi(7) }, .{ "YOrigin", vi(1) } } },
        .{ .name = "BR", .parent = "P", .vars = &.{ .{ "Width", vf(30) }, .{ "Height", vf(30) }, .{ "XUnits", vi(4) }, .{ "XOrigin", vi(2) }, .{ "YUnits", vi(5) }, .{ "YOrigin", vi(2) }, .{ "X", vf(-5) }, .{ "Y", vf(-5) } } },
    });
    defer t.deinit();
    try expectRect(t.find("P").?, 10, 20, 200, 100);
    try expectRect(t.find("Pct").?, 0, 0, 100, 90);
    try expectRect(t.find("Centered").?, 80, 40, 40, 20);
    try expectRect(t.find("BR").?, 200 - 5 - 30, 100 - 5 - 30, 30, 30);
}

test "stacks with spacing, invisible siblings skipped, relative to children" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Col", .vars = &.{ .{ "ChildrenLayout", vi(1) }, .{ "StackSpacing", vf(4) }, .{ "WidthUnits", vi(4) }, .{ "Width", vf(0) }, .{ "HeightUnits", vi(4) }, .{ "Height", vf(0) } } },
        .{ .name = "A", .parent = "Col", .vars = &.{ .{ "Width", vf(30) }, .{ "Height", vf(10) } } },
        .{ .name = "Hidden", .parent = "Col", .vars = &.{ .{ "Width", vf(99) }, .{ "Height", vf(99) }, .{ "Visible", .{ .boolean = false } } } },
        .{ .name = "B", .parent = "Col", .vars = &.{ .{ "Width", vf(50) }, .{ "Height", vf(20) } } },
        .{ .name = "Row", .vars = &.{ .{ "ChildrenLayout", vi(2) }, .{ "StackSpacing", vf(2) }, .{ "Y", vf(100) }, .{ "WidthUnits", vi(4) }, .{ "Width", vf(0) } } },
        .{ .name = "R1", .parent = "Row", .vars = &.{ .{ "Width", vf(10) }, .{ "Height", vf(10) } } },
        .{ .name = "R2", .parent = "Row", .vars = &.{ .{ "Width", vf(15) }, .{ "Height", vf(12) } } },
    });
    defer t.deinit();
    try expectRect(t.find("Col").?, 0, 0, 50, 10 + 4 + 20);
    try expectRect(t.find("A").?, 0, 0, 30, 10);
    try expectRect(t.find("B").?, 0, 14, 50, 20);
    try expectRect(t.find("Row").?, 0, 100, 10 + 2 + 15, 150);
    try expectRect(t.find("R2").?, 12, 0, 15, 12);
}

test "ratio siblings split the remaining space" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "Row", .vars = &.{ .{ "ChildrenLayout", vi(2) }, .{ "StackSpacing", vf(10) }, .{ "Width", vf(310) }, .{ "Height", vf(50) } } },
        .{ .name = "Fixed", .parent = "Row", .vars = &.{ .{ "Width", vf(60) }, .{ "Height", vf(50) } } },
        .{ .name = "R1", .parent = "Row", .vars = &.{ .{ "WidthUnits", vi(7) }, .{ "Width", vf(1) }, .{ "Height", vf(50) } } },
        .{ .name = "R2", .parent = "Row", .vars = &.{ .{ "WidthUnits", vi(7) }, .{ "Width", vf(3) }, .{ "Height", vf(50) } } },
    });
    defer t.deinit();
    // 310 - 60 fixed - 2 gaps * 10 = 230, split 1:3
    try expectRect(t.find("R1").?, 70, 0, 57.5, 50);
    try expectRect(t.find("R2").?, 137.5, 0, 172.5, 50);
}

test "min/max clamps and percentage of other dimension" {
    var fx = Fixture.init(std.testing.allocator);
    defer fx.deinit();
    const t = try run(&fx, &.{
        .{ .name = "A", .vars = &.{ .{ "WidthUnits", vi(1) }, .{ "Width", vf(100) }, .{ "MaxWidth", vf(120) }, .{ "Height", vf(10) } } },
        .{ .name = "B", .vars = &.{ .{ "Width", vf(30) }, .{ "HeightUnits", vi(5) }, .{ "Height", vf(200) } } },
    });
    defer t.deinit();
    try std.testing.expectEqual(@as(f32, 120), t.find("A").?.w);
    try std.testing.expectEqual(@as(f32, 60), t.find("B").?.h);
}
