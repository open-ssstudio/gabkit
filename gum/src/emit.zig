//! Draw list emission: walks a laid-out tree in paint order (parent, then children in order) and produces the
//! renderer contract in draw.zig.
//!
//! * Sprite: one quad; TextureAddress Entire / Custom / DimensionsBased pick the source rectangle.
//! * NineSlice: a `nine_slice` command (or a plain quad when CustomFrameTextureCoordinateWidth <= 0, as in Gum).
//! * Text: one quad per visible glyph, positioned as `BitmapFont.DrawTextLines` does (SnapToPixel mode, which Gum
//!   uses unless the font scale is not 1).
//! * ClipsChildren: `scissor_push` / `scissor_pop` around the children.
//! * Tint is Red/Green/Blue/Alpha of the node; Gum does not inherit alpha, only Visible.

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

const Emitter = struct {
    t: *Tree,
    a: Allocator,
    cmds: std.ArrayList(draw.Command) = .empty,
    textures: std.ArrayList([]const u8) = .empty,
    /// data texture index -> command-list texture id
    remap: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    fn texId(e: *Emitter, di: u32) Allocator.Error!u32 {
        if (e.remap.get(di)) |id| return id;
        const id: u32 = @intCast(e.textures.items.len);
        try e.textures.append(e.a, e.t.data.textures[di].path);
        try e.remap.put(e.a, di, id);
        return id;
    }

    fn tint(n: *const Node) draw.Color {
        return .{ .r = n.p.r, .g = n.p.g, .b = n.p.b, .a = n.p.a };
    }

    fn walk(e: *Emitter, n: *const Node, ax: f32, ay: f32) Error!void {
        if (!n.p.visible) return;
        switch (n.kind) {
            .sprite => try e.sprite(n, ax, ay),
            .nine_slice => try e.nineSlice(n, ax, ay),
            .text => try e.text(n, ax, ay),
            else => {},
        }
        const clip = n.p.clips;
        if (clip) try e.cmds.append(e.a, .{ .scissor_push = .{ .x = ax, .y = ay, .w = n.w, .h = n.h } });
        for (n.children.items) |c| try e.walk(c, ax + c.x, ay + c.y);
        if (clip) try e.cmds.append(e.a, .scissor_pop);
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

    fn sprite(e: *Emitter, n: *const Node, ax: f32, ay: f32) Error!void {
        if (n.w <= 0 or n.h <= 0 or n.p.a == 0) return;
        const s = e.source(n) orelse return;
        try e.cmds.append(e.a, .{ .quad = .{
            .texture = try e.texId(s.di),
            .src = s.rect,
            .dst = .{ .x = ax, .y = ay, .w = n.w, .h = n.h },
            .tint = tint(n),
        } });
    }

    fn nineSlice(e: *Emitter, n: *const Node, ax: f32, ay: f32) Error!void {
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

    fn roundAway(v: f32) f32 {
        return @round(v);
    }

    fn text(e: *Emitter, n: *const Node, ax: f32, ay: f32) Error!void {
        const p = &n.p;
        if (p.text.len == 0 or p.a == 0) return;
        const tb = try layout.measureText(e.t, e.a, n, n.w);
        const f = tb.font;
        const fs = p.font_scale;
        const eff_w = n.w;
        const eff_h = if (n.h != 0) n.h else tb.h;
        var off_x: f32 = 0;
        var off_y: f32 = 0;
        if (p.halign == 1) off_x = (eff_w - tb.w) / 2 else if (p.halign == 2) off_x = eff_w - tb.w;
        if (p.valign == 1) off_y = (eff_h - tb.h) / 2 else if (p.valign == 2) off_y = eff_h - tb.h;
        const left = ax + off_x;
        const top = ay + off_y;
        const snap = fs == 1;
        const xi: f32 = if (snap) roundAway(left) else left;
        const yi: f32 = if (snap) roundAway(top) else top;
        const outline: f32 = @floatFromInt(f.outline);
        const req_w: f32 = @floatFromInt(tb.wrapped.required_width);
        const line_h: f32 = @floatFromInt(f.line_height);
        const color = tint(n);

        for (tb.wrapped.lines, 0..) |line, li| {
            const lw: f32 = @floatFromInt(tb.wrapped.widths[li]);
            var ox: f32 = outline * fs;
            if (p.halign == 2) ox += fs * (req_w - lw) else if (p.halign == 1) ox += fs * (req_w - lw) / 2;
            var line_offset: f32 = 0;
            for (line, 0..) |cp, ci| {
                const g = font.glyph(f, cp);
                const dx = ox + @as(f32, @floatFromInt(g.xoffset)) * fs;
                const dy = @as(f32, @floatFromInt(li)) * line_h * p.line_mult * fs + @as(f32, @floatFromInt(g.yoffset)) * fs;
                if (ci == 0 and snap) line_offset = dx - roundAway(dx);
                ox += @as(f32, @floatFromInt(g.xadvance)) * fs;
                if (cp == '\n' or cp == ' ' or cp == '\t' or g.w == 0 or g.h == 0) continue;
                const di = f.pages[g.page];
                try e.cmds.append(e.a, .{ .quad = .{
                    .texture = try e.texId(di),
                    .src = .{ .x = @floatFromInt(g.x), .y = @floatFromInt(g.y), .w = @floatFromInt(g.w), .h = @floatFromInt(g.h) },
                    .dst = .{
                        .x = dx + xi + (if (snap) line_offset else 0),
                        .y = dy + yi,
                        .w = @as(f32, @floatFromInt(g.w)) * fs,
                        .h = @as(f32, @floatFromInt(g.h)) * fs,
                    },
                    .tint = color,
                } });
            }
        }
    }
};

/// Emits the draw list of an already laid-out tree. Everything is allocated in `a` (use an arena).
pub fn emit(t: *Tree, a: Allocator) Error!draw.CommandList {
    var e: Emitter = .{ .t = t, .a = a };
    const abs = layout.absolutePos(t.root);
    try e.walk(t.root, abs.x, abs.y);
    return .{ .textures = e.textures.items, .commands = e.cmds.items };
}

/// The last emitted draw list, kept until the tree changes. Emission walks every node and re-measures and wraps
/// every text, so a host that draws each frame pays it only on frames after a change (a state, a variable, a
/// scroll, a canvas resize), like uGUI's cached canvas mesh. Keyed on `Tree.layout_key`: the revision and the
/// canvas size of the last layout, so one cache may follow a host that switches between trees.
pub const Cache = struct {
    arena: std.heap.ArenaAllocator,
    list: draw.CommandList = .{ .textures = &.{}, .commands = &.{} },
    key: ?tree.LayoutKey = null,
    /// Emissions so far; a cache hit leaves it unchanged.
    rebuilds: u64 = 0,

    pub const Frame = struct {
        list: draw.CommandList,
        /// False when `list` is the same as the previous call's: a host with nothing else moving may skip drawing.
        changed: bool,
    };

    pub fn init(gpa: Allocator) Cache {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(c: *Cache) void {
        c.arena.deinit();
    }

    /// Forgets the list; the next `get` emits.
    pub fn invalidate(c: *Cache) void {
        c.key = null;
    }

    /// The draw list of `t`, emitted again only when `t` was laid out from a different revision or canvas size
    /// than the cached list. The tree must be laid out after its last change (`controls.Ui` does it; otherwise
    /// `layout.ensure`). The list stays valid until the next `get` that returns `changed`, or `deinit`.
    pub fn get(c: *Cache, t: *Tree) Error!Frame {
        std.debug.assert(t.isLaidOut()); // lay out after every change, or the list would use stale geometry
        const key = t.layout_key;
        if (key) |k| if (c.key) |old| if (old.eql(k)) return .{ .list = c.list, .changed = false };
        c.key = null;
        _ = c.arena.reset(.retain_capacity);
        c.list = try emit(t, c.arena.allocator());
        c.rebuilds += 1;
        if (t.isLaidOut()) c.key = key;
        return .{ .list = c.list, .changed = true };
    }
};
