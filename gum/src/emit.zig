//! Draw list emission: walks a laid-out tree in paint order (parent, then children in order) and produces the
//! renderer contract in draw.zig.
//!
//! * Sprite: one quad; TextureAddress Entire / Custom / DimensionsBased pick the source rectangle.
//! * NineSlice: a `nine_slice` command (or a plain quad when CustomFrameTextureCoordinateWidth <= 0, as in Gum).
//! * Text: one quad per visible glyph, positioned as `BitmapFont.DrawTextLines` does (SnapToPixel mode, which Gum
//!   uses unless the font scale is not 1).
//! * ClipsChildren: `scissor_push` / `scissor_pop` around the children.
//! * Tint is Red/Green/Blue/Alpha of the node; Gum does not inherit alpha, only Visible.
//! * Every node records the command range of its subtree, `Node.cmd_begin..cmd_end`, in the list the emission produced
//!   (a hidden node and its descendants, and a node that draws nothing, get an empty range).

const std = @import("std");
const Allocator = std.mem.Allocator;
const draw = @import("draw.zig");
const data = @import("data.zig");
const font = @import("font.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const Node = tree.Node;
const Tree = tree.Tree;

pub const Error = layout.Error;

/// `NewTexture`: a patch (`Cache`) would need a texture the list does not have yet.
const EmitError = Error || error{NewTexture};

// Keep the innermost pivot as an anchor so even a very large scale leaves points at that pivot fixed.
const PaintMap = struct {
    x: Axis = .{},
    y: Axis = .{},
    border_scale: f64 = 1,

    const Axis = struct {
        s: f64 = 1,
        pivot: f64 = 0,
        at_pivot: f64 = 0,

        fn identity(m: Axis) bool {
            return m.s == 1 and m.pivot == m.at_pivot;
        }

        fn position(m: Axis, v: f64, offset: f64) f64 {
            if (m.identity()) return v + offset;
            const delta = (v - m.pivot) + offset;
            return if (delta == 0) m.at_pivot else m.at_pivot + delta * m.s;
        }

        fn compose(m: Axis, s: f32, d: f32, fraction: f32, origin: f32, size: f32) Axis {
            if (s == 1) {
                if (d == 0) return m;
                return .{ .s = m.s, .pivot = m.pivot, .at_pivot = m.at_pivot + m.s * d };
            }
            const pivot = @as(f64, origin) + @as(f64, fraction) * size;
            return .{ .s = m.s * s, .pivot = pivot, .at_pivot = m.position(pivot, d) };
        }

        fn coord(m: Axis, v: f32) f32 {
            return if (m.identity()) v else @floatCast(m.position(v, 0));
        }
    };

    fn withNode(parent: PaintMap, n: *const Node, ax: f32, ay: f32) PaintMap {
        const t = n.paint_transform;
        if (t.sx == 1 and t.sy == 1 and t.dx == 0 and t.dy == 0) return parent;
        return .{
            .x = parent.x.compose(t.sx, t.dx, t.px, ax, n.w),
            .y = parent.y.compose(t.sy, t.dy, t.py, ay, n.h),
            .border_scale = parent.border_scale * @min(@as(f64, t.sx), t.sy),
        };
    }

    fn scale(v: f32, s: f64) f32 {
        return if (v == 0 or s == 1) v else @floatCast(@as(f64, v) * s);
    }

    fn rect(m: PaintMap, r: draw.Rect) draw.Rect {
        return .{
            .x = m.x.coord(r.x),
            .y = m.y.coord(r.y),
            .w = scale(r.w, m.x.s),
            .h = scale(r.h, m.y.s),
        };
    }

    fn clip(m: PaintMap, n: *const Node, ax: f32, ay: f32) draw.Command {
        return .{ .scissor_push = m.rect(.{ .x = ax, .y = ay, .w = n.w, .h = n.h }) };
    }

    fn apply(m: PaintMap, commands: []draw.Command) void {
        if (m.x.identity() and m.y.identity() and m.border_scale == 1) return;
        for (commands) |*cmd| switch (cmd.*) {
            .quad => |*q| {
                q.dst = m.rect(q.dst);
                q.glyph_scale = scale(q.glyph_scale, m.y.s);
            },
            .nine_slice => |*q| {
                q.dst = m.rect(q.dst);
                q.dst_border = scale(q.dst_border, m.border_scale);
            },
            else => unreachable,
        };
    }
};

const Emitter = struct {
    t: *Tree,
    a: Allocator,
    cmds: std.ArrayList(draw.Command) = .empty,
    textures: std.ArrayList([]const u8) = .empty,
    /// data texture index -> command-list texture id
    remap: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Patching an existing list: its texture ids are fixed.
    frozen: bool = false,

    fn texId(e: *Emitter, di: u32) EmitError!u32 {
        if (e.remap.get(di)) |id| return id;
        if (e.frozen) return error.NewTexture;
        const id: u32 = @intCast(e.textures.items.len);
        try e.textures.append(e.a, e.t.data.textures[di].path);
        try e.remap.put(e.a, di, id);
        return id;
    }

    fn tint(n: *const Node) draw.Color {
        return .{ .r = n.p.r, .g = n.p.g, .b = n.p.b, .a = n.p.a };
    }

    /// `pax`/`pay`: the parent's absolute position (0 for the root); only text needs it apart from `ax`/`ay`.
    fn walk(e: *Emitter, n: *Node, ax: f32, ay: f32, pax: f32, pay: f32, parent: PaintMap) EmitError!void {
        const begin: u32 = @intCast(e.cmds.items.len);
        n.cmd_begin = begin;
        n.cmd_end = begin;
        n.cmd_self_end = begin;
        if (!n.p.visible) {
            e.emptyRanges(n, begin);
            return;
        }
        const map = parent.withNode(n, ax, ay);
        try e.own(n, ax, ay, pax, pay);
        map.apply(e.cmds.items[begin..]);
        n.cmd_self_end = @intCast(e.cmds.items.len);
        const clip = n.p.clips;
        if (clip) try e.cmds.append(e.a, map.clip(n, ax, ay));
        for (n.children.items) |c| try e.walk(c, ax + c.x, ay + c.y, ax, ay, map);
        if (clip) try e.cmds.append(e.a, .scissor_pop);
        n.cmd_end = @intCast(e.cmds.items.len);
    }

    /// The node's own commands, without its clip and children.
    fn own(e: *Emitter, n: *Node, ax: f32, ay: f32, pax: f32, pay: f32) EmitError!void {
        switch (n.kind) {
            .sprite => try e.sprite(n, ax, ay),
            .nine_slice => try e.nineSlice(n, ax, ay),
            .text => try e.text(n, pax, pay),
            else => {},
        }
    }

    /// The descendants of a node that is not drawn: an empty range at `at`, so a stale one never outlives a hide.
    fn emptyRanges(e: *Emitter, n: *Node, at: u32) void {
        for (n.children.items) |c| {
            c.cmd_begin = at;
            c.cmd_end = at;
            c.cmd_self_end = at;
            e.emptyRanges(c, at);
        }
    }

    const Src = struct { di: u32, rect: draw.Rect };

    /// Texture and source rectangle for a sprite-like node, or null when nothing is drawn.
    fn source(e: *Emitter, n: *const Node) ?Src {
        if (n.p.source.len == 0) return null;
        const di = e.t.tex_index.get(n.p.source) orelse return null;
        const tx = e.t.data.textures[di];
        const p = &n.p;
        const r: draw.Rect = switch (p.tex_addr) {
            1 => .{ .x = @floatFromInt(p.tex_l), .y = @floatFromInt(p.tex_t), .w = @floatFromInt(p.tex_w), .h = @floatFromInt(p.tex_h) },
            2 => .{
                .x = @floatFromInt(p.tex_l),
                .y = @floatFromInt(p.tex_t),
                .w = if (p.tex_ws != 0) @floatFromInt(data.sat(i32, n.w / p.tex_ws, 1e7)) else 0,
                .h = if (p.tex_hs != 0) @floatFromInt(data.sat(i32, n.h / p.tex_hs, 1e7)) else 0,
            },
            else => .{ .x = 0, .y = 0, .w = @floatFromInt(tx.w), .h = @floatFromInt(tx.h) },
        };
        if (r.w <= 0 or r.h <= 0) return null;
        return .{ .di = di, .rect = r };
    }

    fn sprite(e: *Emitter, n: *const Node, ax: f32, ay: f32) EmitError!void {
        if (n.w <= 0 or n.h <= 0 or n.p.a == 0) return;
        const s = e.source(n) orelse return;
        try e.cmds.append(e.a, .{ .quad = .{
            .texture = try e.texId(s.di),
            .src = s.rect,
            .dst = .{ .x = ax, .y = ay, .w = n.w, .h = n.h },
            .tint = tint(n),
        } });
    }

    fn nineSlice(e: *Emitter, n: *const Node, ax: f32, ay: f32) EmitError!void {
        if (n.w <= 0 or n.h <= 0 or n.p.a == 0) return;
        const s = e.source(n) orelse return;
        const dst: draw.Rect = .{ .x = ax, .y = ay, .w = n.w, .h = n.h };
        const tex = try e.texId(s.di);
        if (n.p.frame_w != null and n.p.frame_w.? <= 0) {
            try e.cmds.append(e.a, .{ .quad = .{ .texture = tex, .src = s.rect, .dst = dst, .tint = tint(n) } });
            return;
        }
        const border: f32 = if (n.p.frame_w) |fw| @round(fw) else @floatFromInt(@divTrunc(data.sat(i32, s.rect.w, 1e7) + 1, 3));
        try e.cmds.append(e.a, .{ .nine_slice = .{
            .texture = tex,
            .src = s.rect,
            .border = border,
            .dst_border = border * n.p.border_scale,
            .dst = dst,
            .tint = tint(n),
        } });
    }

    /// `MathFunctions.RoundToInt`: half away from zero.
    fn roundInt(v: f32) i32 {
        return data.sat(i32, @round(v), 1e9);
    }

    fn fi(v: i32) f32 {
        return @floatFromInt(v);
    }

    /// `Text.RenderCharacterByCharacter` and `BitmapFont.DrawTextLines` (no inline variables, no rotation, SnapToPixel
    /// mode), including the oversampled case: layout and alignment of the box come from the regular font at the
    /// nominal scale, the glyphs from the raster page at `FontScale * compensation`, lines stepping by the regular
    /// font's line height (`Text.DrawLineHeightMultiplier`).
    fn text(e: *Emitter, n: *Node, pax: f32, pay: f32) EmitError!void {
        const p = &n.p;
        if (p.text.len == 0 or p.a == 0) return;
        const tb = try layout.measureText(e.t, e.a, n, n.w);
        const raster = e.t.rasterFor(n, tb.font);
        const f = raster.font;
        const oversampled = f != tb.font;
        const fs = p.font_scale;
        const s = fs * raster.comp; // EffectiveFontScale
        const zoom = e.t.zoom;

        // The drawn font's own widths: alignment, and the line widths `DrawTextLines` aligns with.
        const wrapped = if (oversampled) try font.requiredSize(e.a, f, tb.wrapped.lines) else tb.wrapped;
        const drawn_w = if (oversampled) fi(wrapped.required_width) * s else tb.w; // Text.GetDrawnWidthForAlignment
        const eff_w = n.w;
        const eff_h = if (n.h != 0) n.h else tb.h;
        var off_x: f32 = 0;
        var off_y: f32 = 0;
        if (p.halign == 1) off_x = (eff_w - drawn_w) / 2 else if (p.halign == 2) off_x = eff_w - drawn_w;
        if (p.valign == 1) off_y = (eff_h - tb.h) / 2 else if (p.valign == 2) off_y = eff_h - tb.h;
        // `Text.UpdateIpsoForRendering`: the local position plus the alignment offset, then the parent's absolute
        // position, in that float order (it decides half-pixel ties at fractional zooms).
        const left = (n.x + off_x) + pax;
        const top = (n.y + off_y) + pay;

        var mult = p.line_mult;
        if (oversampled) {
            const drawn_lh = fi(f.line_height) * s;
            if (drawn_lh > 0) mult *= fi(tb.font.line_height) * fs / drawn_lh; // OversampledLineHeightRatio
        }
        const line_h = fi(f.line_height) * mult * s; // BitmapFont.EffectiveLineHeight

        // DrawTextLines in Gum 2026.11.2.1: a scale other than 1 draws every glyph free-floating, even when it lands on one
        // screen pixel per source pixel (zoom 3, scale 1/3); the drawer's per-glyph snap then rounds each position on its
        // own. (Gum's later "snap the block origin once" rule rounds some tie glyphs the other way.)
        const free_floating = s != 1;
        const x_px = roundInt(left * zoom);
        const y_px = roundInt(top * zoom);
        const outline: f32 = fi(f.outline);
        const color = tint(n);

        for (wrapped.lines, 0..) |line, li| {
            const lw = wrapped.widths[li];
            var ox: f32 = outline * s;
            if (p.halign == 2) ox += s * fi(wrapped.required_width - lw) else if (p.halign == 1) ox += s * fi(wrapped.required_width - lw) / 2;
            var line_offset: f32 = 0;
            for (line, 0..) |cp, ci| {
                const g = font.glyph(f, cp);
                const gx = fi(g.xoffset) * s;
                ox += gx;
                const dx = ox;
                const dy = fi(@intCast(li)) * line_h + fi(g.yoffset) * s;
                ox -= gx;
                ox += fi(g.xadvance) * s;
                const gw = fi(g.w) * s;
                const gh = fi(g.h) * s;
                if (ci == 0) {
                    line_offset = 0;
                    if (s != 1) {
                        line_offset = dx - fi(roundInt(dx * zoom)) / zoom;
                    } else line_offset = dx - fi(roundInt(dx));
                }
                if (cp == '\n' or cp == ' ' or cp == '\t' or g.w == 0 or g.h == 0) continue;
                var px: f32 = undefined;
                var py: f32 = undefined;
                if (free_floating) {
                    px = dx + left;
                    py = dy + top;
                } else {
                    px = fi(x_px + roundInt((dx + line_offset) * zoom)) / zoom;
                    py = fi(y_px + roundInt((dy + gh) * zoom)) / zoom - gh;
                }
                try e.cmds.append(e.a, .{ .quad = .{
                    .texture = try e.texId(f.pages[g.page]),
                    .src = .{ .x = @floatFromInt(g.x), .y = @floatFromInt(g.y), .w = @floatFromInt(g.w), .h = @floatFromInt(g.h) },
                    .dst = .{ .x = px, .y = py, .w = gw, .h = gh },
                    .tint = color,
                    .glyph_scale = s,
                } });
            }
        }
    }
};

/// Emits the draw list of an already laid-out tree. Everything is allocated in `a` (use an arena).
pub fn emit(t: *Tree, a: Allocator) Error!draw.CommandList {
    var e: Emitter = .{ .t = t, .a = a };
    try full(&e);
    return .{ .textures = e.textures.items, .commands = e.cmds.items };
}

fn full(e: *Emitter) Error!void {
    const t = e.t;
    const abs = layout.absolutePos(t.root);
    e.walk(t.root, abs.x, abs.y, 0, 0, .{}) catch |err| switch (err) {
        error.NewTexture => unreachable, // only when frozen
        else => |x| return x,
    };
    t.emit_epoch +%= 1;
    t.clearPaintDirty();
}

/// The last emitted draw list, kept until the tree changes, like uGUI's cached canvas mesh. After changes made
/// through the tree's setters it re-emits only the nodes they touched (`Tree.paint_dirty`), writing their commands
/// over the old ones in place when each node still produces as many, with the same arithmetic as a full emission;
/// otherwise, and after a generic `Tree.touch`, a resize, a zoom or text-scale change, it emits the whole list.
/// Keyed on `Tree.layout_key`: the revision and the canvas size of the last layout, so one cache may follow a host
/// that switches between trees.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    /// Temporaries of a patch.
    scratch: std.heap.ArenaAllocator,
    list: draw.CommandList = .{ .textures = &.{}, .commands = &.{} },
    /// The list's commands, writable for patches, and the emitter's texture numbering.
    cmds: []draw.Command = &.{},
    textures: std.ArrayList([]const u8) = .empty,
    remap: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    key: ?tree.LayoutKey = null,
    /// `Tree.emit_epoch` of the list: the tree's command ranges index it while equal.
    epoch: u32 = 0,
    /// Full emissions and patches so far; a cache hit changes neither.
    rebuilds: u64 = 0,
    patches: u64 = 0,

    pub const Span = struct { begin: u32, end: u32 };

    pub const Frame = struct {
        list: draw.CommandList,
        /// False when `list` is the same as the previous call's: a host with nothing else moving may skip drawing.
        changed: bool,
        /// Set when the list was patched in place: it has the same length as the previous one, and only commands in
        /// `[begin, end)` differ.
        patched: ?Span = null,
    };

    pub fn init(gpa: Allocator) Cache {
        return .{ .arena = .init(gpa), .scratch = .init(gpa) };
    }

    pub fn deinit(c: *Cache) void {
        c.arena.deinit();
        c.scratch.deinit();
    }

    /// Forgets the list; the next `get` emits.
    pub fn invalidate(c: *Cache) void {
        c.key = null;
    }

    /// The draw list of `t`, emitted again only when `t` was laid out from a different revision or canvas size
    /// than the cached list. The tree must be laid out after its last change (`controls.Ui` does it; otherwise
    /// `layout.ensure`). The list stays valid until the next `get` that returns `changed` or an error, or `deinit`.
    /// A patched list keeps the texture table of its last full emission: ids may then differ from a fresh emission's
    /// (a texture no longer drawn stays in the table), the paths they name do not.
    pub fn get(c: *Cache, t: *Tree) Error!Frame {
        std.debug.assert(t.isLaidOut()); // lay out after every change, or the list would use stale geometry
        const key = t.layout_key;
        if (key) |k| if (c.key) |old| {
            if (old.eql(k)) return .{ .list = c.list, .changed = false };
            const same_tree = old.rev >> 32 == k.rev >> 32; // revisions carry the tree id (tree.zig)
            if (same_tree and !t.paint_full and c.epoch == t.emit_epoch and old.w == k.w and old.h == k.h) {
                c.key = null;
                if (try c.patch(t)) |span| {
                    c.key = key;
                    if (span.begin == span.end) return .{ .list = c.list, .changed = false };
                    c.patches += 1;
                    return .{ .list = c.list, .changed = true, .patched = span };
                }
            }
        };
        c.key = null;
        _ = c.arena.reset(.retain_capacity);
        var e: Emitter = .{ .t = t, .a = c.arena.allocator() };
        try full(&e);
        c.cmds = e.cmds.items;
        c.textures = e.textures;
        c.remap = e.remap;
        c.list = .{ .textures = c.textures.items, .commands = c.cmds };
        c.epoch = t.emit_epoch;
        c.rebuilds += 1;
        if (t.isLaidOut()) c.key = key;
        return .{ .list = c.list, .changed = true };
    }

    /// Re-emits the own commands of every queued node over its old ones. Null when a node now produces a different
    /// number of commands or a new texture: the list may then be half patched, and the caller emits it all.
    fn patch(c: *Cache, t: *Tree) Error!?Span {
        _ = c.scratch.reset(.retain_capacity);
        var e: Emitter = .{ .t = t, .a = c.scratch.allocator(), .remap = c.remap, .frozen = true };
        var lo: u32 = std.math.maxInt(u32);
        var hi: u32 = 0;
        var path: [256]*Node = undefined;
        for (t.paint_dirty.items) |n| {
            // The root-to-node chain: absolute positions are summed root-down, as `walk` does, so they are the same
            // floats. A node under a hidden ancestor (or hidden itself) draws nothing.
            var len: usize = 0;
            var hidden = false;
            var cur: ?*Node = n;
            while (cur) |x| : (cur = x.parent) {
                if (len == path.len) return null;
                if (!x.p.visible) hidden = true;
                path[len] = x;
                len += 1;
            }
            if (hidden) continue;
            const root = path[len - 1];
            var ax = root.x;
            var ay = root.y;
            var pax: f32 = 0;
            var pay: f32 = 0;
            var map = (PaintMap{}).withNode(root, ax, ay);
            var i = len - 1;
            while (i > 0) {
                i -= 1;
                pax = ax;
                pay = ay;
                ax = ax + path[i].x;
                ay = ay + path[i].y;
                map = map.withNode(path[i], ax, ay);
            }
            e.cmds.clearRetainingCapacity();
            e.own(n, ax, ay, pax, pay) catch |err| switch (err) {
                error.NewTexture => return null,
                else => |x| return x,
            };
            if (e.cmds.items.len != n.cmd_self_end - n.cmd_begin) return null;
            map.apply(e.cmds.items);
            @memcpy(c.cmds[n.cmd_begin..n.cmd_self_end], e.cmds.items);
            var end = n.cmd_self_end;
            if (n.p.clips) {
                std.debug.assert(c.cmds[end] == .scissor_push);
                c.cmds[end] = map.clip(n, ax, ay);
                end += 1;
            }
            if (end > n.cmd_begin) {
                lo = @min(lo, n.cmd_begin);
                hi = @max(hi, end);
            }
        }
        t.clearPaintDirty();
        return if (lo < hi) .{ .begin = lo, .end = hi } else .{ .begin = 0, .end = 0 };
    }
};
