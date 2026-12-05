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
/// How many times one subject can be written in a card's body text and still answer to each (`sess.max_link_parts`).
const max_marks = sess.max_link_parts;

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
    /// A text node inside the card (its body) whose links drill like link rows do. Each `<link=...>` in it that
    /// `Hooks.link` maps to a subject is added to `links` (the resolver's rules apply: no duplicates, no card of the
    /// chain, the depth limits, at most `max_links`), and the hover, tap or press on it drills into that subject's card.
    /// A subject already in `links` keeps its `rows` entry. Left 0, the card has no text links.
    text: Id = 0,
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// Writes a subject into a card. An error closes the chain and is returned from the input call.
    fill: *const fn (ctx: ?*anyopaque, c: *Controls, fill: *Fill) Error!void,
    /// Lists the links of a subject; null: no links.
    links: ?*const fn (ctx: ?*anyopaque, subject: Subject, out: *LinkList) void = null,
    /// Maps the name of a `<link=name>` in a text to the subject its card shows; null: the link is no tooltip. It
    /// serves `SourceInfo.text_links` and `Fill.text`, runs when a pointer event lands on such text (never every
    /// frame), and `name` is only valid during the call.
    link: ?*const fn (ctx: ?*anyopaque, name: []const u8) ?Subject = null,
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

/// The `SourceInfo.subject` of a `text_links` source, which has none of its own.
pub const no_subject: Subject = .{ .kind = 0, .id = 0 };

pub const SourceInfo = struct {
    /// What the card shows. Ignored with `text_links` (pass `no_subject`): each link of the text names its own subject.
    subject: Subject,
    /// The node is a text node and each `<link=...>` in it is its own source, anchored on the link's own rect: `Hooks.link`
    /// maps the link name to a subject, and a link it maps to null opens nothing. Moving between two links swaps the card
    /// in place. The rest of the node is no source (a source further up the tree still is). `strategy`, `close`,
    /// `action` and `long_press` apply to every link; a text inside a button has an action, so a long-press opens the card.
    /// Links open from the pointer only: `openAt` and the focus trigger leave them alone.
    text_links: bool = false,
    strategy: Strategy = .above,
    close: CloseRule = .timed,
    /// A tap on the source does something. Null derives it from the control that takes the press: a bound button,
    /// toggle, check box, radio button or dropdown has an action (a container source with a button inside has one when
    /// the button is pressed), anything else does not.
    action: ?bool = null,
    /// A long-press opens the card (needs an action or `CloseRule.release`). Null derives it: off for a hold-to-confirm
    /// or repeat button, whose press already means holding.
    long_press: ?bool = null,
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
    /// Parallel to `rows`: when the row is a link written in the text node `rows` names, not a node, the numbers it has
    /// there (`text_mark_n` of them). A subject written twice has two.
    text_marks: [max_cards][max_links][max_marks]u16 = undefined,
    text_mark_n: [max_cards][max_links]u8 = @splat(@splat(0)),
    shown: [max_cards]bool = @splat(false),
    /// Where each card was put last, to write the tree only when it moves.
    placed: [max_cards][2]f32 = @splat(.{ std.math.nan(f32), 0 }),
    /// True while `Hooks.fill` runs: tooltip calls from inside it return `error.InvalidState`.
    busy: bool = false,
    /// The first error of an input, `step` or device call: it is returned from `Controls.finish`, after the call's
    /// own work is done, so a failing `fill` never leaves a press slot or a frame half handled.
    deferred: ?Error = null,
    /// Depth of the input entry points running (`begin` / `end`).
    entered: u8 = 0,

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

    /// Whether a tooltip callback (`fill`, `links`) is running; the programmatic calls refuse then.
    pub fn reentrant(st: *const State) bool {
        return st.busy or st.s.in_links;
    }

    /// Whether `id` is a shown card or inside one.
    pub fn inShownCard(st: *const State, c: *const Controls, id: Id) bool {
        if (st.card_n == 0) return false;
        const rt = &c.screen.runtime;
        var cur: ?ui.tree.Index = rt.slot(id);
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const pid = rt.publicId(index);
            for (st.cards[0..st.card_n], 0..) |n, i| if (n == pid) return st.shown[i];
        }
        return false;
    }

    /// An input entry point starts and ends here: a kept error comes out of that call's `finish` and never out of a later,
    /// unrelated call. Nested entry points (`pointerDown` from `pointerDownAs`) share the outermost one.
    pub fn begin(st: *State) void {
        if (st.entered == 0) st.deferred = null;
        st.entered += 1;
    }

    pub fn end(st: *State) void {
        st.entered -= 1;
        if (st.entered == 0) st.deferred = null;
    }

    /// Input-path errors are kept for `Controls.finish`; the first one wins.
    fn keep(st: *State, r: Error!void) void {
        r catch |err| {
            if (st.deferred == null) st.deferred = err;
        };
    }

    pub fn takeDeferred(st: *State) ?Error {
        const e = st.deferred;
        st.deferred = null;
        return e;
    }

    pub fn isOpen(st: *const State) bool {
        return st.s.isOpen();
    }

    // ── setup ────────────────────────────────────────────────────────────────────────────────

    pub fn setCards(st: *State, c: *Controls, nodes: []const Id, hooks: Hooks, o: Options) Error!void {
        if (st.reentrant()) return error.InvalidState;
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
        st.s.device = deviceOf(c);
        st.s.cfg = o.session;
        st.s.cfg.slop = c.cfg.slop;
        st.s.cfg.max_depth = @min(o.session.max_depth, st.card_n);
        st.s.resolver = .{ .ctx = hooks.ctx, .links = hooks.links, .limits = hooks.limits };
        st.hooks = hooks;
        st.shown = @splat(false);
        st.placed = @splat(.{ std.math.nan(f32), 0 });
    }

    /// Registers (or re-registers) a source. Setting an open card's source again with another subject (a recycled row)
    /// swaps the card to the new subject in place.
    pub fn setSource(st: *State, c: *Controls, node: Id, info: SourceInfo) Error!void {
        if (c.screen.runtime.slot(node) == null) return error.UnknownNode;
        const old = st.sources.get(node);
        const mode = old != null and old.?.text_links != info.text_links;
        const changed = old != null and !old.?.text_links and !info.text_links and !old.?.subject.eql(info.subject);
        if ((changed or mode) and st.reentrant()) return error.InvalidState;
        try st.sources.put(c.gpa, node, info);
        if (mode and st.active()) {
            // A node source turned into a text of links (or back): the card it opened is no longer what the node is.
            st.s.dropSource(node);
            if (st.s.len > 0 and st.s.cards[0].source.ref == node) try st.closeAll(c);
            return;
        }
        if (!changed or !st.active()) return;
        const r = (try c.screen.read(node)).rect;
        st.s.retarget(try sourceOf(c, node, info, c.controlOf(node), .{ .x = r.x + r.w / 2, .y = r.y + r.h }));
        try st.pump(c);
    }

    pub fn clearSource(st: *State, c: *Controls, node: Id) Error!void {
        if (!st.sources.remove(node)) return;
        st.s.dropSource(node);
        if (st.s.len > 0 and st.s.cards[0].source.ref == node) {
            if (st.reentrant()) return error.InvalidState;
            try st.closeAll(c);
        }
    }

    // ── looking up sources ───────────────────────────────────────────────────────────────────

    /// What a press on control `ci` (null: no control takes it) means for a source: a tap does something (an action), and
    /// whether a long-press may open the card.
    fn deriveAction(c: *const Controls, ci: ?u32) struct { action: bool, long_press: bool } {
        const ctl = &c.list.items[ci orelse return .{ .action = false, .long_press = true }];
        return switch (ctl.kind) {
            .button => .{ .action = true, .long_press = ctl.behavior == .tap },
            .toggle, .check_box, .radio_button, .dropdown => .{ .action = true, .long_press = true },
            else => .{ .action = false, .long_press = true },
        };
    }

    /// `ci`: the control the press (or, for hover, focus and `openAt`, the source node itself) goes to. `at` is the
    /// pointer, for `Strategy.pointer`.
    fn sourceOf(c: *Controls, node: Id, info: SourceInfo, ci: ?u32, at: sess.Vec2) Error!sess.Source {
        const derived = deriveAction(c, ci);
        const r = (try c.screen.read(node)).rect;
        return .{
            .ref = node,
            .subject = info.subject,
            .rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h },
            .strategy = info.strategy,
            .close = info.close,
            .action = info.action orelse derived.action,
            .long_press = info.long_press orelse derived.long_press,
            .pointer = at,
        };
    }

    /// The registered source that `node` is, or is inside. `at` is the pointer; null puts it at the source's bottom
    /// centre (focus, `openAt`). `ci` is the control a press goes to.
    fn sourceAt(st: *State, c: *Controls, node: ?Id, at: ?sess.Vec2, ci: ?u32, device: ?[2]f32) Error!?sess.Source {
        if (st.sources.count() == 0) return null;
        const rt = &c.screen.runtime;
        var cur: ?ui.tree.Index = rt.slot(node orelse return null);
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const id = rt.publicId(index);
            if (st.isCard(id)) return null;
            if (st.sources.get(id)) |info| {
                if (info.text_links) {
                    if (device) |d| if (try st.linkSourceAt(c, id, info, d, at.?, ci)) |src| return src;
                    continue;
                }
                var p: sess.Vec2 = undefined;
                if (at) |a| p = a else {
                    const r = (try c.screen.read(id)).rect;
                    p = .{ .x = r.x + r.w / 2, .y = r.y + r.h };
                }
                return try sourceOf(c, id, info, ci, p);
            }
        }
        return null;
    }

    /// The link of the text node `node` under the pointer (`d`, drawable pixels; `p`, canvas) as a source: its own subject and
    /// rect. Null when no link is there or `Hooks.link` maps it to nothing.
    fn linkSourceAt(st: *State, c: *Controls, node: Id, info: SourceInfo, d: [2]f32, p: sess.Vec2, ci: ?u32) Error!?sess.Source {
        const hooks = st.hooks orelse return null;
        const link_fn = hooks.link orelse return null;
        const hit = (try c.screen.linkAtWithPolicy(d[0], d[1], c.cfg.hit_policy)) orelse return null;
        if (hit.node != node) return null;
        const name = c.screen.linkName(hit) orelse return null;
        st.busy = true;
        defer st.busy = false;
        const subject = link_fn(hooks.ctx, name) orelse return null;
        const r = (try c.screen.linkRect(node, hit.link)) orelse return null;
        var src = try sourceOf(c, node, info, ci, p);
        src.link = hit.link;
        src.tag = nameTag(name);
        src.subject = subject;
        src.rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        return src;
    }

    /// What a link source remembers of its name, to notice that the text was rewritten under an open card.
    fn nameTag(name: []const u8) u64 {
        return std.hash.Wyhash.hash(0, name);
    }

    fn canvas(c: *const Controls, x: f32, y: f32) [2]f32 {
        return ui.layout.deviceToCanvas(&c.screen.runtime, .{ x, y });
    }

    fn deviceOf(c: *const Controls) Device {
        return if (c.cfg.device == .mouse) .mouse else .touch;
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

    // The input calls below never fail: an error (a failing `fill`, a node that cannot be read) is kept and comes out of
    // `Controls.finish`, after the input call has done the rest of its work.

    pub fn hover(st: *State, c: *Controls, x: f32, y: f32, handler: ?Id) void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        const src = st.sourceAt(c, handler, .{ .x = p[0], .y = p[1] }, if (handler) |h| c.controlOf(h) else null, .{ x, y }) catch |err| {
            st.keep(err);
            return;
        };
        st.s.hover(p[0], p[1], src);
        st.keep(st.pump(c));
    }

    pub fn leave(st: *State, c: *Controls) void {
        if (!st.active()) return;
        st.s.leave();
        st.keep(st.pump(c));
    }

    pub fn press(st: *State, c: *Controls, pointer: u32, x: f32, y: f32, handler: ?Id) void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        const ci = if (handler) |h| c.findPress(h) else null;
        const src = st.sourceAt(c, handler, .{ .x = p[0], .y = p[1] }, ci, .{ x, y }) catch |err| {
            st.keep(err);
            return;
        };
        st.s.pressDown(deviceOf(c), pointer, p[0], p[1], src);
        st.keep(st.pump(c));
    }

    pub fn move(st: *State, c: *Controls, pointer: u32, x: f32, y: f32) void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        st.s.pressMove(pointer, p[0], p[1]);
    }

    pub fn release(st: *State, c: *Controls, pointer: u32, x: f32, y: f32, canceled: bool) void {
        if (!st.active()) return;
        const p = canvas(c, x, y);
        _ = st.s.pressUp(pointer, p[0], p[1], canceled);
        st.keep(st.pump(c));
    }

    pub fn deviceChanged(st: *State, c: *Controls) void {
        if (!st.active()) return;
        st.s.setDevice(deviceOf(c));
        st.keep(st.pump(c));
    }

    /// The keyboard moved the focus: the focused control's source (or none) is the focus subject, and a `pointer` card
    /// hangs from the source's bottom centre.
    pub fn focusChanged(st: *State, c: *Controls) Error!void {
        if (!st.active()) return;
        var src: ?sess.Source = null;
        if (c.focused()) |node| src = try st.sourceAt(c, node, null, c.controlOf(node), null);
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

    pub fn step(st: *State, c: *Controls, dt: f32) void {
        if (!st.active()) return;
        // A zero or invalid dt moves no clock, but the cards still follow their source.
        if (dt > 0) st.s.step(dt);
        st.keep(st.pump(c));
        if (st.s.len == 0) return;
        const alive = st.sourceAlive(c) catch |err| blk: {
            st.keep(err);
            break :blk true;
        };
        if (!alive) {
            st.keep(st.closeAll(c));
            return;
        }
        var k: u8 = 0;
        while (k < st.s.len) : (k += 1) st.keep(st.measure(c, k));
    }

    /// The first card's source is in the tree, shown, and not scrolled out of every scroll view around it.
    fn sourceAlive(st: *State, c: *Controls) Error!bool {
        const ref = st.s.cards[0].source.ref;
        if (c.screen.runtime.slot(ref) == null or !c.visible(ref)) return false;
        const link = st.s.cards[0].source.link;
        if (link == 0) return !try clippedOut(c, ref, (try c.screen.read(ref)).rect);
        // A link source lives while its link is still there under the same name: a rewritten text closes the card. The link's
        // rect comes first because it lays the text out again, so the name read after it is the text as it is now.
        const r = (try c.screen.linkRect(ref, link)) orelse return false;
        const name = c.screen.runtime.linkName(ref, link) orelse return false;
        const card = &st.s.cards[0];
        if (nameTag(name) != card.source.tag) {
            // Another name for the same subject (an alias) keeps the card.
            const hooks = st.hooks orelse return false;
            const link_fn = hooks.link orelse return false;
            const was_busy = st.busy;
            st.busy = true;
            defer st.busy = was_busy;
            const subject = link_fn(hooks.ctx, name) orelse return false;
            if (!subject.eql(card.subject)) return false;
            card.source.tag = nameTag(name);
        }
        return !try clippedOut(c, ref, r);
    }

    /// Whether `r`, the rect of `node` or of something in it, lies fully outside the clip of a scroll view `node` is in.
    fn clippedOut(c: *Controls, node: Id, r: ui.draw.Rect) Error!bool {
        const rt = &c.screen.runtime;
        var cur: ?ui.tree.Index = rt.nodes[rt.slot(node).?].parent;
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            const view = &c.list.items[ci];
            if (!Controls.scrolls(view.kind) or rt.slot(view.clip) == null) continue;
            const v = (try c.screen.read(view.clip)).rect;
            const a: sess.Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
            const b: sess.Rect = .{ .x = v.x, .y = v.y, .w = v.w, .h = v.h };
            if (!a.intersects(b)) return true;
        }
        return false;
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
        if (st.reentrant()) return error.InvalidState;
        const info = st.sources.get(node) orelse return false;
        if (info.text_links or c.screen.runtime.slot(node) == null) return false;
        if (st.s.lockDepth() >= 0) return false;
        const r = (try c.screen.read(node)).rect;
        // The live device of the controls; a session in focus mode (the keyboard moved the focus) stays in it.
        const by: Device = if (st.s.device == .focus) .focus else deviceOf(c);
        st.s.open(try sourceOf(c, node, info, c.controlOf(node), .{ .x = r.x + r.w / 2, .y = r.y + r.h }), by);
        try st.pump(c);
        return st.s.isOpen();
    }

    pub fn pin(st: *State, c: *Controls, depth: u8, on: bool) Error!void {
        if (st.reentrant()) return error.InvalidState;
        st.s.pin(depth, on);
        try st.pump(c);
    }

    pub fn drill(st: *State, c: *Controls, depth: u8, link: u8) Error!bool {
        if (st.reentrant()) return error.InvalidState;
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
        st.text_mark_n = @splat(@splat(0));
        st.sources.clearRetainingCapacity();
    }

    /// `Controls.forget`: sources inside the removed subtree (or already dead) go, and so does a card they opened.
    pub fn forget(st: *State, c: *Controls, root: Id) Error!void {
        if (!st.active() and st.sources.count() == 0) return;
        const rt = &c.screen.runtime;
        const live_root = rt.slot(root) != null;
        // A card node in the removed subtree (or already gone): the cards are unusable, so the tooltips deactivate as on
        // a `rebind` (the game calls `setTooltipCards` and `setTooltipSource` again); `step` never trips on a dead card.
        for (st.cards[0..st.card_n]) |n| {
            if (rt.slot(n) != null and !(live_root and Controls.isWithin(rt, n, root))) continue;
            for (st.cards[0..st.card_n], 0..) |m, i| {
                if (st.shown[i] and rt.slot(m) != null and !(live_root and Controls.isWithin(rt, m, root))) {
                    c.screen.node(m).set(.visible, false) catch {};
                }
            }
            st.rebind();
            return;
        }
        var again = true;
        while (again) {
            again = false;
            var it = st.sources.keyIterator();
            while (it.next()) |k| {
                if (rt.slot(k.*) != null and !(live_root and Controls.isWithin(rt, k.*, root))) continue;
                const gone = k.*;
                _ = st.sources.remove(gone);
                st.s.dropSource(gone);
                again = true;
                break;
            }
        }
        if (st.active() and st.s.len > 0 and !try st.sourceAlive(c)) try st.closeAll(c);
    }

    // ── events to the tree ───────────────────────────────────────────────────────────────────

    fn pump(st: *State, c: *Controls) Error!void {
        while (st.s.poll()) |e| {
            const r = switch (e) {
                .open => |o| st.show(c, o.card),
                .close => |k| st.hide(c, k),
                .long_press => |pointer| cancelPress(c, pointer),
            };
            r catch |err| {
                // `show` closes the chain itself when `fill` fails; any other failure drains the queue the same way.
                st.failed(c);
                return err;
            };
        }
    }

    fn hide(st: *State, c: *Controls, card: u8) Error!void {
        st.rows[card] = @splat(0);
        st.text_mark_n[card] = @splat(0);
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
        st.text_mark_n[card] = @splat(0);
        // A source that went away (cleared, removed, scrolled out) while its open was queued: nothing to show.
        if (card == 0 and !try st.sourceAlive(c)) {
            st.s.closeAll();
            return;
        }
        // The open card suppresses the U4d text tip.
        try widgets.hideTip(c);
        var fill: Fill = .{ .subject = cs.subject, .depth = card, .card = node, .links = cs.linkSlice(), .rows = st.rows[card][0..cs.link_len] };
        st.busy = true;
        defer st.busy = false;
        hooks.fill(hooks.ctx, c, &fill) catch |err| {
            st.failed(c);
            return err;
        };
        try c.screen.node(node).set(.visible, true);
        st.shown[card] = true;
        if (fill.text != 0) st.addTextLinks(c, hooks, card, fill.text) catch |err| {
            st.failed(c);
            return err;
        };
        st.placed[card] = .{ std.math.nan(f32), 0 };
        try st.measure(c, card);
    }

    /// The links written in a card's body text join the card's links; the text names where each one is.
    fn addTextLinks(st: *State, c: *Controls, hooks: Hooks, card: u8, text: Id) Error!void {
        const link_fn = hooks.link orelse return;
        if (c.screen.runtime.slot(text) == null) return error.UnknownNode;
        _ = try c.screen.read(text);
        var k: u16 = 1;
        while (c.screen.runtime.linkName(text, k)) |name| : (k += 1) {
            const subject = link_fn(hooks.ctx, name) orelse continue;
            const i = st.s.addLink(card, subject) orelse continue;
            // A row node the game named for the link wins; a subject written twice answers at each place.
            const n = st.text_mark_n[card][i];
            if (st.rows[card][i] != 0 and n == 0) continue;
            if (n == max_marks) continue;
            st.rows[card][i] = text;
            st.text_marks[card][i][n] = k;
            st.text_mark_n[card][i] = n + 1;
        }
    }

    /// Tells the session where every link of card `card` is: its row node, or each place its body text has it (a line each).
    /// The body's links are all found in one pass over its link cells.
    fn setRowRects(st: *State, c: *Controls, card: u8) Error!void {
        const cs = &st.s.cards[card];
        var set: [max_links * max_marks]ui.Screen.LinkBoxes = undefined;
        var owner: [max_links * max_marks]u8 = undefined;
        var n: usize = 0;
        var text: Id = 0;
        for (0..cs.link_len) |i| {
            const node = st.rows[card][i];
            if (node == 0 or c.screen.runtime.slot(node) == null) {
                st.s.setLinkRect(card, @intCast(i), null);
                continue;
            }
            const marks = st.text_marks[card][i][0..st.text_mark_n[card][i]];
            if (marks.len == 0) {
                const r = (try c.screen.read(node)).rect;
                st.s.setLinkRect(card, @intCast(i), .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
                continue;
            }
            text = node;
            for (marks) |k| {
                set[n] = .{ .link = k };
                owner[n] = @intCast(i);
                n += 1;
            }
        }
        if (n == 0) return;
        try c.screen.linkBoxes(text, set[0..n]);
        for (0..cs.link_len) |i| {
            var rects: [sess.max_link_parts]sess.Rect = undefined;
            var count: usize = 0;
            for (set[0..n], owner[0..n]) |entry, who| {
                if (who != i) continue;
                for (entry.boxes[0..entry.n]) |b| {
                    if (count == rects.len) break;
                    rects[count] = .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h };
                    count += 1;
                }
            }
            if (st.text_mark_n[card][i] != 0 and st.rows[card][i] == text) st.s.setLinkRects(card, @intCast(i), rects[0..count]);
        }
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
        var avoid_buf: [max_cards]sess.Rect = undefined;
        var in: sess.PlaceIn = .{ .anchor = cs.source.rect, .w = size.w, .h = size.h, .bounds = bounds, .strategy = cs.source.strategy, .gap = st.opts.gap, .hysteresis = st.opts.hysteresis, .last = cs.side };
        if (card == 0) {
            // A link that left its text keeps the last rect; `sourceAlive` closes the card.
            var rect = cs.source.rect;
            const found = if (cs.source.link != 0)
                try c.screen.linkRect(cs.source.ref, cs.source.link)
            else
                (try c.screen.read(cs.source.ref)).rect;
            if (found) |r| rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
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
                // The box of the place the card was opened from.
                if (st.s.linkPart(card - 1, @intCast(i), cs.source.part)) |r| row = r;
                break;
            };
            st.s.setSourceRect(card, row);
            in.anchor = parent.rect;
            in.strategy = .right;
            in.@"align" = .start;
            in.align_to = row;
            in.keep_clear = row;
            // Clear of every card above it, not just the parent; the cascade goes on the way the parent went.
            in.avoid = st.s.ancestorRects(card, &avoid_buf);
            in.parent_side = parent.side;
            in.last_tier = if (cs.side != null) cs.tier else null;
        }
        const placed = sess.place(in);
        st.s.setCardPlacement(card, placed.rect, placed.side, placed.tier);
        const prev = st.placed[card];
        if (!(prev[0] == placed.rect.x and prev[1] == placed.rect.y)) {
            st.placed[card] = .{ placed.rect.x, placed.rect.y };
            // The card is a root child: its position is an offset from the root.
            if (rt.nodes[rt.slot(node).?].parent) |parent_index| {
                const origin = (try c.screen.read(rt.publicId(parent_index))).rect;
                const handle = c.screen.node(node);
                try handle.set(.x, placed.rect.x - origin.x);
                try handle.set(.y, placed.rect.y - origin.y);
            }
        }
        // The link rows are read after the card moved, so their rects are this frame's.
        try st.setRowRects(c, card);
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
