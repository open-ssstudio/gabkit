//! `PaintTransform.parent_axes`: a turned node stretches along its parent's axes, so a tilted card squashes flat
//! (docs/ui-stack.md, "Squash on the parent's axes"). The paint map about the pivot, hit testing, a clip and a bound motion driving it,
//! and which writer owns it among the paint channels.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const hit = @import("hit.zig");
const emit = @import("emit.zig");
const Paint = @import("paint.zig").Paint;
const zon = @import("zon.zig");
const bake = @import("bake.zig");
const host = @import("host.zig");
const motion_bind = @import("motion_bind.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };

fn px(w: f32, h: f32) schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

const documents = [_]uib.Document{.{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }};

fn model(list: []const uib.Node) uib.Model {
    return .{ .textures = &.{}, .documents = &documents, .nodes = list };
}

// Card: 40 x 20 at (80, 90), its centre at (100, 100). Square: 40 x 40 at (80, 80), turned 30 degrees by its authored
// rotation about its top left corner.
const nodes: []const uib.Node = &.{
    .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{ .name = "Card", .size = px(40, 20), .offset = .{ 80, 90 } } },
    .{ .end = 3, .component = null, .local = .{ .name = "Square", .size = px(40, 40), .offset = .{ 80, 80 }, .rotation = 30 } },
};

fn mapOf(t: *tree.Tree, id: tree.Id) !Paint {
    _ = try layout.ensure(t, view);
    return emit.paintGeometry(t, t.slot(id).?).map;
}

fn apply(m: Paint, v: [2]f64) [2]f64 {
    return .{ m.sx * v[0] + m.xy * v[1] + m.dx, m.yx * v[0] + m.sy * v[1] + m.dy };
}

/// The turn by `degrees` counterclockwise on screen (y down), as the paint map turns.
fn turn(degrees: f64, v: [2]f64) [2]f64 {
    const r = degrees * std.math.pi / 180;
    return .{ @cos(r) * v[0] + @sin(r) * v[1], -@sin(r) * v[0] + @cos(r) * v[1] };
}

/// Width and height of the box around the four mapped corners of `rect` (x, y, w, h).
fn extent(m: Paint, rect: [4]f64) [2]f64 {
    var lo: [2]f64 = .{ std.math.inf(f64), std.math.inf(f64) };
    var hi: [2]f64 = .{ -std.math.inf(f64), -std.math.inf(f64) };
    for ([_][2]f64{ .{ rect[0], rect[1] }, .{ rect[0] + rect[2], rect[1] }, .{ rect[0], rect[1] + rect[3] }, .{ rect[0] + rect[2], rect[1] + rect[3] } }) |c| {
        const p = apply(m, c);
        for (0..2) |i| {
            lo[i] = @min(lo[i], p[i]);
            hi[i] = @max(hi[i], p[i]);
        }
    }
    return .{ hi[0] - lo[0], hi[1] - lo[1] };
}

fn expectPoint(expected: [2]f64, actual: [2]f64) !void {
    try testing.expectApproxEqAbs(expected[0], actual[0], 1e-4);
    try testing.expectApproxEqAbs(expected[1], actual[1], 1e-4);
}

const card_rect: [4]f64 = .{ 80, 90, 40, 20 };

test "on the parent's axes a turned node squashes flat: turn, then stretch about the paint pivot" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    const card = t.publicId(1);
    const pivot: [2]f64 = .{ 100, 110 }; // the bottom centre
    try t.setPaintTransform(card, .{ .sx = 1.25, .sy = 0.5, .rotation = 30, .pivot = .{ 0.5, 1 }, .parent_axes = true });
    const m = try mapOf(&t, card);
    // Every corner: turned about the pivot, then stretched along the screen's axes about it.
    for ([_][2]f64{ .{ 80, 90 }, .{ 120, 90 }, .{ 80, 110 }, .{ 120, 110 } }) |c| {
        const r = turn(30, .{ c[0] - pivot[0], c[1] - pivot[1] });
        try expectPoint(.{ pivot[0] + 1.25 * r[0], pivot[1] + 0.5 * r[1] }, apply(m, c));
    }
    try expectPoint(pivot, apply(m, pivot));
    // The turn and the stretch shear it: the node's edges are no longer square to each other.
    try testing.expect(@abs(m.sx * m.xy + m.yx * m.sy) > 0.1);
    // Its box is the turned card's box stretched on the screen's axes.
    try t.setPaintTransform(card, .{ .rotation = 30, .pivot = .{ 0.5, 1 } });
    const turned = extent(try mapOf(&t, card), card_rect);
    try t.setPaintTransform(card, .{ .sx = 1.25, .sy = 0.5, .rotation = 30, .pivot = .{ 0.5, 1 }, .parent_axes = true });
    const squashed = extent(try mapOf(&t, card), card_rect);
    try testing.expectApproxEqAbs(1.25 * turned[0], squashed[0], 1e-4);
    try testing.expectApproxEqAbs(0.5 * turned[1], squashed[1], 1e-4);
    // On its own axes the same values stretch first and then turn, which keeps the corners square.
    try t.setPaintTransform(card, .{ .sx = 1.25, .sy = 0.5, .rotation = 30, .pivot = .{ 0.5, 1 } });
    const own = try mapOf(&t, card);
    try testing.expectApproxEqAbs(@as(f64, 0), own.sx * own.xy + own.yx * own.sy, 1e-9);
    const r = turn(30, .{ 1.25 * (80 - pivot[0]), 0.5 * (90 - pivot[1]) });
    try expectPoint(.{ pivot[0] + r[0], pivot[1] + r[1] }, apply(own, .{ 80, 90 }));
    // A node that is not turned draws the same on either axes.
    try t.setPaintTransform(card, .{ .sx = 1.25, .sy = 0.5, .pivot = .{ 0.5, 1 }, .parent_axes = true });
    const flat = try mapOf(&t, card);
    try t.setPaintTransform(card, .{ .sx = 1.25, .sy = 0.5, .pivot = .{ 0.5, 1 } });
    try testing.expect(std.meta.eql(flat, try mapOf(&t, card)));
}

test "without a paint pivot the authored turn comes first, and the stretch is about the turned centre" {
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    const square = t.publicId(2);
    try t.setPaintTransform(square, .{ .sy = 0.5, .parent_axes = true });
    const m = try mapOf(&t, square);
    const corner: [2]f64 = .{ 80, 80 }; // the authored pivot
    const c = turn(30, .{ 20, 20 });
    const centre: [2]f64 = .{ corner[0] + c[0], corner[1] + c[1] };
    try expectPoint(centre, apply(m, .{ 100, 100 }));
    for ([_][2]f64{ .{ 80, 80 }, .{ 120, 80 }, .{ 80, 120 }, .{ 120, 120 } }) |v| {
        const r = turn(30, .{ v[0] - corner[0], v[1] - corner[1] });
        const at: [2]f64 = .{ corner[0] + r[0], corner[1] + r[1] };
        try expectPoint(.{ at[0], centre[1] + 0.5 * (at[1] - centre[1]) }, apply(m, v));
    }
}

const hit_nodes: []const uib.Node = &.{
    .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{ .name = "Card", .size = px(40, 40), .offset = .{ 80, 80 } } },
};

test "hit testing follows the sheared shape" {
    var t = try tree.Tree.init(a, model(hit_nodes), "Screen", null);
    defer t.deinit();
    const card = t.publicId(1);
    // A 40 x 40 square turned 45 degrees about its centre is a diamond reaching 28.3 px each way. Squashed to half on
    // the screen's vertical it reaches 28.3 px sideways and 14.1 px up and down.
    try t.setPaintTransform(card, .{ .sy = 0.5, .rotation = 45, .pivot = .{ 0.5, 0.5 }, .parent_axes = true });
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(?tree.Id, card), hit.hitTest(&t, 125, 100, null));
    try testing.expectEqual(@as(?tree.Id, card), hit.hitTest(&t, 100, 112, null));
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 100, 116, null));
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 115, 108, null));
    // On its own axes the same values give a turned 40 x 20 rectangle, which reaches only 21.2 px sideways.
    try t.setPaintTransform(card, .{ .sy = 0.5, .rotation = 45, .pivot = .{ 0.5, 0.5 } });
    _ = try layout.ensure(&t, view);
    try testing.expectEqual(@as(?tree.Id, 0), hit.hitTest(&t, 125, 100, null));
}

const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18";

const clip_source =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 200, 200 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Card", .size = .{ .w = 40, .h = 20 }, .offset = .{ 80, 90 }, .rotation = 30 },
    \\  } },
    \\  .states = .{ .pose = .{ .down = .{ .{ "Card", .x, 80 } }, .up = .{ .{ "Card", .x, 80 } } } },
    \\  .transitions = .{ .pose = .{ .states = .{ .down = .{ .clip = "unset" } } } },
    \\  .clips = .{
    \\    .land = .{ .length = 0.4, .pivots = .{ .Card = .{ 0.5, 1 } }, .tracks = .{
    \\      .{ "Card", .parent_axes, .{.{ .to = true }} },
    \\      .{ "Card", .squash, .{
    \\        .{ .dur = 0.2, .from = 1, .to = 0.5, .ease = .linear },
    \\        .{ .at = 0.2, .dur = 0.2, .to = 1, .ease = .linear },
    \\      } },
    \\    } },
    \\    .unset = .{ .length = 0.4, .tracks = .{ .{ "Card", .parent_axes, .{.{ .at = 0.1, .to = false }} } } },
    \\  },
    \\}
;

const Clip = enum(u32) { land, unset };

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []align(8) u8,
    project: host.Project,
    s: host.Screen,
    id: tree.Id,

    fn init() !*Rig {
        const r = try a.create(Rig);
        errdefer a.destroy(r);
        r.arena = .init(a);
        errdefer r.arena.deinit();
        var diag: zon.Diagnostics = .{ .arena = r.arena.allocator() };
        const baked = bakeModel(&r.arena, clip_source, &diag) catch |err| {
            for (diag.messages.items) |msg| std.debug.print("{s}\n", .{msg});
            return err;
        };
        r.bytes = try uib.write(a, baked);
        errdefer a.free(r.bytes);
        r.project = try host.Project.load(a, r.bytes);
        errdefer r.project.deinit();
        r.s = try r.project.create(a, "Hud", .{ .pixels = .{ 200, 200 } });
        r.id = r.s.runtime.find("Card").?;
        return r;
    }

    fn deinit(r: *Rig) void {
        r.s.deinit();
        r.project.deinit();
        a.free(r.bytes);
        r.arena.deinit();
        a.destroy(r);
    }

    fn paint(r: *Rig) tree.PaintTransform {
        return r.s.runtime.nodes[r.s.runtime.slot(r.id).?].paint;
    }
};

fn bakeModel(arena: *std.heap.ArenaAllocator, text: [:0]const u8, diag: *zon.Diagnostics) !uib.Model {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sheet.png", .data = png });
    const palette = try bake.readPalette(diag, "palette.json", "{}");
    const inputs = try arena.allocator().alloc(bake.Input, 1);
    inputs[0] = .{ .path = "Hud.ui.zon", .document = try zon.parse(a, "Hud.ui.zon", text, diag) };
    return bake.build(a, diag, testing.io, tmp.dir, inputs, palette);
}

test "a clip keys parent_axes with its squash; each paint channel has its own writer" {
    const r = try Rig.init();
    defer r.deinit();
    const s = &r.s;
    const id = r.id;
    const node = &s.runtime.nodes[s.runtime.slot(id).?];

    const h = try s.play(Clip.land, .{});
    _ = s.step(0.2);
    try testing.expect(node.paint.parent_axes);
    try testing.expectApproxEqAbs(@as(f32, 0.5), node.paint.sy, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), node.paint.sx, 1e-5);
    try testing.expectEqual(@as(?[2]f32, .{ 0.5, 1 }), node.paint.pivot);
    // Squashed on the screen's axes: the card's box is half as tall as the turned card's.
    _ = try layout.ensure(&s.runtime, view);
    const squashed = extent(emit.paintGeometry(&s.runtime, s.runtime.slot(id).?).map, card_rect);
    try testing.expectApproxEqAbs(@as(f64, 0.5 * (40 * 0.5 + 20 * @cos(std.math.pi / 6.0))), squashed[1], 1e-3);

    // Code takes the scale; the clip keeps parent_axes and puts it back when stopped with restore.
    try s.node(id).setPaintChannels(.{ .scale = true }, .{});
    _ = s.step(0.1);
    try testing.expectEqual(@as(f32, 1), node.paint.sy);
    try testing.expect(node.paint.parent_axes);
    try testing.expect(s.stop(h, true));
    try testing.expect(!node.paint.parent_axes);
    try testing.expectEqual(@as(f32, 1), node.paint.sy);

    // Code takes parent_axes; the clip keeps the squash and restores only that.
    const again = try s.play(Clip.land, .{});
    _ = s.step(0.1);
    try s.node(id).setPaintChannels(.{ .parent_axes = true }, .{ .parent_axes = true });
    _ = s.step(0.05);
    try testing.expect(node.paint.sy < 1);
    try testing.expect(s.stop(again, true));
    try testing.expect(node.paint.parent_axes);
    try testing.expectEqual(@as(f32, 1), node.paint.sy);
    // A full write takes every channel.
    try s.node(id).setPaintTransform(.{});
    try testing.expect(!node.paint.parent_axes);
}

test "parent_axes restores like a property: what code set survives a stop, a restart and a state switch" {
    const r = try Rig.init();
    defer r.deinit();
    const s = &r.s;
    try s.node(r.id).setPaintChannels(.{ .parent_axes = true }, .{ .parent_axes = true });
    // The clip keys false at 0.1 s; before that it holds the value it captured.
    const h = try s.play(Clip.unset, .{});
    _ = s.step(0.05);
    try testing.expect(r.paint().parent_axes);
    _ = s.step(0.1);
    try testing.expect(!r.paint().parent_axes);
    try testing.expect(s.stop(h, true));
    try testing.expect(r.paint().parent_axes);
    // A restart puts the value back before it captures again.
    _ = try s.play(Clip.unset, .{});
    _ = s.step(0.15);
    try testing.expect(!r.paint().parent_axes);
    const again = try s.play(Clip.unset, .{});
    try testing.expect(r.paint().parent_axes);
    _ = s.step(0.15);
    try testing.expect(!r.paint().parent_axes);
    try testing.expect(s.stop(again, true));
    try testing.expect(r.paint().parent_axes);
    // A state that plays the clip, then one that does not.
    try s.node(0).setState("pose", "down");
    _ = s.step(0.15);
    try testing.expect(!r.paint().parent_axes);
    try s.node(0).setState("pose", "up");
    try testing.expect(r.paint().parent_axes);
}

test "parent_axes takes step blocks only" {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    const text =
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 200, 200 },
        \\  .root = .{ .name = "Root", .children = .{ .{ .name = "Card", .size = .{ .w = 40, .h = 20 } } } },
        \\  .clips = .{ .bad = .{ .length = 1, .tracks = .{ .{ "Card", .parent_axes, .{.{ .dur = 1, .to = true }} } } } },
        \\}
    ;
    try testing.expectError(error.BakeFailed, bakeModel(&arena, text, &diag));
    for (diag.messages.items) |msg| {
        if (std.mem.indexOf(u8, msg, ".parent_axes takes step blocks only") != null) break;
    } else return error.TestExpectedMessage;
}

test "a bound scale motion stretches along the parent's axes when the node asks for it" {
    var bank = try motion_bind.Motions.init(a, .{ .capacity = 4 });
    defer bank.deinit(a);
    var t = try tree.Tree.init(a, model(nodes), "Screen", null);
    defer t.deinit();
    try t.reserveMotionBinds(2);
    const card = t.publicId(1);
    try t.setPaintTransform(card, .{ .rotation = 30, .pivot = .{ 0.5, 1 } });
    const turned = extent(try mapOf(&t, card), card_rect);
    try t.setPaintChannels(card, .{ .parent_axes = true }, .{ .parent_axes = true });
    const Spec = motion_bind.motion_module.motions.Spec;
    const squash = try bank.start(Spec.tween([2]f32, .{ 1, 1 }, .{ 1.5, 0.5 }, .{ .duration = 2, .ease = .linear }));
    try t.bindMotion(&bank, squash, card, .scale);
    _ = bank.step(1, 1);
    _ = t.applyMotions();
    const p = t.nodes[t.slot(card).?].paint;
    try testing.expect(p.parent_axes);
    try testing.expectEqual(@as(f32, 30), p.rotation);
    const box = extent(try mapOf(&t, card), card_rect);
    try testing.expectApproxEqAbs(1.25 * turned[0], box[0], 1e-4);
    try testing.expectApproxEqAbs(0.75 * turned[1], box[1], 1e-4);
    // Writing parent_axes leaves the scale motion running; a full write cancels it.
    try t.setPaintChannels(card, .{ .parent_axes = true }, .{});
    try testing.expect(t.motionBound(card, .scale));
    try testing.expect(!t.nodes[t.slot(card).?].paint.parent_axes);
    try t.setPaintTransform(card, .{});
    try testing.expect(!t.motionBound(card, .scale));
}
