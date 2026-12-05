//! U12 tests: the relation resolver, the placement math and the session state machine, all headless. `Sim` plays the
//! host's part: it drains the events, places each opened card with `place` and reports the rects back, so the travel
//! and link-row geometry the session tests are the real ones.
const std = @import("std");
const ts = @import("tooltip_session.zig");
const t = std.testing;

const Subject = ts.Subject;
const Rect = ts.Rect;
const Session = ts.Session;
const Event = ts.Event;
const Source = ts.Source;

fn item(id: u32) Subject {
    return .{ .kind = 1, .id = id };
}
fn skill(id: u32) Subject {
    return .{ .kind = 2, .id = id };
}

const Edge = struct { from: Subject, to: Subject };
const Edges = []const Edge;

fn linksOf(ctx: ?*anyopaque, subject: Subject, out: *ts.LinkList) void {
    const edges: *const Edges = @ptrCast(@alignCast(ctx.?));
    for (edges.*) |e| if (e.from.eql(subject)) out.add(e.to);
}

// ── resolver ─────────────────────────────────────────────────────────────────────────────────

test "resolver: dedup, self, ancestors, order" {
    const edges: Edges = &.{
        .{ .from = item(1), .to = item(1) }, // self
        .{ .from = item(1), .to = item(2) },
        .{ .from = item(1), .to = item(2) }, // twice
        .{ .from = item(1), .to = item(3) },
        .{ .from = item(1), .to = skill(9) },
        .{ .from = item(2), .to = item(1) }, // an ancestor when 2 is the second card
        .{ .from = item(2), .to = item(3) },
        .{ .from = item(2), .to = item(2) },
    };
    const r: ts.Resolver = .{ .ctx = @ptrCast(@constCast(&edges)), .links = linksOf };
    var out: [ts.max_links]Subject = undefined;
    const root = ts.resolveLinks(r, &.{item(1)}, 3, &out);
    try t.expectEqual(@as(usize, 3), root.len);
    try t.expect(root[0].eql(item(2)));
    try t.expect(root[1].eql(item(3)));
    try t.expect(root[2].eql(skill(9)));
    const second = ts.resolveLinks(r, &.{ item(1), item(2) }, 3, &out);
    try t.expectEqual(@as(usize, 1), second.len);
    try t.expect(second[0].eql(item(3)));
    // A chain that is already at the deepest card has no links.
    try t.expectEqual(@as(usize, 0), ts.resolveLinks(r, &.{ item(1), item(2) }, 2, &out).len);
    try t.expectEqual(@as(usize, 0), ts.resolveLinks(r, &.{ item(1), item(2), item(3) }, 9, &out).len);
    // No resolver, no links.
    try t.expectEqual(@as(usize, 0), ts.resolveLinks(.{}, &.{item(1)}, 3, &out).len);
    // The caller's buffer bounds the result.
    var one: [1]Subject = undefined;
    try t.expectEqual(@as(usize, 1), ts.resolveLinks(r, &.{item(1)}, 3, &one).len);
}

test "resolver: depth limits by kind" {
    const edges: Edges = &.{
        .{ .from = item(1), .to = skill(9) },
        .{ .from = item(1), .to = item(2) },
        .{ .from = item(2), .to = skill(9) },
        .{ .from = item(2), .to = item(3) },
    };
    // A skill may be a first card or a second one, never a third; an item may sit at most two deep.
    const limits = [_]ts.KindLimit{ .{ .kind = 2, .max_depth = 2 }, .{ .kind = 1, .max_depth = 2 } };
    const r: ts.Resolver = .{ .ctx = @ptrCast(@constCast(&edges)), .links = linksOf, .limits = &limits };
    var out: [ts.max_links]Subject = undefined;
    const a = ts.resolveLinks(r, &.{item(1)}, 4, &out);
    try t.expectEqual(@as(usize, 2), a.len); // skill and item both fit at depth 2
    const b = ts.resolveLinks(r, &.{ item(1), item(2) }, 4, &out);
    try t.expectEqual(@as(usize, 0), b.len); // depth 3 for both kinds is over their limit
    try t.expectEqual(@as(u8, 2), r.limitOf(2, 4));
    try t.expectEqual(@as(u8, 3), r.limitOf(7, 3));
}

// ── placement ────────────────────────────────────────────────────────────────────────────────

const bounds: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 800 };

fn placeAt(src: Rect, strategy: ts.Strategy, w: f32, h: f32, last: ?ts.Side) ts.Placed {
    return ts.place(.{ .anchor = src, .w = w, .h = h, .bounds = bounds, .strategy = strategy, .last = last });
}

test "placement: a card that fits is fully inside the bounds on every side and corner" {
    const xs = [_]f32{ 0, 1, 180, 359, 360 };
    const ys = [_]f32{ 0, 1, 380, 759, 760 };
    const strategies = [_]ts.Strategy{ .above, .below, .left, .right, .pointer };
    for (strategies) |st| for (xs) |x| for (ys) |y| {
        const src: Rect = .{ .x = x, .y = y, .w = 40, .h = 40 };
        const p = placeAt(src, st, 120, 80, null);
        try t.expect(p.fits);
        try t.expect(p.rect.inside(bounds));
        // It sits on the side it says and does not overlap the source.
        try t.expect(!p.rect.intersects(src));
    };
}

test "placement: a card that fits nowhere is clamped, never off-screen" {
    // Taller than the bounds on the main axis: clamped to the top edge.
    const p = placeAt(.{ .x = 100, .y = 400, .w = 40, .h = 40 }, .above, 120, 900, null);
    try t.expect(!p.fits);
    try t.expectEqual(@as(f32, 0), p.rect.y);
    try t.expect(p.rect.x >= 0 and p.rect.right() <= 400);
    // Wider than the bounds: pinned to the left edge.
    const q = placeAt(.{ .x = 100, .y = 400, .w = 40, .h = 40 }, .below, 500, 80, null);
    try t.expectEqual(@as(f32, 0), q.rect.x);
    // A side strategy with no room either way picks the side with more room and stays inside.
    const r = placeAt(.{ .x = 100, .y = 400, .w = 40, .h = 40 }, .left, 300, 80, null);
    try t.expect(!r.fits);
    try t.expectEqual(ts.Side.right, r.side);
    try t.expect(r.rect.right() <= 400 and r.rect.x >= 0);
}

test "placement: mirror once to the opposite side, back only with room to spare" {
    // Too close to the top for a card above: below.
    const top = placeAt(.{ .x = 180, .y = 40, .w = 40, .h = 40 }, .above, 120, 80, null);
    try t.expectEqual(ts.Side.below, top.side);
    // Plenty of room above: the preferred side.
    const mid = placeAt(.{ .x = 180, .y = 400, .w = 40, .h = 40 }, .above, 120, 80, null);
    try t.expectEqual(ts.Side.above, mid.side);
    // The card above would fit by 2 px (y = 88 - 6 - 80), less than the hysteresis: a card that flipped stays below.
    const edge: Rect = .{ .x = 180, .y = 88, .w = 40, .h = 40 };
    try t.expectEqual(ts.Side.below, placeAt(edge, .above, 120, 80, .below).side);
    // ... while a fresh card takes the preferred side.
    try t.expectEqual(ts.Side.above, placeAt(edge, .above, 120, 80, null).side);
    // With the hysteresis cleared the flipped card goes back.
    const roomy: Rect = .{ .x = 180, .y = 120, .w = 40, .h = 40 };
    try t.expectEqual(ts.Side.above, placeAt(roomy, .above, 120, 80, .below).side);
}

test "placement: a source that stays put never flips, a moving one flips once each way" {
    var side: ?ts.Side = null;
    var flips: usize = 0;
    // 100 frames of the same source near the edge, jittering by half a pixel inside the hysteresis band.
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const y: f32 = 90 + (if (i % 2 == 0) @as(f32, 0.5) else @as(f32, -0.5));
        const p = placeAt(.{ .x = 180, .y = y, .w = 40, .h = 40 }, .above, 120, 80, side);
        if (side != null and side.? != p.side) flips += 1;
        side = p.side;
    }
    try t.expectEqual(@as(usize, 0), flips);
    // The source slides down past the edge and back up: one flip each way.
    side = null;
    flips = 0;
    var y: f32 = 40;
    while (y < 300) : (y += 0.5) {
        const p = placeAt(.{ .x = 180, .y = y, .w = 40, .h = 40 }, .above, 120, 80, side);
        if (side != null and side.? != p.side) flips += 1;
        side = p.side;
    }
    try t.expectEqual(@as(usize, 1), flips);
    while (y > 40) : (y -= 0.5) {
        const p = placeAt(.{ .x = 180, .y = y, .w = 40, .h = 40 }, .above, 120, 80, side);
        if (side != null and side.? != p.side) flips += 1;
        side = p.side;
    }
    try t.expectEqual(@as(usize, 2), flips);
}

test "placement: the pointer strategy hangs below the pointer and flips above at the bottom edge" {
    const mid = ts.place(.{ .anchor = .{ .x = 200, .y = 400 }, .w = 120, .h = 80, .bounds = bounds, .strategy = .pointer, .gap = 18 });
    try t.expectEqual(ts.Side.below, mid.side);
    try t.expectEqual(@as(f32, 200), mid.rect.x); // starts at the pointer
    try t.expectEqual(@as(f32, 418), mid.rect.y);
    const low = ts.place(.{ .anchor = .{ .x = 200, .y = 760 }, .w = 120, .h = 80, .bounds = bounds, .strategy = .pointer, .gap = 18 });
    try t.expectEqual(ts.Side.above, low.side);
    try t.expectEqual(@as(f32, 662), low.rect.y);
    const right = ts.place(.{ .anchor = .{ .x = 395, .y = 400 }, .w = 120, .h = 80, .bounds = bounds, .strategy = .pointer, .gap = 18 });
    try t.expect(right.rect.inside(bounds));
}

test "placement: a nested card sits beside its parent and leaves the source row uncovered" {
    const parent: Rect = .{ .x = 60, .y = 346, .w = 120, .h = 80 };
    const row: Rect = .{ .x = 64, .y = 370, .w = 112, .h = 18 };
    const base: ts.PlaceIn = .{ .anchor = parent, .w = 100, .h = 60, .bounds = bounds, .strategy = .right, .@"align" = .start, .align_to = row, .keep_clear = row };
    const a = ts.place(base);
    try t.expectEqual(ts.Side.right, a.side);
    try t.expectEqual(@as(f32, 186), a.rect.x);
    try t.expectEqual(@as(f32, 370), a.rect.y); // its top lines up with the row
    try t.expect(!a.rect.intersects(row));
    // No room on the right: it mirrors to the left of the parent.
    var near = base;
    near.anchor = .{ .x = 270, .y = 346, .w = 120, .h = 80 };
    near.align_to = .{ .x = 274, .y = 370, .w = 112, .h = 18 };
    near.keep_clear = near.align_to;
    const b = ts.place(near);
    try t.expectEqual(ts.Side.left, b.side);
    try t.expectEqual(@as(f32, 164), b.rect.x);
    try t.expect(!b.rect.intersects(near.keep_clear.?));
    // No room on either side: above or below the parent, still off the row.
    var wide = base;
    wide.anchor = .{ .x = 0, .y = 346, .w = 400, .h = 80 };
    wide.align_to = .{ .x = 4, .y = 370, .w = 392, .h = 18 };
    wide.keep_clear = wide.align_to;
    const c = ts.place(wide);
    try t.expect(c.side == .above or c.side == .below);
    try t.expect(c.rect.inside(bounds));
    try t.expect(!c.rect.intersects(wide.keep_clear.?));
}

test "corridor: overlap along one axis, the gap along the other" {
    const a: Rect = .{ .x = 100, .y = 300, .w = 40, .h = 40 };
    const b: Rect = .{ .x = 60, .y = 346, .w = 120, .h = 80 };
    const c = ts.corridor(a, b);
    try t.expectEqual(@as(f32, 100), c.x);
    try t.expectEqual(@as(f32, 40), c.w);
    try t.expectEqual(@as(f32, 340), c.y);
    try t.expectEqual(@as(f32, 6), c.h);
}

// ── session ──────────────────────────────────────────────────────────────────────────────────

const card_w = 120;
const card_h = 80;
const A: Source = .{ .ref = 1, .subject = item(1), .rect = .{ .x = 100, .y = 300, .w = 40, .h = 40 }, .strategy = .below };
const B: Source = .{ .ref = 2, .subject = item(2), .rect = .{ .x = 200, .y = 300, .w = 40, .h = 40 }, .strategy = .below };
const act: Source = .{ .ref = 3, .subject = item(3), .rect = .{ .x = 100, .y = 500, .w = 60, .h = 30 }, .strategy = .below, .action = true };

const edges_demo: Edges = &.{
    .{ .from = item(1), .to = item(10) },
    .{ .from = item(1), .to = item(11) },
    .{ .from = item(10), .to = item(1) },
    .{ .from = item(10), .to = item(12) },
};

const Sim = struct {
    s: Session = .{},
    edges: Edges = edges_demo,
    log: [64]Event = undefined,
    n: usize = 0,
    long_press: ?u32 = null,

    fn init(sim: *Sim) void {
        sim.s.resolver = .{ .ctx = @ptrCast(&sim.edges), .links = linksOf };
    }

    /// The host's work: drain, place new cards, give link rows rects. Returns the events seen.
    fn pump(sim: *Sim) []const Event {
        sim.n = 0;
        while (sim.s.poll()) |e| {
            if (sim.n < sim.log.len) sim.log[sim.n] = e;
            sim.n += 1;
            switch (e) {
                .open => |o| {
                    const c = &sim.s.cards[o.card];
                    const parent: ?Rect = if (o.card > 0) sim.s.cards[o.card - 1].rect else null;
                    const p = if (parent) |pr| ts.place(.{
                        .anchor = pr,
                        .w = card_w,
                        .h = card_h,
                        .bounds = bounds,
                        .strategy = .right,
                        .@"align" = .start,
                        .align_to = c.source.rect,
                        .keep_clear = c.source.rect,
                        .last = c.side,
                    }) else ts.place(.{
                        .anchor = c.source.rect,
                        .w = card_w,
                        .h = card_h,
                        .bounds = bounds,
                        .strategy = c.source.strategy,
                        .last = c.side,
                    });
                    sim.s.setCardRect(o.card, p.rect, p.side);
                    for (0..c.link_len) |i| {
                        const fi: f32 = @floatFromInt(i);
                        sim.s.setLinkRect(o.card, @intCast(i), .{ .x = p.rect.x + 4, .y = p.rect.y + 4 + fi * 20, .w = card_w - 8, .h = 18 });
                    }
                },
                .long_press => |pointer| sim.long_press = pointer,
                .close => {},
            }
        }
        return sim.log[0..@min(sim.n, sim.log.len)];
    }

    fn step(sim: *Sim, dt: f32) []const Event {
        sim.s.step(dt);
        return sim.pump();
    }

    fn hover(sim: *Sim, x: f32, y: f32, src: ?Source) []const Event {
        sim.s.hover(x, y, src);
        return sim.pump();
    }

    fn tap(sim: *Sim, x: f32, y: f32, src: ?Source) void {
        sim.s.pressDown(.touch, 1, x, y, src);
        _ = sim.pump();
        _ = sim.s.pressUp(1, x, y, false);
        _ = sim.pump();
    }

    fn cardCenter(sim: *Sim, k: u8) [2]f32 {
        const r = sim.s.cards[k].rect;
        return .{ r.x + r.w / 2, r.y + r.h - 4 }; // below the link rows
    }

    fn rowCenter(sim: *Sim, k: u8, link: u8) [2]f32 {
        const r = sim.s.cards[k].link_rects[link];
        return .{ r.x + r.w / 2, r.y + r.h / 2 };
    }
};

fn expectOpen(ev: []const Event, card: u8, swap: bool) !void {
    try t.expectEqual(@as(usize, 1), ev.len);
    try t.expectEqual(card, ev[0].open.card);
    try t.expectEqual(swap, ev[0].open.swap);
}

fn expectClose(ev: []const Event, cards: []const u8) !void {
    try t.expectEqual(cards.len, ev.len);
    for (cards, ev) |c, e| try t.expectEqual(c, e.close);
}

test "mouse: hover dwell opens, leaving closes after the grace period" {
    var sim: Sim = .{};
    sim.init();
    try t.expectEqual(@as(usize, 0), sim.hover(110, 310, A).len);
    try t.expectEqual(@as(usize, 0), sim.step(0.3).len);
    try expectOpen(sim.step(0.3), 0, false);
    try t.expect(sim.s.cards[0].subject.eql(item(1)));
    try t.expectEqual(@as(u8, 2), sim.s.cards[0].link_len);
    // Moving within the source keeps it; nothing closes however long.
    _ = sim.hover(112, 312, A);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    // Off the source: grace first, then it closes.
    _ = sim.hover(300, 600, null);
    try t.expectEqual(@as(usize, 0), sim.step(0.2).len);
    try expectClose(sim.step(0.1), &.{0});
    try t.expect(!sim.s.isOpen());
}

test "mouse: the pointer may travel from the source to the card, or rest on the card" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    const card = sim.s.cards[0].rect;
    // Through the gap between source (bottom 340) and card (top 346), then onto the card.
    _ = sim.hover(120, 343, null);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    const mid = sim.cardCenter(0);
    _ = sim.hover(mid[0], mid[1], null);
    try t.expectEqual(@as(usize, 0), sim.step(5).len);
    try t.expect(card.contains(mid[0], mid[1]));
    // Leaving the card closes it after the grace; coming back within it cancels the close.
    _ = sim.hover(390, 700, null);
    _ = sim.step(0.2);
    _ = sim.hover(mid[0], mid[1], null);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    _ = sim.hover(390, 700, null);
    try expectClose(sim.step(0.3), &.{0});
}

test "mouse: another source swaps in place before the grace period ends" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    _ = sim.hover(210, 310, B);
    try t.expectEqual(@as(usize, 0), sim.step(0.1).len);
    try expectOpen(sim.step(0.05), 0, true);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
    // Back to A before the swap dwell is over: nothing happens to B's card.
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.05);
    _ = sim.hover(210, 310, B);
    try t.expectEqual(@as(usize, 0), sim.step(0.3).len);
}

test "mouse: drill to a nested card, travel, and the chain closes deepest first" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    const row = sim.rowCenter(0, 0);
    _ = sim.hover(row[0], row[1], null);
    try t.expectEqual(@as(usize, 0), sim.step(0.1).len);
    try expectOpen(sim.step(0.15), 1, false);
    try t.expect(sim.s.cards[1].subject.eql(item(10)));
    // The nested card's link back to item 1 is an ancestor and item 12 is its only link.
    try t.expectEqual(@as(u8, 1), sim.s.cards[1].link_len);
    try t.expect(sim.s.cards[1].links[0].eql(item(12)));
    // Along the corridor between the row and the nested card, then on it: both stay.
    const nested = sim.s.cards[1].rect;
    _ = sim.hover(nested.x - 3, row[1], null);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    _ = sim.hover(nested.x + 20, nested.y + 40, null);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    // Back on the parent card away from its rows: the nested card goes, the parent stays.
    const parent = sim.s.cards[0].rect;
    _ = sim.hover(parent.x + 60, parent.y + parent.h - 3, null);
    try t.expectEqual(@as(usize, 0), sim.step(0.2).len);
    try expectClose(sim.step(0.1), &.{1});
    try t.expectEqual(@as(u8, 1), sim.s.len);
    // Drill again and leave everything: nested first.
    _ = sim.hover(row[0], row[1], null);
    _ = sim.step(0.25);
    _ = sim.hover(390, 750, null);
    try expectClose(sim.step(0.3), &.{ 1, 0 });
}

test "mouse: a press closes the card and the source stays shut until the mouse leaves it" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    sim.s.pressDown(.mouse, 1, 110, 310, A);
    try expectClose(sim.pump(), &.{0});
    try t.expect(!sim.s.pressUp(1, 110, 310, false));
    _ = sim.hover(112, 311, A);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    _ = sim.hover(300, 600, null);
    _ = sim.hover(110, 310, A);
    try expectOpen(sim.step(0.6), 0, false);
}

test "locks: a pinned card stays, a held card stays while pressed, unpinning starts the grace" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    sim.s.pin(0, true);
    _ = sim.hover(390, 750, null);
    try t.expectEqual(@as(usize, 0), sim.step(5).len);
    // Hovering another source does not swap a pinned card.
    _ = sim.hover(210, 310, B);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    sim.s.pin(0, false);
    _ = sim.pump();
    try expectClose(sim.step(0.3), &.{0});
    // A hold: the mouse is pressed on the card and wanders off; the card stays until the button is up.
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    const mid = sim.cardCenter(0);
    sim.s.pressDown(.mouse, 1, mid[0], mid[1], null);
    _ = sim.pump();
    sim.s.leave();
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    try t.expect(sim.s.cards[0].held);
    // A mouse click does not pin (the card follows the hover); `pin` does.
    _ = sim.s.pressUp(1, mid[0], mid[1], false);
    try t.expect(!sim.s.cards[0].held);
    try t.expect(!sim.s.cards[0].pinned);
    sim.s.pin(0, true);
    try t.expectEqual(@as(usize, 0), sim.step(5).len);
    // Escape (back) closes it, pinned or not.
    sim.s.back();
    try expectClose(sim.pump(), &.{0});
}

test "touch: tap opens on release, another source swaps, tapping it again closes" {
    var sim: Sim = .{};
    sim.init();
    sim.s.pressDown(.touch, 1, 110, 310, A);
    try t.expectEqual(@as(usize, 0), sim.pump().len); // nothing yet: it may become a scroll
    _ = sim.s.pressUp(1, 110, 310, false);
    try expectOpen(sim.pump(), 0, false);
    sim.tap(210, 310, B);
    try expectOpen(sim.log[0..sim.n], 0, true);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
    sim.tap(210, 310, B);
    try expectClose(sim.log[0..sim.n], &.{0});
}

test "touch: a press that travels is no tap" {
    var sim: Sim = .{};
    sim.init();
    sim.s.pressDown(.touch, 1, 110, 310, A);
    sim.s.pressMove(1, 110, 340);
    _ = sim.s.pressUp(1, 110, 340, false);
    try t.expectEqual(@as(usize, 0), sim.pump().len);
    try t.expect(!sim.s.isOpen());
    sim.s.pressDown(.touch, 1, 110, 310, A);
    _ = sim.s.pressUp(1, 110, 310, true); // taken away
    try t.expect(!sim.s.isOpen());
}

test "touch: tapping the card keeps it, tapping empty space closes, a timed card times out" {
    var sim: Sim = .{};
    sim.init();
    sim.tap(110, 310, A);
    try t.expect(sim.s.isOpen());
    // Untouched, a timed card closes by itself.
    try t.expectEqual(@as(usize, 0), sim.step(3.9).len);
    try expectClose(sim.step(0.2), &.{0});
    // Tap the card: pinned, so it stays however long.
    sim.tap(110, 310, A);
    const mid = sim.cardCenter(0);
    sim.tap(mid[0], mid[1], null);
    try t.expect(sim.s.cards[0].pinned);
    try t.expectEqual(@as(usize, 0), sim.step(30).len);
    // Tap empty space: closes even a pinned card.
    sim.s.pressDown(.touch, 1, 380, 700, null);
    try expectClose(sim.pump(), &.{0});
    _ = sim.s.pressUp(1, 380, 700, false);
    // A source that chooses `tap_away` never times out.
    var keep = A;
    keep.close = .tap_away;
    sim.tap(110, 310, keep);
    try t.expectEqual(@as(usize, 0), sim.step(60).len);
    try t.expect(sim.s.isOpen());
}

test "touch: tapping a link row drills and pins, tapping the parent elsewhere drops the nested card" {
    var sim: Sim = .{};
    sim.init();
    sim.tap(110, 310, A);
    const row = sim.rowCenter(0, 1);
    sim.tap(row[0], row[1], null);
    try t.expectEqual(@as(u8, 2), sim.s.len);
    try t.expect(sim.s.cards[1].subject.eql(item(11)));
    try t.expect(sim.s.cards[0].pinned);
    // Another row swaps the nested card in place.
    const row0 = sim.rowCenter(0, 0);
    sim.tap(row0[0], row0[1], null);
    try expectOpen(sim.log[0..sim.n], 1, true);
    try t.expect(sim.s.cards[1].subject.eql(item(10)));
    // The same row again changes nothing.
    sim.tap(row0[0], row0[1], null);
    try t.expectEqual(@as(usize, 0), sim.n);
    // Tapping the parent away from its rows closes the nested card only.
    const mid = sim.cardCenter(0);
    sim.tap(mid[0], mid[1], null);
    try t.expectEqual(@as(u8, 1), sim.s.len);
}

test "touch: a tap on a control with an action does not open, it closes an open card" {
    var sim: Sim = .{};
    sim.init();
    sim.tap(110, 310, A);
    sim.s.pressDown(.touch, 1, 110, 510, act);
    try expectClose(sim.pump(), &.{0});
    try t.expect(!sim.s.pressUp(1, 110, 510, false));
    try t.expectEqual(@as(usize, 0), sim.pump().len);
    try t.expect(!sim.s.isOpen());
}

test "long-press: opens the card on a control with an action and reports it, so the click does not fire" {
    var sim: Sim = .{};
    sim.init();
    sim.s.pressDown(.touch, 7, 110, 510, act);
    _ = sim.pump();
    try t.expectEqual(@as(usize, 0), sim.step(0.4).len);
    try t.expectEqual(@as(?u32, null), sim.long_press);
    const ev = sim.step(0.2);
    try t.expectEqual(@as(usize, 2), ev.len);
    try t.expectEqual(@as(u8, 0), ev[0].open.card);
    try t.expectEqual(@as(u32, 7), ev[1].long_press);
    // Held while the finger is down; releasing keeps the card (timed) and says the long-press fired.
    try t.expect(sim.s.cards[0].held);
    try t.expectEqual(@as(usize, 0), sim.step(10).len);
    try t.expect(sim.s.pressUp(7, 110, 510, false));
    try t.expect(!sim.s.cards[0].held);
    try t.expect(sim.s.isOpen());
    // A moving finger is no long-press.
    var sim2: Sim = .{};
    sim2.init();
    sim2.s.pressDown(.touch, 1, 110, 510, act);
    _ = sim2.step(0.3);
    sim2.s.pressMove(1, 110, 540);
    try t.expectEqual(@as(usize, 0), sim2.step(1).len);
    try t.expectEqual(@as(?u32, null), sim2.long_press);
    try t.expect(!sim2.s.pressUp(1, 110, 540, false));
    // A press released before the time is a plain tap on the control.
    sim2.s.pressDown(.touch, 1, 110, 510, act);
    _ = sim2.step(0.3);
    try t.expect(!sim2.s.pressUp(1, 110, 510, false));
    try t.expectEqual(@as(usize, 0), sim2.step(1).len);
    try t.expect(!sim2.s.isOpen());
}

test "long-press: the release rule closes it on lift, a mouse needs the option" {
    var sim: Sim = .{};
    sim.init();
    var peek = act;
    peek.close = .release;
    sim.s.pressDown(.touch, 1, 110, 510, peek);
    _ = sim.step(0.6);
    try t.expect(sim.s.isOpen());
    try t.expect(sim.s.pressUp(1, 110, 510, false));
    try expectClose(sim.pump(), &.{0});
    // A mouse press on a control closes any tooltip and does not long-press by default.
    sim.s.pressDown(.mouse, 1, 110, 510, act);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    _ = sim.s.pressUp(1, 110, 510, false);
    sim.s.cfg.long_press_mouse = true;
    sim.s.pressDown(.mouse, 1, 110, 510, act);
    try t.expect(sim.step(0.6).len == 2);
    try t.expect(sim.s.pressUp(1, 110, 510, false));
}

test "long-press: a second pointer is ignored while the first is down" {
    var sim: Sim = .{};
    sim.init();
    sim.s.pressDown(.touch, 1, 110, 510, act);
    sim.s.pressDown(.touch, 2, 300, 600, null);
    try t.expectEqual(@as(usize, 0), sim.pump().len);
    try t.expect(!sim.s.pressUp(2, 300, 600, false));
    _ = sim.step(0.6);
    try t.expectEqual(@as(?u32, 1), sim.long_press);
}

test "focus: dwell opens, moving focus swaps, losing it closes after the grace period" {
    var sim: Sim = .{};
    sim.init();
    sim.s.focus(A);
    try t.expectEqual(@as(usize, 0), sim.step(0.5).len);
    try expectOpen(sim.step(0.2), 0, false);
    sim.s.focus(B);
    try t.expectEqual(@as(usize, 0), sim.step(0.1).len);
    try expectOpen(sim.step(0.05), 0, true);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
    // Focus resting on the same source changes nothing.
    sim.s.focus(B);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    sim.s.focus(null);
    try t.expectEqual(@as(usize, 0), sim.step(0.2).len);
    try expectClose(sim.step(0.1), &.{0});
}

test "focus: a drill from the keyboard opens the nested card and focus keeps the chain" {
    var sim: Sim = .{};
    sim.init();
    sim.s.focus(A);
    _ = sim.step(0.7);
    try t.expect(sim.s.drill(0, 0));
    try expectOpen(sim.pump(), 1, false);
    sim.s.focus(A);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    try t.expectEqual(@as(u8, 2), sim.s.len);
    try t.expect(!sim.s.drill(0, 5)); // no such link
    sim.s.back();
    try expectClose(sim.pump(), &.{1});
}

test "device switch: unpinned cards close, pinned ones stay, pending opens and presses end" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    // A touch press while the mouse card is open: it closes (and the press on empty space has nothing more to close).
    sim.s.pressDown(.touch, 1, 380, 700, null);
    try expectClose(sim.pump(), &.{0});
    _ = sim.s.pressUp(1, 380, 700, false);
    try t.expectEqual(ts.Device.touch, sim.s.device);
    // A pending hover open dies with the device switch.
    _ = sim.hover(110, 310, A);
    sim.s.pressDown(.touch, 1, 380, 700, null);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    _ = sim.s.pressUp(1, 380, 700, false);
    // A pinned card survives the switch to focus and back to mouse; a held one does not.
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    sim.s.pin(0, true);
    sim.s.focus(null);
    try t.expectEqual(@as(usize, 0), sim.step(3).len);
    try t.expect(sim.s.isOpen());
    _ = sim.hover(390, 750, null);
    try t.expectEqual(@as(usize, 0), sim.step(3).len);
    try t.expect(sim.s.isOpen());
    sim.s.pin(0, false);
    _ = sim.pump();
    _ = sim.step(0.3);
    try t.expect(!sim.s.isOpen());
    // A mouse card closes when focus takes over; a held card too.
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    const mid = sim.cardCenter(0);
    sim.s.pressDown(.mouse, 1, mid[0], mid[1], null);
    try t.expect(sim.s.cards[0].held);
    sim.s.focus(null);
    try expectClose(sim.pump(), &.{0});
    try t.expect(sim.s.press == null);
}

test "reset: a hot reload drops the session without events and it is usable again" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    _ = sim.hover(110, 310, A);
    sim.s.pressDown(.touch, 1, 110, 510, act);
    sim.s.reset();
    try t.expect(sim.s.poll() == null);
    try t.expect(!sim.s.isOpen());
    try t.expectEqual(@as(usize, 0), sim.step(5).len);
    // Config and resolver survive.
    try expectOpen(blk: {
        _ = sim.hover(110, 310, A);
        break :blk sim.step(0.6);
    }, 0, false);
    try t.expectEqual(@as(u8, 2), sim.s.cards[0].link_len);
}

test "the session is plain data: no allocator, bounded size" {
    try t.expect(@sizeOf(Session) < 8192);
    var sim: Sim = .{};
    sim.init();
    // A long mixed run leaves the event ring consistent (nothing dropped).
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        _ = sim.hover(110, 310, A);
        _ = sim.step(0.6);
        _ = sim.hover(300, 700, null);
        _ = sim.step(0.3);
        sim.tap(110, 310, A);
        sim.tap(380, 700, null);
    }
    try t.expectEqual(@as(usize, 0), sim.s.dropped);
}

// ── review fixes ─────────────────────────────────────────────────────────────────────────────

test "placement: a nested card keeps clear of every ancestor card, not just its parent" {
    const b: Rect = .{ .x = 4, .y = 4, .w = 232, .h = 592 };
    const c0: Rect = .{ .x = 4, .y = 236, .w = 100, .h = 70 };
    const c1: Rect = .{ .x = 110, .y = 260, .w = 100, .h = 70 };
    const row: Rect = .{ .x = 115, .y = 284, .w = 90, .h = 16 };
    var avoid = [_]Rect{ c0, c1 };
    var in: ts.PlaceIn = .{ .anchor = c1, .w = 100, .h = 70, .bounds = b, .strategy = .right, .@"align" = .start, .align_to = row, .keep_clear = row, .avoid = &avoid, .parent_side = .right };
    // Cascade right does not fit, left covers the first card, left of the union does not fit: below the parent.
    const p = ts.place(in);
    try t.expectEqual(ts.Side.below, p.side);
    try t.expect(p.fits);
    try t.expect(p.rect.inside(b));
    try t.expect(!p.rect.intersects(c0) and !p.rect.intersects(c1) and !p.rect.intersects(row));
    try t.expectEqual(@as(f32, 115), p.rect.x); // starts at the row's left
    try t.expectEqual(@as(f32, 336), p.rect.y);
    // Room to the right of the parent: the cascade continues there.
    in.bounds = .{ .x = 4, .y = 4, .w = 592, .h = 592 };
    const q = ts.place(in);
    try t.expectEqual(ts.Side.right, q.side);
    try t.expectEqual(@as(u8, 0), q.tier);
    try t.expectEqual(@as(f32, 216), q.rect.x);
    // A parent that went left continues left, when there is room.
    var left = in;
    left.parent_side = .left;
    left.anchor = .{ .x = 300, .y = 260, .w = 100, .h = 70 };
    left.align_to = .{ .x = 305, .y = 284, .w = 90, .h = 16 };
    left.keep_clear = left.align_to;
    var avoid2 = [_]Rect{ .{ .x = 410, .y = 260, .w = 100, .h = 70 }, left.anchor };
    left.avoid = &avoid2;
    const l = ts.place(left);
    try t.expectEqual(ts.Side.left, l.side);
    try t.expectEqual(@as(f32, 194), l.rect.x);
    // The other horizontal side of the parent before the union: the left side is free when the cascade is blocked.
    var blocked = in;
    blocked.bounds = .{ .x = 4, .y = 4, .w = 232, .h = 592 };
    blocked.anchor = .{ .x = 130, .y = 260, .w = 100, .h = 70 };
    blocked.align_to = .{ .x = 135, .y = 284, .w = 90, .h = 16 };
    blocked.keep_clear = blocked.align_to;
    var avoid3 = [_]Rect{blocked.anchor};
    blocked.avoid = &avoid3;
    const o = ts.place(blocked);
    try t.expectEqual(ts.Side.left, o.side);
    try t.expectEqual(@as(u8, 1), o.tier);
}

test "placement: with every candidate covering something, the least cover wins and the row stays free" {
    const b: Rect = .{ .x = 0, .y = 0, .w = 300, .h = 200 };
    const parent: Rect = .{ .x = 100, .y = 60, .w = 100, .h = 80 };
    const row: Rect = .{ .x = 105, .y = 80, .w = 90, .h = 16 };
    // Ancestors fill both sides and the top and bottom strips are too small for a 90 high card.
    var avoid = [_]Rect{ .{ .x = 0, .y = 0, .w = 94, .h = 200 }, .{ .x = 206, .y = 0, .w = 94, .h = 200 }, parent };
    const p = ts.place(.{ .anchor = parent, .w = 100, .h = 90, .bounds = b, .strategy = .right, .@"align" = .start, .align_to = row, .keep_clear = row, .avoid = &avoid });
    try t.expect(!p.rect.intersects(row));
    try t.expect(p.rect.inside(b));
    // Nothing fits in the bounds at all: clamped, `fits` false, still inside.
    const tiny = ts.place(.{ .anchor = parent, .w = 100, .h = 90, .bounds = .{ .x = 0, .y = 0, .w = 90, .h = 80 }, .strategy = .right, .@"align" = .start, .align_to = row, .keep_clear = row, .avoid = &avoid });
    try t.expect(!tiny.fits);
}

test "placement: non-finite sizes and anchors count as 0, the card must be inside on both axes, an anchor off the bounds does not break it" {
    const b: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 800 };
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const a = ts.place(.{ .anchor = .{ .x = 100, .y = 100, .w = 40, .h = 40 }, .w = nan, .h = 50, .bounds = b });
    try t.expect(a.rect.inside(b));
    const c = ts.place(.{ .anchor = .{ .x = 100, .y = 100, .w = 40, .h = 40 }, .w = 50, .h = inf, .bounds = b, .strategy = .left });
    try t.expect(c.rect.inside(b));
    const d = ts.place(.{ .anchor = .{ .x = nan, .y = inf, .w = nan, .h = 10 }, .w = 50, .h = 50, .bounds = b, .strategy = .pointer });
    try t.expect(d.rect.inside(b));
    const nested = ts.place(.{ .anchor = .{ .x = 50, .y = 50, .w = 100, .h = 70 }, .w = nan, .h = nan, .bounds = b, .strategy = .right, .@"align" = .start, .keep_clear = .{ .x = 55, .y = 70, .w = nan, .h = 16 } });
    try t.expect(nested.rect.inside(b));
    // An anchor far outside the bounds: no assert, the card ends up inside.
    for ([_]ts.Strategy{ .above, .below, .left, .right, .pointer }) |strategy| {
        const out = ts.place(.{ .anchor = .{ .x = -5000, .y = 9000, .w = 40, .h = 40 }, .w = 100, .h = 80, .bounds = b, .strategy = strategy });
        try t.expect(out.rect.inside(b));
        const far = ts.place(.{ .anchor = .{ .x = 9000, .y = -9000, .w = 40, .h = 40 }, .w = 100, .h = 80, .bounds = b, .strategy = strategy });
        try t.expect(far.rect.inside(b));
    }
    // A card wider than the bounds fits on no side (the cross axis counts too): it is clamped and says so.
    const wide = ts.place(.{ .anchor = .{ .x = 100, .y = 300, .w = 40, .h = 40 }, .w = 500, .h = 50, .bounds = b });
    try t.expect(!wide.fits);
}

test "dropSource: a waiting dwell, an armed long-press and a block for a gone source end" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    sim.s.dropSource(A.ref);
    try t.expectEqual(@as(usize, 0), sim.step(2).len); // no card opens on the dead source
    try t.expect(!sim.s.isOpen());
    sim.s.pressDown(.touch, 1, 130, 515, act);
    sim.s.dropSource(act.ref);
    try t.expectEqual(@as(usize, 0), sim.step(2).len); // and no long-press fires
    try t.expect(sim.long_press == null);
    _ = sim.s.pressUp(1, 130, 515, false);
    sim.s.pressDown(.mouse, 1, 110, 310, A);
    _ = sim.s.pressUp(1, 110, 310, false);
    try t.expect(sim.s.blocked != null);
    sim.s.dropSource(A.ref);
    try t.expect(sim.s.blocked == null);
    // Another source's wait is untouched.
    _ = sim.hover(210, 310, B);
    sim.s.dropSource(A.ref);
    try expectOpen(sim.step(0.6), 0, false);
}

test "retarget: the open card swaps to the source's new subject in place; a dwell follows it" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    var changed = A;
    changed.subject = item(2);
    sim.s.retarget(changed);
    try expectOpen(sim.pump(), 0, true);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
    // The same subject, or another source, changes nothing.
    sim.s.retarget(changed);
    try t.expectEqual(@as(usize, 0), sim.pump().len);
    var other = B;
    other.subject = item(3);
    sim.s.retarget(other);
    try t.expectEqual(@as(usize, 0), sim.pump().len);
    // A waiting dwell opens the new subject.
    sim.s.closeAll();
    _ = sim.pump();
    _ = sim.hover(110, 310, A);
    sim.s.retarget(changed);
    try expectOpen(sim.step(0.6), 0, false);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
}

test "hover: the caller's hit on the open source keeps the card even when the pointer is off its rect (hit padding)" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    // 12 px left of the source: not on it, not on the card, not in the corridor; the hit test still says A.
    _ = sim.hover(88, 320, A);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
    try t.expect(sim.s.isOpen());
    // Without that hit it is gone after the grace period.
    _ = sim.hover(88, 320, null);
    try expectClose(sim.step(0.3), &.{0});
}

test "a hold-to-peek source (CloseRule.release) arms its long-press without an action" {
    var sim: Sim = .{};
    sim.init();
    var peek = A;
    peek.close = .release;
    sim.s.pressDown(.touch, 1, 110, 310, peek);
    _ = sim.pump();
    const ev = sim.step(0.6);
    try t.expectEqual(@as(usize, 2), ev.len);
    try t.expectEqual(@as(u8, 0), ev[0].open.card);
    try t.expectEqual(@as(?u32, 1), sim.long_press);
    try t.expect(sim.s.pressUp(1, 110, 310, false)); // the long-press fired: no click
    try expectClose(sim.pump(), &.{0}); // and the release closes the card
    // A plain info source with the default rule is not armed.
    sim.long_press = null;
    sim.s.pressDown(.touch, 1, 110, 310, A);
    _ = sim.step(2);
    try t.expect(sim.long_press == null);
    _ = sim.s.pressUp(1, 110, 310, false);
}

test "a mouse click on a card does not pin it; a touch tap does" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    _ = sim.step(0.6);
    const mid = sim.cardCenter(0);
    sim.s.pressDown(.mouse, 1, mid[0], mid[1], null);
    _ = sim.s.pressUp(1, mid[0], mid[1], false);
    try t.expect(!sim.s.cards[0].pinned);
    sim.s.pin(0, true); // the explicit way
    try t.expect(sim.s.cards[0].pinned);
    sim.s.closeAll();
    _ = sim.pump();
    sim.tap(110, 310, A);
    const m2 = sim.cardCenter(0);
    sim.tap(m2[0], m2[1], null);
    try t.expect(sim.s.cards[0].pinned);
}

test "step ignores a zero, negative or NaN dt" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(110, 310, A);
    try t.expectEqual(@as(usize, 0), sim.step(0).len);
    try t.expectEqual(@as(usize, 0), sim.step(-5).len);
    try t.expectEqual(@as(usize, 0), sim.step(std.math.nan(f32)).len);
    try t.expectEqual(@as(f32, 0), sim.s.pending.?.t);
    try expectOpen(sim.step(0.6), 0, false);
}

test "retarget: an armed long-press follows the source's new subject" {
    var sim: Sim = .{};
    sim.init();
    sim.s.pressDown(.touch, 1, 130, 515, act);
    var changed = act;
    changed.subject = item(7);
    sim.s.retarget(changed);
    _ = sim.step(0.6);
    try t.expectEqual(@as(?u32, 1), sim.long_press);
    try t.expect(sim.s.cards[0].subject.eql(item(7)));
}

test "placement: the hysteresis slack applies on the candidate's main axis only" {
    const b: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 800 };
    // The row is flush with the top of the bounds: the cascade candidate's y is at the edge (cross axis for a side
    // candidate), which the slack must not count against it.
    const parent: Rect = .{ .x = 150, .y = 0, .w = 100, .h = 70 };
    const row: Rect = .{ .x = 155, .y = 0, .w = 90, .h = 16 };
    var avoid = [_]Rect{parent};
    const p = ts.place(.{ .anchor = parent, .w = 100, .h = 70, .bounds = b, .strategy = .right, .@"align" = .start, .align_to = row, .keep_clear = row, .avoid = &avoid, .parent_side = .right, .last_tier = 1, .hysteresis = 12 });
    try t.expectEqual(@as(u8, 0), p.tier);
}

// ── links of one text node (GKIT-115.14) ─────────────────────────────────────────────────────

const link1: Source = .{ .ref = 9, .link = 1, .subject = item(1), .rect = .{ .x = 10, .y = 300, .w = 40, .h = 24 }, .strategy = .above };
const link2: Source = .{ .ref = 9, .link = 2, .subject = item(2), .rect = .{ .x = 60, .y = 300, .w = 50, .h = 24 }, .strategy = .above };

test "two links of one node are two sources: the card swaps in place, a press blocks only its own link" {
    var sim: Sim = .{};
    sim.init();
    _ = sim.hover(20, 310, link1);
    try expectOpen(sim.step(0.6), 0, false);
    // The other link of the same node swaps after the swap dwell, in place.
    _ = sim.hover(70, 310, link2);
    try t.expectEqual(@as(usize, 0), sim.step(0.1).len);
    try expectOpen(sim.step(0.05), 0, true);
    try t.expect(sim.s.cards[0].subject.eql(item(2)));
    try t.expect(sim.s.cards[0].source.same(link2) and !sim.s.cards[0].source.same(link1));
    // Pressing link 2 blocks link 2 only.
    sim.s.pressDown(.mouse, 1, 70, 310, link2);
    _ = sim.pump();
    _ = sim.s.pressUp(1, 70, 310, false);
    _ = sim.hover(70, 310, link2);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    _ = sim.hover(20, 310, link1);
    try expectOpen(sim.step(0.6), 0, false);
    // A dropped node ends every link of it.
    sim.s.closeAll();
    _ = sim.pump();
    _ = sim.hover(70, 310, link2);
    sim.s.dropSource(9);
    try t.expectEqual(@as(usize, 0), sim.step(2).len);
}

test "addLink: the resolver's rules for a link written in a card's own text" {
    var sim: Sim = .{};
    sim.init();
    sim.s.open(A, .mouse); // item 1 with the listed links 10 and 11
    _ = sim.pump();
    try t.expectEqual(@as(?u8, 0), sim.s.addLink(0, item(10))); // listed already: its index
    try t.expectEqual(@as(?u8, 2), sim.s.addLink(0, item(12)));
    try t.expectEqual(@as(?u8, 2), sim.s.addLink(0, item(12))); // not twice
    try t.expectEqual(@as(?u8, null), sim.s.addLink(0, item(1))); // the card itself
    try t.expectEqual(@as(?u8, null), sim.s.addLink(1, item(12))); // no such card
    try t.expectEqual(@as(usize, 3), sim.s.cards[0].linkSlice().len);
    // The session depth limit: a first card with a max depth of 1 has no links.
    sim.s.cfg.max_depth = 1;
    try t.expectEqual(@as(?u8, null), sim.s.addLink(0, item(13)));
    sim.s.cfg.max_depth = 3;
    // The card holds at most `max_links`.
    var id: u32 = 100;
    while (sim.s.addLink(0, item(id)) != null) id += 1;
    try t.expectEqual(@as(u8, ts.max_links), sim.s.cards[0].link_len);
}

test "addLink: an ancestor is refused deeper down, and a kind's own depth limit" {
    var sim: Sim = .{};
    sim.init();
    sim.s.open(A, .mouse); // item 1
    _ = sim.pump();
    try t.expect(sim.s.drill(0, 0)); // item 10
    _ = sim.pump();
    try t.expectEqual(@as(u8, 2), sim.s.len);
    try t.expectEqual(@as(?u8, null), sim.s.addLink(1, item(1))); // the root card
    try t.expectEqual(@as(?u8, null), sim.s.addLink(1, item(10))); // the card itself
    try t.expect(sim.s.addLink(1, item(13)) != null);
    // A kind that may not go deeper than two cards: a third one for it is refused, a second one is not.
    sim.s.resolver.limits = &.{.{ .kind = item(14).kind, .max_depth = 2 }};
    try t.expectEqual(@as(?u8, null), sim.s.addLink(1, item(14)));
    try t.expect(sim.s.addLink(0, item(14)) != null);
}

test "a link with several boxes answers on each, and a nested card hangs from the box that was pointed at" {
    var sim: Sim = .{};
    sim.init();
    sim.s.open(A, .mouse);
    _ = sim.pump();
    const r = sim.s.cards[0].rect;
    const first: Rect = .{ .x = r.x + 4, .y = r.y + 4, .w = 40, .h = 10 };
    const second: Rect = .{ .x = r.x + 4, .y = r.y + 30, .w = 20, .h = 10 };
    sim.s.setLinkRects(0, 0, &.{ first, second });
    try t.expectEqual(@as(?Rect, second), sim.s.linkPart(0, 0, 1));
    try t.expectEqual(@as(?Rect, first), sim.s.linkPart(0, 0, 0));
    try t.expectEqual(@as(?Rect, first), sim.s.linkPart(0, 0, 9)); // out of range: the first
    try t.expectEqual(@as(?Rect, null), sim.s.linkPart(0, 7, 0)); // no boxes
    // The gap between the boxes is no link, even inside their bounding box.
    sim.s.hover(r.x + 10, r.y + 20, null);
    try t.expectEqual(@as(usize, 0), sim.step(1).len);
    sim.s.hover(r.x + 10, r.y + 34, null);
    _ = sim.step(1);
    try t.expectEqual(@as(u8, 2), sim.s.len);
    try t.expectEqual(second, sim.s.cards[1].source.rect);
    try t.expectEqual(@as(u8, 1), sim.s.cards[1].source.part);
}
