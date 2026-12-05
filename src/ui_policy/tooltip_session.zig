//! U12 global tooltip session (headless): at most one chain of cards per screen, a stack of up to `max_cards` where a
//! card can drill into a nested card for a linked subject. This file is the policy only: no tree, no host, no
//! allocation, no clock (time comes in as `dt`). `gk_ui_controls` drives it from the real input and draws the cards
//! (docs/ui-stack.md "Global tooltip").
//!
//! * `Subject` (kind u16, id u32) is the game's. The game owns kinds, card components and data; the session only
//!   compares subjects.
//! * `resolveLinks` is the relation resolver: it filters the links a game lists for a subject (dedup, no self-link,
//!   no ancestor already in the chain, depth limits by session and by kind).
//! * `place` is the placement math: above, below, left, right or at the pointer, with the containment invariant (a card
//!   that fits is fully inside the bounds; one that cannot is clamped, never put off-screen), mirror-once with hysteresis
//!   (no oscillation) and nested cards that leave their source row uncovered.
//! * `Session` is the state machine: triggers by the live input device (mouse hover dwell, focus dwell, touch taps,
//!   long-press), swapping, grace plus the travel-rect test, pin and hold locks, device switches. It raises `Event`s
//!   (`open`, `close`, `long_press`) that the host drains with `poll`.
//!
//! Units are the caller's, canvas pixels in `gk_ui_controls`.

const std = @import("std");

pub const max_cards = 4;
pub const max_links = 8;
/// How many boxes one link keeps for hit testing: one per line it covers, and one per time it is written in a text.
pub const max_link_parts = 8;
/// Links a game callback can list before the resolver filters them.
pub const max_candidates = 32;

pub const Subject = struct {
    kind: u16,
    id: u32,

    pub fn eql(a: Subject, b: Subject) bool {
        return a.kind == b.kind and a.id == b.id;
    }
};

pub const Vec2 = struct { x: f32 = 0, y: f32 = 0 };

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(r: Rect) f32 {
        return r.x + r.w;
    }
    pub fn bottom(r: Rect) f32 {
        return r.y + r.h;
    }
    pub fn contains(r: Rect, px: f32, py: f32) bool {
        return px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h;
    }
    pub fn intersects(a: Rect, b: Rect) bool {
        return a.x < b.right() and b.x < a.right() and a.y < b.bottom() and b.y < a.bottom();
    }
    pub fn inflate(r: Rect, d: f32) Rect {
        return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
    }
    pub fn inside(r: Rect, outer: Rect) bool {
        const e = 0.001;
        return r.x >= outer.x - e and r.y >= outer.y - e and r.right() <= outer.right() + e and r.bottom() <= outer.bottom() + e;
    }
    /// The area `a` and `b` share.
    pub fn overlap(a: Rect, b: Rect) f32 {
        const w = @min(a.right(), b.right()) - @max(a.x, b.x);
        const h = @min(a.bottom(), b.bottom()) - @max(a.y, b.y);
        return if (w > 0 and h > 0) w * h else 0;
    }
    /// The smallest rect holding both.
    pub fn unite(a: Rect, b: Rect) Rect {
        const x = @min(a.x, b.x);
        const y = @min(a.y, b.y);
        return .{ .x = x, .y = y, .w = @max(a.right(), b.right()) - x, .h = @max(a.bottom(), b.bottom()) - y };
    }
    fn finite(r: Rect) bool {
        return std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.w) and std.math.isFinite(r.h);
    }
};

// ── relation resolver ────────────────────────────────────────────────────────────────────────

/// What a game's `links` callback fills: the subjects a subject links to, in the order they should be offered. More
/// than `max_candidates` are dropped (counted in `dropped`).
pub const LinkList = struct {
    items: [max_candidates]Subject = undefined,
    len: usize = 0,
    dropped: usize = 0,

    pub fn add(l: *LinkList, s: Subject) void {
        if (l.len == max_candidates) {
            l.dropped += 1;
            return;
        }
        l.items[l.len] = s;
        l.len += 1;
    }

    pub fn slice(l: *const LinkList) []const Subject {
        return l.items[0..l.len];
    }
};

/// A card of `kind` may be at most `max_depth` cards deep (1 = only as the first card).
pub const KindLimit = struct { kind: u16, max_depth: u8 };

pub const Resolver = struct {
    ctx: ?*anyopaque = null,
    /// Lists the links of `subject` into `out`. Null: no card has links.
    links: ?*const fn (ctx: ?*anyopaque, subject: Subject, out: *LinkList) void = null,
    /// Depth limits by kind; a kind that is not listed only has the session's `Config.max_depth`.
    limits: []const KindLimit = &.{},

    pub fn limitOf(r: Resolver, kind: u16, session_max: u8) u8 {
        var m = session_max;
        for (r.limits) |l| if (l.kind == kind) {
            m = @min(m, l.max_depth);
        };
        return m;
    }
};

/// The links `subject` may open when it is the last card of `chain` (the subjects of the open cards, root first, ending
/// with `subject`). The result keeps the game's order and leaves out: the subject itself, any subject already in the
/// chain, a subject listed twice, and a subject whose kind (or the session) allows no card at depth `chain.len + 1`.
/// At most `out.len` come back.
pub fn resolveLinks(r: Resolver, chain: []const Subject, session_max: u8, out: []Subject) []Subject {
    std.debug.assert(chain.len >= 1);
    const f = r.links orelse return out[0..0];
    if (chain.len >= @min(session_max, max_cards)) return out[0..0];
    var raw: LinkList = .{};
    f(r.ctx, chain[chain.len - 1], &raw);
    var n: usize = 0;
    next: for (raw.slice()) |s| {
        if (n == out.len) break;
        for (chain) |a| if (a.eql(s)) continue :next;
        for (out[0..n]) |a| if (a.eql(s)) continue :next;
        if (chain.len + 1 > r.limitOf(s.kind, session_max)) continue;
        out[n] = s;
        n += 1;
    }
    return out[0..n];
}

// ── placement ────────────────────────────────────────────────────────────────────────────────

pub const Side = enum(u8) {
    above,
    below,
    left,
    right,

    pub fn opposite(s: Side) Side {
        return switch (s) {
            .above => .below,
            .below => .above,
            .left => .right,
            .right => .left,
        };
    }

    fn vertical(s: Side) bool {
        return s == .above or s == .below;
    }
};

/// Where a card goes relative to what it hangs from. `pointer` hangs it below the pointer point, starting at the pointer
/// and flipping above at the bottom edge; the others put it on that side of the anchor, centred, flipping once to the
/// opposite side when it does not fit.
pub const Strategy = enum(u8) { above, below, left, right, pointer };

pub const Align = enum(u8) {
    /// Centred on `align_to` along the cross axis.
    center,
    /// Starting at `align_to`'s top (side placement) or left (above and below).
    start,
};

pub const PlaceIn = struct {
    /// The rect the card hangs from: the source, the pointer point, or for a nested card its parent card.
    anchor: Rect,
    /// Card size.
    w: f32,
    h: f32,
    /// The area a card must lie in (the safe area, less any margin the caller wants).
    bounds: Rect,
    strategy: Strategy = .above,
    @"align": Align = .center,
    /// What the cross axis aligns to; the anchor when null.
    align_to: ?Rect = null,
    /// Distance between anchor and card.
    gap: f32 = 6,
    /// Extra room the preferred side needs before a card that flipped goes back to it.
    hysteresis: f32 = 12,
    /// The side this card had last frame, from the previous `Placed`.
    last: ?Side = null,
    /// A rect the card must not cover (a nested card's source row). Setting it makes this a nested card: `anchor` is
    /// its parent card, and the candidates are the ones listed at `placeNested` (not the strategy's sides).
    keep_clear: ?Rect = null,
    /// Nested cards: the rects of the ancestor cards (the parent too), root first. A candidate over one is skipped; with
    /// none clear, the one covering the least of the non-parent ancestors wins.
    avoid: []const Rect = &.{},
    /// Nested cards: the side the parent card took of its own parent (`left` or `right` continues the cascade the same
    /// way; anything else, or null, cascades to the right).
    parent_side: ?Side = null,
    /// The tier (`Placed.tier`) this card had last frame, for hysteresis among a nested card's candidates.
    last_tier: ?u8 = null,
};

pub const Placed = struct {
    rect: Rect,
    side: Side,
    /// False when no side had room: the card is clamped into the bounds and may overlap its anchor.
    fits: bool,
    /// Which candidate won (a nested card: its index in the order of `placeNested`; otherwise the side's index).
    tier: u8 = 0,
};

fn preferred(s: Strategy) Side {
    return switch (s) {
        .above => .above,
        .below, .pointer => .below,
        .left => .left,
        .right => .right,
    };
}

fn clampAxis(v: f32, size: f32, lo: f32, hi: f32) f32 {
    if (size >= hi - lo) return lo;
    return std.math.clamp(v, lo, hi - size);
}

/// The card's rect on `side`, the cross axis clamped into the bounds. The main axis is not clamped.
fn on(in: PlaceIn, side: Side) Rect {
    const at = in.align_to orelse in.anchor;
    const start = in.@"align" == .start or in.strategy == .pointer;
    var r: Rect = .{ .w = in.w, .h = in.h };
    if (side.vertical()) {
        r.y = if (side == .above) in.anchor.y - in.gap - in.h else in.anchor.bottom() + in.gap;
        const x = if (start) at.x else at.x + at.w / 2 - in.w / 2;
        r.x = clampAxis(x, in.w, in.bounds.x, in.bounds.right());
    } else {
        r.x = if (side == .left) in.anchor.x - in.gap - in.w else in.anchor.right() + in.gap;
        const y = if (start) at.y else at.y + at.h / 2 - in.h / 2;
        r.y = clampAxis(y, in.h, in.bounds.y, in.bounds.bottom());
    }
    return r;
}

/// Whether a card on `side` is inside the bounds on the main axis with `slack` to spare, and clear of `keep_clear`.
fn valid(in: PlaceIn, side: Side, slack: f32) bool {
    const r = on(in, side);
    const b = in.bounds;
    const fits = switch (side) {
        .above => r.y >= b.y + slack,
        .below => r.bottom() <= b.bottom() - slack,
        .left => r.x >= b.x + slack,
        .right => r.right() <= b.right() - slack,
    };
    if (!fits) return false;
    if (!r.inside(b)) return false;
    if (in.keep_clear) |k| if (r.intersects(k)) return false;
    return true;
}

fn room(in: PlaceIn, side: Side) f32 {
    const b = in.bounds;
    return switch (side) {
        .above => in.anchor.y - in.gap - b.y,
        .below => b.bottom() - in.anchor.bottom() - in.gap,
        .left => in.anchor.x - in.gap - b.x,
        .right => b.right() - in.anchor.right() - in.gap,
    };
}

/// Places a card. Deterministic and stateless except for `last` (the side of the previous call), which gives it
/// hysteresis: a card keeps its side while it still fits, and one that flipped goes back to the preferred side only when
/// that side fits with `hysteresis` to spare, so a source that stays put never makes it flip between frames. A card
/// that fits on no side takes the one with more room and is clamped into the bounds (`fits` false).
pub fn place(raw: PlaceIn) Placed {
    const in = sanitize(raw);
    if (in.keep_clear != null) return placeNested(in);
    const p = preferred(in.strategy);
    var cands: [4]Side = undefined;
    var n: usize = 0;
    cands[n] = p;
    n += 1;
    cands[n] = p.opposite();
    n += 1;
    if (in.keep_clear != null) {
        const perp: [2]Side = if (p.vertical()) .{ .left, .right } else .{ .above, .below };
        cands[n] = perp[0];
        cands[n + 1] = perp[1];
        n += 2;
    }
    var chosen: ?usize = null;
    var last_i: ?usize = null;
    if (in.last) |l| for (cands[0..n], 0..) |s, i| if (s == l) {
        last_i = i;
    };
    if (last_i) |li| if (valid(in, cands[li], 0)) {
        chosen = li;
        // Only a higher-priority side with room to spare takes it back.
        for (cands[0..li], 0..) |s, i| if (valid(in, s, in.hysteresis)) {
            chosen = i;
            break;
        };
    };
    if (chosen == null) for (cands[0..n], 0..) |s, i| if (valid(in, s, 0)) {
        chosen = i;
        break;
    };
    if (chosen) |i| return .{ .rect = on(in, cands[i]), .side = cands[i], .fits = true, .tier = @intCast(i) };
    // No side has room: the one of the two with more room, the last one winning a near tie.
    var side = p;
    const room_p = room(in, p);
    const room_o = room(in, p.opposite());
    if (room_o > room_p) side = p.opposite();
    if (in.last) |l| if ((l == p or l == p.opposite()) and @abs(room_p - room_o) < in.hysteresis) {
        side = l;
    };
    var r = on(in, side);
    const b = in.bounds;
    if (side.vertical()) r.y = clampAxis(r.y, r.h, b.y, b.bottom()) else r.x = clampAxis(r.x, r.w, b.x, b.right());
    return .{ .rect = r, .side = side, .fits = false };
}

/// Non-finite sizes, anchors and bounds count as 0 (they would trip the clamps), and a negative size as an empty one.
fn sanitize(in: PlaceIn) PlaceIn {
    var o = in;
    o.w = cleanSize(in.w);
    o.h = cleanSize(in.h);
    o.gap = cleanSize(in.gap);
    o.hysteresis = cleanSize(in.hysteresis);
    o.anchor = cleanRect(in.anchor);
    o.bounds = cleanRect(in.bounds);
    o.bounds.w = @max(0, o.bounds.w);
    o.bounds.h = @max(0, o.bounds.h);
    if (in.align_to) |a| o.align_to = cleanRect(a);
    if (in.keep_clear) |k| o.keep_clear = cleanRect(k);
    return o;
}

fn cleanSize(v: f32) f32 {
    return if (std.math.isFinite(v) and v > 0) v else 0;
}

fn cleanCoord(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0;
}

fn cleanRect(r: Rect) Rect {
    return .{ .x = cleanCoord(r.x), .y = cleanCoord(r.y), .w = if (std.math.isFinite(r.w)) r.w else 0, .h = if (std.math.isFinite(r.h)) r.h else 0 };
}

/// A nested card (`keep_clear` is its source row, `anchor` its parent card). Candidates, in order:
///  0. the cascade: beside the parent on the side the parent itself took (right unless it went left), level with the row;
///  1. beside the parent on the other horizontal side;
///  2. right of the union of the ancestor cards, level with the row;
///  3. left of that union;
///  4. below the parent, starting at the row's left;
///  5. above the parent.
/// A candidate passes when it is inside the bounds, clear of the row (a hard rule) and clear of every `avoid` rect; the
/// first that passes wins, with hysteresis (the candidate of last frame stays while it passes, and an earlier one takes
/// it back only with `hysteresis` to spare). With none passing, the in-bounds candidate clear of the row that covers
/// the least of the non-parent ancestors wins (`fits` stays true); with no such candidate the card is clamped into the
/// bounds (`fits` false).
fn placeNested(in: PlaceIn) Placed {
    const row = in.keep_clear.?;
    const at = in.align_to orelse row;
    const b = in.bounds;
    const first: Side = if (in.parent_side == .left) .left else .right;
    var rects: [6]Rect = undefined;
    var sides: [6]Side = undefined;
    sides[0] = first;
    sides[1] = first.opposite();
    var u = in.anchor;
    for (in.avoid) |a| u = u.unite(a);
    const y = clampAxis(at.y, in.h, b.y, b.bottom());
    const x = clampAxis(at.x, in.w, b.x, b.right());
    var side_in = in;
    side_in.strategy = .right;
    side_in.@"align" = .start;
    side_in.align_to = at;
    rects[0] = on(side_in, sides[0]);
    rects[1] = on(side_in, sides[1]);
    sides[2] = .right;
    rects[2] = .{ .x = u.right() + in.gap, .y = y, .w = in.w, .h = in.h };
    sides[3] = .left;
    rects[3] = .{ .x = u.x - in.gap - in.w, .y = y, .w = in.w, .h = in.h };
    sides[4] = .below;
    rects[4] = .{ .x = x, .y = in.anchor.bottom() + in.gap, .w = in.w, .h = in.h };
    sides[5] = .above;
    rects[5] = .{ .x = x, .y = in.anchor.y - in.gap - in.h, .w = in.w, .h = in.h };
    var chosen: ?usize = null;
    if (in.last_tier) |lt| if (lt < rects.len and nestedPasses(in, rects[lt], 0, lt)) {
        chosen = lt;
        for (rects[0..lt], 0..) |r, i| if (nestedPasses(in, r, in.hysteresis, i)) {
            chosen = i;
            break;
        };
    };
    if (chosen == null) for (rects, 0..) |r, i| if (nestedPasses(in, r, 0, i)) {
        chosen = i;
        break;
    };
    if (chosen) |i| return .{ .rect = rects[i], .side = sides[i], .fits = true, .tier = @intCast(i) };
    // None is clear: the least cover of the ancestors above the parent, the row still free.
    var best: ?usize = null;
    var best_cover: f32 = 0;
    for (rects, 0..) |r, i| {
        if (!r.inside(b) or r.intersects(row)) continue;
        var cover: f32 = 0;
        for (in.avoid) |a| {
            if (a.x == in.anchor.x and a.y == in.anchor.y and a.w == in.anchor.w and a.h == in.anchor.h) continue;
            cover += r.overlap(a);
        }
        if (best == null or cover < best_cover) {
            best = i;
            best_cover = cover;
        }
    }
    if (best) |i| return .{ .rect = rects[i], .side = sides[i], .fits = true, .tier = @intCast(i) };
    // No candidate fits at all: beside the parent, clamped into the bounds.
    var r = rects[0];
    r.x = clampAxis(r.x, r.w, b.x, b.right());
    r.y = clampAxis(r.y, r.h, b.y, b.bottom());
    return .{ .rect = r, .side = sides[0], .fits = false, .tier = 0 };
}

/// `tier` is the candidate: 0 to 3 sit beside the parent (main axis x), 4 and 5 above or below (main axis y); the
/// hysteresis slack applies on that axis only.
fn nestedPasses(in: PlaceIn, r: Rect, slack: f32, tier: usize) bool {
    const b = in.bounds;
    const sx: f32 = if (tier < 4) slack else 0;
    const sy: f32 = if (tier < 4) 0 else slack;
    const inner: Rect = .{ .x = b.x + sx, .y = b.y + sy, .w = @max(0, b.w - 2 * sx), .h = @max(0, b.h - 2 * sy) };
    if (!r.inside(inner)) return false;
    if (in.keep_clear) |k| if (r.intersects(k)) return false;
    for (in.avoid) |a| if (r.intersects(a)) return false;
    return true;
}

/// The rect between two rects that the pointer crosses on its way from one to the other: along each axis their overlap,
/// or the gap between them when they do not overlap. Inflate it by a few pixels to forgive a sloppy path.
pub fn corridor(a: Rect, b: Rect) Rect {
    const x = interval(a.x, a.right(), b.x, b.right());
    const y = interval(a.y, a.bottom(), b.y, b.bottom());
    return .{ .x = x[0], .y = y[0], .w = x[1] - x[0], .h = y[1] - y[0] };
}

fn interval(a0: f32, a1: f32, b0: f32, b1: f32) [2]f32 {
    const lo = @max(a0, b0);
    const hi = @min(a1, b1);
    if (lo <= hi) return .{ lo, hi };
    return .{ hi, lo };
}

// ── the session ──────────────────────────────────────────────────────────────────────────────

/// The input that drives the session now. A change of device closes what is not locked.
pub const Device = enum(u8) { mouse, touch, focus };

/// When a card ends on its own (touch): `timed` closes `Config.touch_close_after` after it opened unless it is pinned,
/// `tap_away` stays until a tap elsewhere, `release` closes when the long-press that opened it lets go.
pub const CloseRule = enum(u8) { timed, tap_away, release };

pub const Source = struct {
    /// The caller's identity of the source (a node id); two sources with the same `ref` and `link` are the same source.
    ref: u64,
    /// Which link of the text in `ref` this source is (one-based, as the text engine numbers them); 0 for the node
    /// itself. Two links of one text are two sources that swap the card in place.
    link: u16 = 0,
    /// The caller's check that the source is still what it was when it was made (a hash of the link's name): the session
    /// keeps it with the card, and the caller compares it again each frame. Not part of `same`.
    tag: u64 = 0,
    subject: Subject,
    rect: Rect,
    strategy: Strategy = .above,
    close: CloseRule = .timed,
    /// A tap on it does something (a button): a touch tap does not open the tooltip, a long-press does.
    action: bool = false,
    /// With `action`: a long-press opens the card. Off for controls whose press already means holding (hold to confirm,
    /// repeat).
    long_press: bool = true,
    /// The pointer, for `Strategy.pointer`.
    pointer: Vec2 = .{},

    pub fn same(a: Source, b: Source) bool {
        return a.ref == b.ref and a.link == b.link;
    }
};

pub const Config = struct {
    /// Mouse rests on a source this long (seconds) before the card opens.
    dwell: f32 = 0.5,
    /// Opening in place of an open card (another source) waits this long.
    swap_dwell: f32 = 0.12,
    /// Controller or keyboard focus rests on a source this long before the card opens.
    focus_dwell: f32 = 0.6,
    /// The pointer rests on a link row this long before its nested card opens.
    drill_dwell: f32 = 0.2,
    /// A card that nothing touches closes after this long. Longer than the swap and drill dwells, so a swap wins.
    grace: f32 = 0.25,
    /// A press on a source with an action opens its card after this long (touch).
    long_press_time: f32 = 0.5,
    /// Long-press also works for a mouse button.
    long_press_mouse: bool = false,
    /// Pointer travel after which a press is no tap and no long-press.
    slop: f32 = 10,
    /// `CloseRule.timed`: seconds a touch card stays when it is not pinned; 0 never times out.
    touch_close_after: f32 = 4,
    /// How much the travel rect is inflated.
    travel_pad: f32 = 4,
    /// The deepest chain (at most `max_cards`).
    max_depth: u8 = 3,
};

pub const Event = union(enum) {
    /// Card `card` shows `Session.cards[card]`: fill and place it. `swap` is set when it replaces what it showed.
    open: struct { card: u8, swap: bool },
    /// Card `card` is gone: hide it. Deeper cards close first.
    close: u8,
    /// A long-press fired: the control press under pointer `pointer` is cancelled (no click).
    long_press: u32,
};

pub const Card = struct {
    subject: Subject,
    source: Source,
    /// Where the card is, set by the host after placing it (`setCardRect`); the side it got, for hysteresis.
    rect: Rect = .{},
    side: ?Side = null,
    /// The candidate a nested card won (`Placed.tier`), for hysteresis.
    tier: u8 = 0,
    pinned: bool = false,
    held: bool = false,
    opened_by: Device = .mouse,
    age: f32 = 0,
    links: [max_links]Subject = undefined,
    link_len: u8 = 0,
    /// The link rows' rects (`setLinkRect`): the first box of each link, which anchors a nested card opened by `drill`.
    /// A link without one is not interactive.
    link_rects: [max_links]Rect = @splat(.{}),
    link_has_rect: [max_links]bool = @splat(false),
    /// Every box a link answers to (`setLinkRects`): a link written in a wrapped text has one per line, one written twice
    /// has boxes for each. `link_rects` is the first.
    link_parts: [max_links][max_link_parts]Rect = undefined,
    link_part_n: [max_links]u8 = @splat(0),

    pub fn linkSlice(c: *const Card) []const Subject {
        return c.links[0..c.link_len];
    }
};

const Pending = struct {
    src: Source,
    /// The card index the opened card will have: 0 for a root, k + 1 for a drill from card k.
    depth: u8,
    t: f32 = 0,
    need: f32,
};

const Press = struct {
    pointer: u32,
    device: Device,
    start: Vec2,
    t: f32 = 0,
    src: ?Source,
    on_card: ?u8,
    link: ?u8,
    moved: bool = false,
    armed: bool = false,
    fired: bool = false,
};

const event_capacity = 32;

pub const Session = struct {
    cfg: Config = .{},
    resolver: Resolver = .{},
    cards: [max_cards]Card = undefined,
    len: u8 = 0,
    device: Device = .mouse,
    /// The deepest card the pointer (or focus) is on, -1 for none.
    touch: i8 = -1,
    pending: ?Pending = null,
    grace_t: ?f32 = null,
    press: ?Press = null,
    /// The source a mouse press closed the card of: it does not reopen until the mouse leaves it.
    blocked: ?Source = null,
    events: [event_capacity]Event = undefined,
    head: u8 = 0,
    count: u8 = 0,
    dropped: usize = 0,
    /// True while the resolver's `links` callback runs: the caller refuses re-entrant calls then.
    in_links: bool = false,

    // ── events ───────────────────────────────────────────────────────────────────────────────

    pub fn poll(s: *Session) ?Event {
        if (s.count == 0) return null;
        const e = s.events[s.head];
        s.head = (s.head + 1) % event_capacity;
        s.count -= 1;
        return e;
    }

    fn emit(s: *Session, e: Event) void {
        if (s.count == event_capacity) {
            s.dropped += 1;
            return;
        }
        s.events[(s.head + s.count) % event_capacity] = e;
        s.count += 1;
    }

    // ── queries ──────────────────────────────────────────────────────────────────────────────

    pub fn isOpen(s: *const Session) bool {
        return s.len > 0;
    }

    /// The deepest card that is pinned or held, so every card up to it stays; -1 when nothing is locked.
    pub fn lockDepth(s: *const Session) i8 {
        var k: i8 = -1;
        for (s.cards[0..s.len], 0..) |c, i| if (c.pinned or c.held) {
            k = @intCast(i);
        };
        return k;
    }

    /// The subjects of the open cards, root first.
    pub fn chain(s: *const Session, buf: *[max_cards]Subject) []const Subject {
        for (s.cards[0..s.len], 0..) |c, i| buf[i] = c.subject;
        return buf[0..s.len];
    }

    // ── placement feedback ───────────────────────────────────────────────────────────────────

    /// The host placed card `card`: its rect and side (the side is kept for hysteresis).
    pub fn setCardRect(s: *Session, card: u8, rect: Rect, side: ?Side) void {
        s.setCardPlacement(card, rect, side, 0);
    }

    /// `setCardRect` for a `Placed`: the winning candidate is kept too (`PlaceIn.last_tier`).
    pub fn setCardPlacement(s: *Session, card: u8, rect: Rect, side: ?Side, tier: u8) void {
        if (card >= s.len) return;
        s.cards[card].rect = rect;
        s.cards[card].side = side;
        s.cards[card].tier = tier;
    }

    /// The rects of the cards above `card` (root first, the parent last), for `PlaceIn.avoid`.
    pub fn ancestorRects(s: *const Session, card: u8, buf: *[max_cards]Rect) []const Rect {
        const n = @min(card, s.len);
        for (s.cards[0..n], 0..) |c, i| buf[i] = c.rect;
        return buf[0..n];
    }

    /// The source's rect moved (a scroll); the travel rect follows.
    pub fn setSourceRect(s: *Session, card: u8, rect: Rect) void {
        if (card >= s.len) return;
        s.cards[card].source.rect = rect;
    }

    /// Link row `link` of card `card` is at `rect` (null: the link has no row).
    pub fn setLinkRect(s: *Session, card: u8, link: u8, rect: ?Rect) void {
        if (rect) |r| s.setLinkRects(card, link, &.{r}) else s.setLinkRects(card, link, &.{});
    }

    /// Link `link` of card `card` answers to every box in `rects` (more than `max_link_parts` are ignored); none: the link
    /// has no row.
    pub fn setLinkRects(s: *Session, card: u8, link: u8, rects: []const Rect) void {
        if (card >= s.len or link >= max_links) return;
        const c = &s.cards[card];
        const n = @min(rects.len, max_link_parts);
        @memcpy(c.link_parts[link][0..n], rects[0..n]);
        c.link_part_n[link] = @intCast(n);
        c.link_has_rect[link] = n > 0;
        c.link_rects[link] = if (n > 0) rects[0] else .{};
    }

    /// The box of link `link` of card `card` that overlaps `near` the most (the first when none does), so a nested card
    /// keeps hanging from the occurrence it was opened from. Null when the link has no box.
    pub fn linkPart(s: *const Session, card: u8, link: u8, near: Rect) ?Rect {
        if (card >= s.len or link >= max_links) return null;
        const c = &s.cards[card];
        const parts = c.link_parts[link][0..c.link_part_n[link]];
        if (parts.len == 0) return null;
        var best = parts[0];
        var best_area: f32 = 0;
        for (parts) |r| {
            const w = @min(r.x + r.w, near.x + near.w) - @max(r.x, near.x);
            const h = @min(r.y + r.h, near.y + near.h) - @max(r.y, near.y);
            if (w > 0 and h > 0 and w * h > best_area) {
                best_area = w * h;
                best = r;
            }
        }
        return best;
    }

    // ── opening and closing ──────────────────────────────────────────────────────────────────

    fn openCard(s: *Session, depth: u8, src: Source, by: Device) void {
        std.debug.assert(depth <= s.len and depth < max_cards);
        const swap = depth < s.len;
        // Deeper cards go; the one at `depth` is replaced in place.
        s.closeTo(depth + 1);
        var chain_buf: [max_cards]Subject = undefined;
        for (s.cards[0..depth], 0..) |c, i| chain_buf[i] = c.subject;
        chain_buf[depth] = src.subject;
        const card = &s.cards[depth];
        card.* = .{ .subject = src.subject, .source = src, .opened_by = by };
        if (depth >= s.len) s.len = depth + 1;
        s.in_links = true;
        const links = resolveLinks(s.resolver, chain_buf[0 .. depth + 1], @min(s.cfg.max_depth, max_cards), &card.links);
        s.in_links = false;
        card.link_len = @intCast(links.len);
        s.pending = null;
        s.grace_t = null;
        s.touch = @intCast(depth);
        s.emit(.{ .open = .{ .card = depth, .swap = swap } });
    }

    /// Closes every card from index `n` on, deepest first.
    fn closeTo(s: *Session, n: u8) void {
        while (s.len > n) {
            s.len -= 1;
            s.emit(.{ .close = s.len });
        }
        if (s.len == 0) {
            s.grace_t = null;
            s.touch = -1;
        } else if (s.touch >= s.len) s.touch = @intCast(s.len - 1);
    }

    pub fn closeAll(s: *Session) void {
        s.pending = null;
        s.closeTo(0);
    }

    /// Closes the deepest card, pinned or not (Escape).
    pub fn back(s: *Session) void {
        s.pending = null;
        if (s.len > 0) s.closeTo(s.len - 1);
    }

    /// Drops everything without events: a hot reload swapped the tree, so the host hides nothing it cannot name.
    pub fn reset(s: *Session) void {
        const cfg = s.cfg;
        const resolver = s.resolver;
        s.* = .{ .cfg = cfg, .resolver = resolver };
    }

    pub fn pin(s: *Session, card: u8, on_: bool) void {
        if (card >= s.len) return;
        s.cards[card].pinned = on_;
        if (!on_) s.refreshGrace();
    }

    /// The source `ref` is gone (cleared, or its node removed): a dwell waiting on it, an armed long-press and a block
    /// naming it end. An open card is the caller's to close.
    pub fn dropSource(s: *Session, ref: u64) void {
        if (s.pending) |p| if (p.src.ref == ref) {
            s.pending = null;
        };
        if (s.press) |*p| if (p.src) |ps| if (ps.ref == ref) {
            p.src = null;
            p.armed = false;
        };
        if (s.blocked) |b| if (b.ref == ref) {
            s.blocked = null;
        };
    }

    /// The open root card's source was registered again with another subject (a recycled row): the card swaps to it in
    /// place, deeper cards and locks go. A waiting dwell on the old subject is retargeted. No-op otherwise.
    pub fn retarget(s: *Session, src: Source) void {
        if (s.pending) |*p| if (p.depth == 0 and p.src.same(src)) {
            p.src = src;
        };
        if (s.press) |*p| if (p.src) |ps| if (ps.same(src)) {
            p.src = src;
        };
        if (s.len == 0 or !s.cards[0].source.same(src) or s.cards[0].subject.eql(src.subject)) return;
        s.openCard(0, src, s.cards[0].opened_by);
    }

    /// Opens (or swaps) the root card for `src` at once, as a game's own trigger would (an "inspect" button).
    pub fn open(s: *Session, src: Source, by: Device) void {
        s.device = by;
        if (s.lockDepth() >= 0) return;
        s.openCard(0, src, by);
    }

    /// Opens the nested card for link `link` of card `card` at once (a key or button on a controller).
    pub fn drill(s: *Session, card: u8, link: u8) bool {
        if (card >= s.len or link >= s.cards[card].link_len) return false;
        const c = &s.cards[card];
        return s.drillFrom(card, link, if (c.link_has_rect[link]) c.link_rects[link] else c.rect);
    }

    /// `drill`, hanging the nested card from `rect` (the box of the link that was pointed at).
    fn drillFrom(s: *Session, card: u8, link: u8, rect: Rect) bool {
        if (s.lockDepth() > card) return false;
        const c = &s.cards[card];
        if (card + 1 < s.len and s.cards[card + 1].subject.eql(c.links[link])) return true;
        s.openCard(card + 1, .{
            .ref = linkRef(c.source.ref, link),
            .subject = c.links[link],
            .rect = rect,
            .strategy = .right,
            .close = c.source.close,
        }, s.device);
        return true;
    }

    /// Adds `subject` to the links of the open card `card`, as one written in the card's own text. The resolver's rules
    /// apply: a subject already listed is not added twice, and the card itself, a card above it, a kind or session
    /// at its depth limit and a full card add nothing. Returns the link index, the listed one when there was one, or
    /// null when the subject is left out.
    pub fn addLink(s: *Session, card: u8, subject: Subject) ?u8 {
        if (card >= s.len) return null;
        const c = &s.cards[card];
        for (c.linkSlice(), 0..) |l, i| if (l.eql(subject)) return @intCast(i);
        for (s.cards[0 .. card + 1]) |a| if (a.subject.eql(subject)) return null;
        const depth = @as(usize, card) + 1;
        if (depth >= @min(s.cfg.max_depth, max_cards)) return null;
        if (depth + 1 > s.resolver.limitOf(subject.kind, @min(s.cfg.max_depth, max_cards))) return null;
        if (c.link_len == max_links) return null;
        c.links[c.link_len] = subject;
        c.link_len += 1;
        return c.link_len - 1;
    }

    /// The `ref` of the source of a nested card: its parent's source and the link.
    pub fn linkRef(parent: u64, link: u8) u64 {
        return parent *% 31 +% link +% 1;
    }

    // ── device ───────────────────────────────────────────────────────────────────────────────

    /// A different device is in use: pending opens, grace and any press end, every hold lock is dropped, and the cards
    /// that nothing pins close (a pinned card and those under it stay).
    pub fn setDevice(s: *Session, d: Device) void {
        if (d == s.device) return;
        s.device = d;
        s.pending = null;
        s.grace_t = null;
        s.press = null;
        s.blocked = null;
        s.touch = -1;
        for (s.cards[0..s.len]) |*c| c.held = false;
        s.closeTo(@intCast(s.lockDepth() + 1));
    }

    // ── geometry ─────────────────────────────────────────────────────────────────────────────

    fn cardAt(s: *const Session, x: f32, y: f32) ?u8 {
        var k: i32 = @as(i32, s.len) - 1;
        while (k >= 0) : (k -= 1) if (s.cards[@intCast(k)].rect.contains(x, y)) return @intCast(k);
        return null;
    }

    const LinkHit = struct { link: u8, rect: Rect };

    /// The link of `card` with a box at (`x`, `y`), and that box.
    fn linkAt(s: *const Session, card: u8, x: f32, y: f32) ?LinkHit {
        const c = &s.cards[card];
        for (0..c.link_len) |i| {
            for (c.link_parts[i][0..c.link_part_n[i]]) |r| if (r.contains(x, y)) return .{ .link = @intCast(i), .rect = r };
        }
        return null;
    }

    /// The deepest card the pointer keeps open: on the card, on its source, or on the way between the two.
    fn touchAt(s: *const Session, x: f32, y: f32) i8 {
        var k: i32 = @as(i32, s.len) - 1;
        while (k >= 0) : (k -= 1) {
            const c = &s.cards[@intCast(k)];
            if (c.rect.contains(x, y) or c.source.rect.contains(x, y)) return @intCast(k);
            if (c.rect.w > 0 and corridor(c.source.rect, c.rect).inflate(s.cfg.travel_pad).contains(x, y)) return @intCast(k);
        }
        return -1;
    }

    /// Starts or stops the grace timer for cards deeper than what is touched or locked.
    fn refreshGrace(s: *Session) void {
        const keep: i32 = @max(s.touch, s.lockDepth());
        if (keep + 1 >= s.len) {
            s.grace_t = null;
        } else if (s.grace_t == null) s.grace_t = 0;
    }

    fn allowed(s: *const Session, depth: u8) bool {
        return s.lockDepth() < @as(i32, depth);
    }

    fn setPending(s: *Session, src: Source, depth: u8, need: f32) void {
        if (s.pending) |p| if (p.depth == depth and p.src.same(src) and p.src.subject.eql(src.subject)) {
            s.pending.?.src = src;
            return;
        };
        s.pending = .{ .src = src, .depth = depth, .need = need };
    }

    // ── mouse ────────────────────────────────────────────────────────────────────────────────

    /// A mouse with no button down is at (`x`, `y`); `src` is the source under it, if any and not covered by a card.
    pub fn hover(s: *Session, x: f32, y: f32, src: ?Source) void {
        s.setDevice(.mouse);
        if (s.blocked) |b| if (src == null or !src.?.same(b)) {
            s.blocked = null;
        };
        s.touch = s.touchAt(x, y);
        // The caller's hit test is authoritative (hit padding can put the pointer outside the source's rect): the open
        // card's own source under the pointer keeps it.
        if (src) |sc| if (s.len > 0 and s.cards[0].source.same(sc) and s.cards[0].subject.eql(sc.subject)) {
            s.touch = @max(s.touch, 0);
        };
        if (s.cardAt(x, y)) |k| {
            // On a card: a link row drills, anywhere else on a card ends a pending open of a source.
            if (s.linkAt(k, x, y)) |hit| {
                const c = &s.cards[k];
                const already = k + 1 < s.len and s.cards[k + 1].subject.eql(c.links[hit.link]);
                if (already or !s.allowed(k + 1)) {
                    s.pending = null;
                } else s.setPending(s.linkSource(k, hit.link, hit.rect), k + 1, s.cfg.drill_dwell);
            } else s.pending = null;
        } else if (src) |sc| {
            const same = s.len > 0 and s.cards[0].source.same(sc) and s.cards[0].subject.eql(sc.subject);
            const is_blocked = if (s.blocked) |b| b.same(sc) else false;
            if (same or is_blocked or !s.allowed(0)) {
                s.pending = null;
            } else s.setPending(sc, 0, if (s.len > 0) s.cfg.swap_dwell else s.cfg.dwell);
        } else s.pending = null;
        s.refreshGrace();
    }

    fn linkSource(s: *const Session, card: u8, link: u8, rect: Rect) Source {
        const c = &s.cards[card];
        return .{
            .ref = linkRef(c.source.ref, link),
            .subject = c.links[link],
            .rect = rect,
            .strategy = .right,
            .close = c.source.close,
        };
    }

    /// The mouse left the window.
    pub fn leave(s: *Session) void {
        s.pending = null;
        s.blocked = null;
        s.touch = -1;
        s.refreshGrace();
    }

    // ── focus ────────────────────────────────────────────────────────────────────────────────

    /// Keyboard or controller focus moved to `src`, or to something that is no source (null).
    pub fn focus(s: *Session, src: ?Source) void {
        s.setDevice(.focus);
        s.pending = null;
        const same = src != null and s.len > 0 and s.cards[0].source.same(src.?) and s.cards[0].subject.eql(src.?.subject);
        if (same) {
            // The focus stays where it was: a drilled chain stays too.
            s.touch = @max(s.touch, 0);
        } else {
            s.touch = -1;
            if (src) |sc| if (s.allowed(0)) s.setPending(sc, 0, if (s.len > 0) s.cfg.swap_dwell else s.cfg.focus_dwell);
        }
        s.refreshGrace();
    }

    // ── press, tap, long-press ───────────────────────────────────────────────────────────────

    /// A pointer went down at (`x`, `y`) on `dev` (`mouse` or `touch`); `src` is the source under it, if any. Only one
    /// press is tracked: a second pointer is ignored until the first ends.
    pub fn pressDown(s: *Session, dev: Device, pointer: u32, x: f32, y: f32, src: ?Source) void {
        std.debug.assert(dev != .focus);
        s.setDevice(dev);
        if (s.press != null) return;
        s.pending = null;
        const on_card = s.cardAt(x, y);
        var p: Press = .{ .pointer = pointer, .device = dev, .start = .{ .x = x, .y = y }, .src = null, .on_card = on_card, .link = null };
        if (on_card) |k| {
            p.link = if (s.linkAt(k, x, y)) |hit| hit.link else null;
            s.cards[k].held = true;
            s.touch = @intCast(k);
        } else if (src) |sc| {
            p.src = sc;
            // A source that closes when the hold lets go (`CloseRule.release`) is a hold-to-peek: its press arms the
            // long-press with or without an action.
            const long = (sc.action or sc.close == .release) and sc.long_press and (dev == .touch or s.cfg.long_press_mouse);
            if (sc.action or dev == .mouse) {
                // Pressing a control, or any source with a mouse, is no wish for its tooltip: it goes, and a mouse
                // does not bring it back until it leaves the source.
                s.closeAll();
                if (dev == .mouse) s.blocked = sc;
            }
            p.armed = long;
        } else {
            // Empty space ends the chain, pinned or not.
            s.closeAll();
        }
        s.press = p;
    }

    /// The pressed pointer moved to (`x`, `y`).
    pub fn pressMove(s: *Session, pointer: u32, x: f32, y: f32) void {
        const p = &(s.press orelse return);
        if (p.pointer != pointer or p.moved) return;
        const dx = x - p.start.x;
        const dy = y - p.start.y;
        if (dx * dx + dy * dy > s.cfg.slop * s.cfg.slop) p.moved = true;
    }

    /// The press ended. `canceled`: the pointer was taken away, so it is no tap. Returns whether a long-press had fired
    /// (the control's press was cancelled then, so there is no click).
    pub fn pressUp(s: *Session, pointer: u32, x: f32, y: f32, canceled: bool) bool {
        const p = s.press orelse return false;
        if (p.pointer != pointer) return false;
        s.press = null;
        if (p.on_card) |k| if (k < s.len) {
            s.cards[k].held = false;
        };
        if (p.fired) {
            if (s.len > 0) {
                s.cards[0].held = false;
                if (s.cards[0].source.close == .release) s.closeAll();
            }
            return true;
        }
        if (canceled or p.moved) {
            s.refreshGrace();
            return false;
        }
        if (p.on_card) |k| if (k < s.len) {
            // A tap or click on a link row drills, anywhere else on a card it closes the cards below it.
            // A touch tap pins (the finger cannot hover to keep it); a mouse card follows the hover, `pin` pins it.
            if (p.device == .touch) s.cards[k].pinned = true;
            const hit = s.linkAt(k, x, y);
            if (p.link != null and hit != null and hit.?.link == p.link.?) {
                _ = s.drillFrom(k, hit.?.link, hit.?.rect);
            } else s.closeTo(k + 1);
            s.refreshGrace();
            return false;
        };
        if (p.device == .touch) if (p.src) |sc| if (!sc.action) {
            const same = s.len > 0 and s.cards[0].source.same(sc) and s.cards[0].subject.eql(sc.subject);
            if (same) s.closeAll() else s.openCard(0, sc, .touch);
        };
        return false;
    }

    // ── time ─────────────────────────────────────────────────────────────────────────────────

    pub fn step(s: *Session, dt: f32) void {
        if (!(dt > 0)) return;
        if (s.press) |*p| if (p.armed and !p.moved and !p.fired) {
            p.t += dt;
            if (p.t >= s.cfg.long_press_time) {
                p.fired = true;
                const src = p.src.?;
                const pointer = p.pointer;
                // The card opens on the pressed source and is held until the finger lifts.
                s.openCard(0, src, p.device);
                s.cards[0].held = true;
                s.emit(.{ .long_press = pointer });
            }
        };
        if (s.pending) |*p| {
            p.t += dt;
            if (p.t >= p.need) {
                const pend = p.*;
                s.pending = null;
                if (s.allowed(pend.depth) and pend.depth <= s.len) s.openCard(pend.depth, pend.src, s.device);
            }
        }
        if (s.grace_t) |*t| {
            t.* += dt;
            if (t.* >= s.cfg.grace) {
                s.grace_t = null;
                const keep: i32 = @max(s.touch, s.lockDepth());
                s.closeTo(@intCast(keep + 1));
            }
        }
        if (s.device == .touch and s.cfg.touch_close_after > 0 and s.len > 0) {
            const c = &s.cards[0];
            if (c.opened_by == .touch and c.source.close == .timed and s.lockDepth() < 0) {
                c.age += dt;
                if (c.age >= s.cfg.touch_close_after) s.closeAll();
            }
        }
    }
};
