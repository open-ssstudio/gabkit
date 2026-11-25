//! U12 global tooltip glue: drives `gk_ui_policy.tooltip_session` from the `Controls` input and shows its cards as
//! hidden overlay nodes. The policy (triggers, locks, grace, placement math, relation resolver) is in the session;
//! this file maps the tree to it: which node is a source, where the cards and link rows are, hiding and placing nodes.
//!
//! The game owns the subjects (kind, id), the card components and what is written into them. It gives
//! `Controls.setTooltipCards` one hidden root child per depth (the card components, in paint order) and a `Hooks.fill`
//! callback that writes a subject into a card and names the node of each link row; `Hooks.links` lists the links of a
//! subject (any source: a table, `loc` link targets). Sources are nodes registered with `Controls.setTooltipSource`.
//!
//! Everything allocates in `setTooltipCards` (nothing) and `setTooltipSource` (a map entry); input, `step` and the
//! callbacks' bookkeeping allocate nothing.
const std = @import("std");
const ui = @import("gk_ui");
const policy = @import("gk_ui_policy");
const sess = policy.tooltip_session;
const controls = @import("controls.zig");
const widgets = @import("widgets.zig");
const btn = @import("button.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;

pub const Subject = sess.Subject;
pub const Strategy = sess.Strategy;
pub const CloseRule = sess.CloseRule;
pub const Config = sess.Config;
pub const KindLimit = sess.KindLimit;
pub const LinkList = sess.LinkList;
pub const Device = sess.Device;
pub const max_cards = sess.max_cards;
pub const max_links = sess.max_links;

/// What `Hooks.fill` gets: write `subject` into the node `card`, and name the node of each link row in `rows`.
pub const Fill = struct {
    subject: Subject,
    /// 0 for the first card, 1 for the card a link of it opened, and so on.
    depth: u8,
    card: Id,
    /// The links this subject may open, filtered by the resolver, in the game's order.
    links: []const Subject,
    /// Parallel to `links`: set `rows[i]` to a node inside the card that shows link `i` (a press or hover on it drills
    /// into that link). Left 0, the link is listed but has no row; a game can still open it with `tooltipDrill`.
    rows: []Id,
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// Writes a subject into a card. An error closes the chain and is returned from the input call.
    fill: *const fn (ctx: ?*anyopaque, c: *Controls, fill: *Fill) Error!void,
    /// Lists the links of a subject; null: no links.
    links: ?*const fn (ctx: ?*anyopaque, subject: Subject, out: *LinkList) void = null,
    /// Depth limits by kind (borrowed, must outlive the controls).
    limits: []const KindLimit = &.{},
};

pub const Options = struct {
    session: Config = .{},
    /// Canvas pixels between a source and its card, and from the pointer for `Strategy.pointer`.
    gap: f32 = 6,
    pointer_gap: f32 = 18,
    /// Canvas pixels kept free between a card and the edge of the visible canvas.
    margin: f32 = 4,
    /// How much room the preferred side needs before a flipped card goes back to it (canvas pixels).
    hysteresis: f32 = 12,
};

pub const SourceInfo = struct {
    subject: Subject,
    strategy: Strategy = .above,
    close: CloseRule = .timed,
    /// A tap on the source does something. Null derives it: a bound button, toggle, check box, radio button or dropdown
    /// has an action, anything else does not.
    action: ?bool = null,
};

pub const State = struct {
    s: sess.Session = .{},
    hooks: ?Hooks = null,
    opts: Options = .{},
    cards: [max_cards]Id = @splat(0),
    card_n: u8 = 0,
    sources: std.AutoHashMapUnmanaged(Id, SourceInfo) = .empty,
    /// The link row nodes the game named for each open card.
    rows: [max_cards][max_links]Id = @splat(@splat(0)),
    shown: [max_cards]bool = @splat(false),
    /// Where each card was put last, to write the tree only when it moves.
    placed: [max_cards][2]f32 = @splat(.{ std.math.nan(f32), 0 }),

    pub fn deinit(st: *State, gpa: std.mem.Allocator) void {
        st.sources.deinit(gpa);
    }

    pub fn isCard(st: *const State, id: Id) bool {
        for (st.cards[0..st.card_n]) |n| if (n == id) return true;
        return false;
    }

    fn active(st: *const State) bool {
        return st.hooks != null;
    }

    pub fn isOpen(st: *const State) bool {
        return st.s.isOpen();
    }

    // ── setup ────────────────────────────────────────────────────────────────────────────────

    pub fn setCards(st: *State, c: *Controls, nodes: []const Id, hooks: Hooks, o: Options) Error!void {
        if (nodes.len == 0 or nodes.len > max_cards) return error.InvalidValue;
        for (nodes, 0..) |n, i| {
            if (!(o.gap >= 0 and o.margin >= 0 and o.pointer_gap >= 0 and o.hysteresis >= 0)) return error.InvalidValue;
            for (nodes[0..i]) |m| if (m == n) return error.InvalidValue;
            try widgets.checkRootChild(c, n);
        }
        // The old cards go first, then the new ones are hidden and taken.
        try st.closeAll(c);
        st.hooks = null;
        for (nodes) |n| try c.screen.node(n).set(.visible, false);
        st.cards = @splat(0);
        @memcpy(st.cards[0..nodes.len], nodes);
        st.card_n = @intCast(nodes.len);
        st.opts = o;
        st.s.reset();
        st.s.cfg = o.session;
        st.s.cfg.slop = c.cfg.slop;
        st.s.cfg.max_depth = @min(o.session.max_depth, st.card_n);
        st.s.resolver = .{ .ctx = hooks.ctx, .links = hooks.links, .limits = hooks.limits };
        st.hooks = hooks;
        st.shown = @splat(false);
        st.placed = @splat(.{ std.math.nan(f32), 0 });
    }

    pub fn setSource(st: *State, c: *Controls, node: Id, info: SourceInfo) Error!void {
        if (c.screen.runtime.slot(node) == null) return error.UnknownNode;
        try st.sources.put(c.gpa, node, info);
    }

    pub fn clearSource(st: *State, c: *Controls, node: Id) Error!void {
        if (st.sources.remove(node) and st.s.len > 0 and st.s.cards[0].source.ref == node) try st.closeAll(c);
    }

    // ── looking up sources ───────────────────────────────────────────────────────────────────

    fn deriveAction(c: *const Controls, node: Id) struct { action: bool, long_press: bool } {
        const ci = c.controlOf(node) orelse return .{ .action = false, .long_press = true };
        const ctl = &c.list.items[ci];
        return switch (ctl.kind) {
            .button => .{ .action = true, .long_press = ctl.behavior == .tap },
            .toggle, .check_box, .radio_button, .dropdown => .{ .action = true, .long_press = true },
            else => .{ .action = false, .long_press = true },
        };
    }

    fn sourceOf(c: *Controls, node: Id, info: SourceInfo, px: f32, py: f32) Error!sess.Source {
        const derived = deriveAction(c, node);
        const r = (try c.screen.read(node)).rect;
        return .{
            .ref = node,
            .subject = info.subject,
            .rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h },
            .strategy = info.strategy,
            .close = info.close,
            .action = info.action orelse derived.action,
            .long_press = derived.long_press,
            .pointer = .{ .x = px, .y = py },
        };
    }

    /// The registered source that `node` is, or is inside.
    fn sourceAt(st: *State, c: *Controls, node: ?Id, px: f32, py: f32) Error!?sess.Source {
        if (st.sources.count() == 0) return null;
        const rt = &c.screen.runtime;
        var cur: ?ui.tree.Index = rt.slot(node orelse return null);
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const id = rt.publicId(index);
            if (st.isCard(id)) return null;
            if (st.sources.get(id)) |info| return try sourceOf(c, id, info, px, py);
        }
        return null;
    }

    fn canvas(c: *const Controls, x: f32, y: f32) [2]f32 {
        return ui.layout.deviceToCanvas(&c.screen.runtime, .{ x, y });
    }

    fn deviceOf(c: *const Controls) Device {
        return if (c.cfg.device == .mouse) .mouse else .touch;
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    pub fn hover(st: *State, c: *Controls, x: f32, y: f32, handler: ?Id) Error!void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        st.s.hover(p[0], p[1], try st.sourceAt(c, handler, p[0], p[1]));
        try st.pump(c);
    }

    pub fn leave(st: *State, c: *Controls) Error!void {
        if (!st.active()) return;
        st.s.leave();
        try st.pump(c);
    }

    pub fn press(st: *State, c: *Controls, pointer: u32, x: f32, y: f32, handler: ?Id) Error!void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        st.s.pressDown(deviceOf(c), pointer, p[0], p[1], try st.sourceAt(c, handler, p[0], p[1]));
        try st.pump(c);
    }

    pub fn move(st: *State, c: *Controls, pointer: u32, x: f32, y: f32) void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        st.s.pressMove(pointer, p[0], p[1]);
    }

    pub fn release(st: *State, c: *Controls, pointer: u32, x: f32, y: f32, canceled: bool) Error!void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        _ = st.s.pressUp(pointer, p[0], p[1], canceled);
        try st.pump(c);
    }

    pub fn deviceChanged(st: *State, c: *Controls) Error!void {
        if (!st.active()) return;
        st.s.setDevice(deviceOf(c));
        try st.pump(c);
    }

    /// The keyboard moved the focus: the focused control's source (or none) is the focus subject.
    pub fn focusChanged(st: *State, c: *Controls) Error!void {
        if (!st.active()) return;
        var src: ?sess.Source = null;
        if (c.focused()) |node| src = try st.sourceAt(c, node, 0, 0);
        st.s.focus(src);
        try st.pump(c);
    }

    /// Escape: closes the deepest card. Returns whether there was one.
    pub fn back(st: *State, c: *Controls) Error!bool {
        if (!st.active() or !st.s.isOpen()) return false;
        st.s.back();
        try st.pump(c);
        return true;
    }

    pub fn step(st: *State, c: *Controls, dt: f32) Error!void {
        if (!st.active()) return;
        st.s.step(dt);
        try st.pump(c);
        if (st.s.len == 0) return;
        if (!st.sourceAlive(c)) {
            try st.closeAll(c);
            return;
        }
        var k: u8 = 0;
        while (k < st.s.len) : (k += 1) try st.measure(c, k);
    }

    fn sourceAlive(st: *const State, c: *const Controls) bool {
        const ref = st.s.cards[0].source.ref;
        return c.screen.runtime.slot(ref) != null and c.visible(ref);
    }

    // ── programmatic ─────────────────────────────────────────────────────────────────────────

    pub fn closeAll(st: *State, c: *Controls) Error!void {
        st.s.closeAll();
        try st.pump(c);
    }

    /// Opens the card of the source registered at `node`, as an "inspect" button would. Returns false when `node` is no
    /// source or a pinned card is open.
    pub fn openAt(st: *State, c: *Controls, node: Id) Error!bool {
        if (!st.active()) return false;
        const info = st.sources.get(node) orelse return false;
        if (c.screen.runtime.slot(node) == null) return false;
        if (st.s.lockDepth() >= 0) return false;
        const r = (try c.screen.read(node)).rect;
        st.s.open(try sourceOf(c, node, info, r.x + r.w / 2, r.y + r.h), st.s.device);
        try st.pump(c);
        return st.s.isOpen();
    }

    pub fn pin(st: *State, c: *Controls, depth: u8, on: bool) Error!void {
        st.s.pin(depth, on);
        try st.pump(c);
    }

    pub fn drill(st: *State, c: *Controls, depth: u8, link: u8) Error!bool {
        const ok = st.s.drill(depth, link);
        try st.pump(c);
        return ok;
    }

    /// A hot reload swapped the tree: the cards, the sources and every open card are dropped without touching nodes (the
    /// new tree has its cards hidden). Call `setTooltipCards` and `setTooltipSource` again.
    pub fn rebind(st: *State) void {
        st.s.reset();
        st.hooks = null;
        st.cards = @splat(0);
        st.card_n = 0;
        st.shown = @splat(false);
        st.rows = @splat(@splat(0));
        st.sources.clearRetainingCapacity();
    }

    /// `Controls.forget`: sources inside the removed subtree (or already dead) go, and so does a card they opened.
    pub fn forget(st: *State, c: *Controls, root: Id) Error!void {
        if (!st.active() and st.sources.count() == 0) return;
        const rt = &c.screen.runtime;
        const live_root = rt.slot(root) != null;
        var again = true;
        while (again) {
            again = false;
            var it = st.sources.keyIterator();
            while (it.next()) |k| {
                if (rt.slot(k.*) != null and !(live_root and Controls.isWithin(rt, k.*, root))) continue;
                _ = st.sources.remove(k.*);
                again = true;
                break;
            }
        }
        if (st.active() and st.s.len > 0 and !st.sourceAlive(c)) try st.closeAll(c);
    }

    // ── events to the tree ───────────────────────────────────────────────────────────────────

    fn pump(st: *State, c: *Controls) Error!void {
        while (st.s.poll()) |e| switch (e) {
            .open => |o| try st.show(c, o.card),
            .close => |k| try st.hide(c, k),
            .long_press => |pointer| try cancelPress(c, pointer),
        };
    }

    fn hide(st: *State, c: *Controls, card: u8) Error!void {
        st.rows[card] = @splat(0);
        if (!st.shown[card]) return;
        st.shown[card] = false;
        const node = st.cards[card];
        if (c.screen.runtime.slot(node) != null) try c.screen.node(node).set(.visible, false);
    }

    fn show(st: *State, c: *Controls, card: u8) Error!void {
        const hooks = st.hooks orelse return;
        const cs = &st.s.cards[card];
        const node = st.cards[card];
        st.rows[card] = @splat(0);
        var fill: Fill = .{ .subject = cs.subject, .depth = card, .card = node, .links = cs.linkSlice(), .rows = st.rows[card][0..cs.link_len] };
        hooks.fill(hooks.ctx, c, &fill) catch |err| {
            st.failed(c);
            return err;
        };
        try c.screen.node(node).set(.visible, true);
        st.shown[card] = true;
        st.placed[card] = .{ std.math.nan(f32), 0 };
        try st.measure(c, card);
    }

    /// A fill failed: everything closes. The hide events are handled here (errors writing the tree are dropped; the
    /// caller already has one to report).
    fn failed(st: *State, c: *Controls) void {
        st.s.closeAll();
        while (st.s.poll()) |e| switch (e) {
            .close => |k| st.hide(c, k) catch {},
            else => {},
        };
    }

    /// Reads where the source, the card and its link rows are, tells the session, and puts the card where `place` says.
    fn measure(st: *State, c: *Controls, card: u8) Error!void {
        const rt = &c.screen.runtime;
        const cs = &st.s.cards[card];
        const node = st.cards[card];
        const size = (try c.screen.read(node)).rect;
        const area = widgets.visibleCanvas(c);
        const m = st.opts.margin;
        const bounds: sess.Rect = .{ .x = area[0] + m, .y = area[1] + m, .w = @max(0, area[2] - area[0] - 2 * m), .h = @max(0, area[3] - area[1] - 2 * m) };
        // The source rect follows its node (scrolling, a feel's layout change).
        var in: sess.PlaceIn = .{ .anchor = cs.source.rect, .w = size.w, .h = size.h, .bounds = bounds, .strategy = cs.source.strategy, .gap = st.opts.gap, .hysteresis = st.opts.hysteresis, .last = cs.side };
        if (card == 0) {
            const r = (try c.screen.read(cs.source.ref)).rect;
            const rect: sess.Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
            st.s.setSourceRect(0, rect);
            in.anchor = rect;
            if (in.strategy == .pointer) {
                in.anchor = .{ .x = cs.source.pointer.x, .y = cs.source.pointer.y };
                in.gap = st.opts.pointer_gap;
            }
        } else {
            const parent = &st.s.cards[card - 1];
            var row = cs.source.rect;
            for (parent.linkSlice(), 0..) |l, i| if (l.eql(cs.subject)) {
                const node_id = st.rows[card - 1][i];
                if (node_id != 0 and rt.slot(node_id) != null) {
                    const r = (try c.screen.read(node_id)).rect;
                    row = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
                }
                break;
            };
            st.s.setSourceRect(card, row);
            in.anchor = parent.rect;
            in.strategy = .right;
            in.@"align" = .start;
            in.align_to = row;
            in.keep_clear = row;
        }
        const placed = sess.place(in);
        st.s.setCardRect(card, placed.rect, placed.side);
        for (0..cs.link_len) |i| {
            const row = st.rows[card][i];
            if (row == 0 or rt.slot(row) == null) {
                st.s.setLinkRect(card, @intCast(i), null);
                continue;
            }
            const r = (try c.screen.read(row)).rect;
            st.s.setLinkRect(card, @intCast(i), .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
        }
        const prev = st.placed[card];
        if (prev[0] == placed.rect.x and prev[1] == placed.rect.y) return;
        st.placed[card] = .{ placed.rect.x, placed.rect.y };
        // The card is a root child: its position is an offset from the root.
        const parent_index = rt.nodes[rt.slot(node).?].parent orelse return;
        const origin = (try c.screen.read(rt.publicId(parent_index))).rect;
        const handle = c.screen.node(node);
        try handle.set(.x, placed.rect.x - origin.x);
        try handle.set(.y, placed.rect.y - origin.y);
    }

    /// A long-press fired under `pointer`: its press on a control ends here, without a click.
    fn cancelPress(c: *Controls, pointer: u32) Error!void {
        const s = c.slotFor(pointer) orelse return;
        if (s.press) |p| {
            if (!s.deferred) {
                if (c.list.items[p].kind == .button) {
                    btn.cancel(c, &s.live, p, pointer, s.last_x, s.last_y);
                } else c.emit(.{ .kind = .canceled, .node = c.list.items[p].id, .pointer = pointer, .x = s.last_x, .y = s.last_y });
            }
            s.press = null;
            s.over = false;
        }
        s.scroll = null;
        try c.refreshAll();
    }
};
