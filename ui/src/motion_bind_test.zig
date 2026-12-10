//! Motions bound to node properties: writes through the property path, and how they interact with state transitions
//! and direct writes.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const host = @import("host.zig");
const draw = @import("draw.zig");
const mb = @import("motion_bind.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };
const textures: []const uib.Texture = &.{.{ .path = "art.png", .width = 30, .height = 20 }};
const Spec = mb.motion_module.motions.Spec;
const Rgba = mb.Rgba;

fn box(comptime path: []const u8, prop: schema.Property, value: schema.Value) schema.Patch {
    return .{ .node = path, .prop = prop, .value = value };
}

const look = [_]schema.Category{.{ .name = "look", .transition = .{ .duration_ms = 1000 }, .states = &.{
    .{ .name = "away", .set = &.{
        box("Box", .x, .{ .number = 100 }),
        box("Box", .alpha, .{ .byte = 100 }),
    } },
    .{ .name = "alpha", .set = &.{box("Box", .alpha, .{ .byte = 50 })} },
    .{ .name = "home", .set = &.{
        box("Box", .x, .{ .number = 0 }),
        box("Box", .alpha, .{ .byte = 255 }),
    } },
} }};

const docs = [_]uib.Document{.{
    .name = "Screen",
    .kind = .screen,
    .canvas = view.reference,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &look,
    .behaviors = &.{},
}};

const model: uib.Model = .{
    .documents = &docs,
    .textures = textures,
    .nodes = &.{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{
            .name = "Box",
            .size = .{ .w = .{ .px = 10 }, .h = .{ .px = 10 } },
            .sprite = .{ .tex = "art.png", .tint = "#000000" },
        } },
    },
};

const Rig = struct {
    project: host.Project,
    screen: host.Screen,
    bank: mb.Motions,
    id: tree.Id,
    bytes: []align(8) u8,

    fn init(alloc: std.mem.Allocator) !*Rig {
        const r = try alloc.create(Rig);
        errdefer alloc.destroy(r);
        r.bytes = try uib.write(alloc, model);
        errdefer alloc.free(r.bytes);
        r.project = try host.Project.load(alloc, r.bytes);
        errdefer r.project.deinit();
        r.screen = try r.project.create(alloc, "Screen", .{ .pixels = .{ 200, 200 } });
        errdefer r.screen.deinit();
        try r.screen.reserveMotionBinds(8);
        r.bank = try mb.Motions.init(alloc, .{ .capacity = 16, .event_capacity = 16 });
        r.id = r.screen.runtime.find("Box").?;
        return r;
    }

    fn deinit(r: *Rig, alloc: std.mem.Allocator) void {
        // The screen cancels what is still bound to it: the bank outlives it.
        r.screen.deinit();
        r.bank.deinit(alloc);
        r.project.deinit();
        alloc.free(r.bytes);
        alloc.destroy(r);
    }

    fn node(r: *Rig) host.NodeHandle {
        return r.screen.node(r.id);
    }

    fn p(r: *Rig) *const schema.Node {
        return &r.screen.runtime.nodes[r.id].p;
    }

    /// One host frame: step the motions, apply them, step the transitions.
    fn frame(r: *Rig, dt: f32) void {
        _ = r.bank.step(dt, dt);
        _ = r.screen.applyMotions();
        _ = r.screen.step(dt);
    }
};

fn quadTint(list: draw.CommandList) ?draw.Color {
    for (list.commands) |c| switch (c) {
        .quad => |q| return q.tint,
        else => {},
    };
    return null;
}

test "a bound motion writes through the property path: layout and paint follow" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.screen.frame();
    const slide = try r.node().tweenTo(&r.bank, .{ .property = .x }, 100, .{ .duration = 1 });
    try testing.expect(r.node().motionBound(.{ .property = .x }));
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
    // x relayouts: the node reads back at its new place.
    const frame = try r.screen.frame();
    try testing.expect(frame.relayout);
    try testing.expectEqual(@as(f32, 50), (try r.screen.read(r.id)).rect.x);
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
    _ = try r.screen.frame();

    // Alpha is a paint-only change: no relayout, and the quad's colour follows. Alpha is an integer motion.
    _ = try r.node().tweenTo(&r.bank, .{ .property = .alpha }, 100, .{ .duration = 1 });
    r.frame(0.5);
    try testing.expectEqual(@as(u8, 178), r.p().alpha);
    var next = try r.screen.frame();
    try testing.expect(!next.relayout);
    try testing.expectEqual(@as(u8, 178), quadTint(next.list).?.a);

    // Tint is a colour motion, per channel.
    _ = try r.node().tweenTo(&r.bank, .{ .property = .tint }, Rgba{ .r = 200, .g = 100, .b = 0 }, .{ .duration = 1, .ease = .linear });
    r.frame(0.5);
    try testing.expectEqualStrings("#643200", r.p().sprite.?.tint);
    next = try r.screen.frame();
    try testing.expectEqual(@as(u8, 100), quadTint(next.list).?.r);

    // Finishing writes the exact end value and unbinds.
    r.frame(1);
    try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 100), r.p().alpha);
    try testing.expectEqualStrings("#C86400", r.p().sprite.?.tint);
    try testing.expect(!r.node().motionBound(.{ .property = .x }));
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    try testing.expect(!r.bank.isActive(slide));
}

test "a delay writes nothing" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.node().tweenTo(&r.bank, .{ .property = .x }, 80, .{ .duration = 1, .delay = 0.5 });
    r.frame(0.25);
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    r.frame(0.5); // 0.25 into the motion
    try testing.expectEqual(@as(f32, 20), r.p().offset[0]);
}

test "the paint transform targets drive scale, rotation and offset without a relayout" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.screen.frame();
    _ = try r.node().tweenTo(&r.bank, .scale_uniform, 2, .{ .duration = 1 });
    _ = try r.node().tweenTo(&r.bank, .paint_rotation, 90, .{ .duration = 1 });
    _ = try r.node().punch(&r.bank, .paint_offset, .{ 10, 0 }, .{ .duration = 1, .frequency = 1 });
    _ = try r.screen.frame();
    r.frame(0.5);
    const paint = r.screen.runtime.nodes[r.id].paint;
    try testing.expectEqual(@as(f32, 1.5), paint.sx);
    try testing.expectEqual(@as(f32, 1.5), paint.sy);
    try testing.expectEqual(@as(f32, 45), paint.rotation);
    try testing.expectApproxEqAbs(@as(f32, 0), paint.dx, 1e-4); // sin(pi) = 0
    try testing.expect(!(try r.screen.frame()).relayout);
    r.frame(0.25);
    try testing.expect(r.screen.runtime.nodes[r.id].paint.dx != 0);
    r.frame(5);
    try testing.expectEqual(@as(f32, 2), r.screen.runtime.nodes[r.id].paint.sx);
    try testing.expectEqual(@as(f32, 0), r.screen.runtime.nodes[r.id].paint.dx);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
}

test "starting a motion cancels the running transition on that property only, and a new motion replaces the old" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.screen.node(0).setState("look", "away");
    try testing.expectEqual(@as(usize, 2), r.screen.runtime.tween_len); // x and alpha
    const slide = try r.node().tweenTo(&r.bank, .{ .property = .x }, 10, .{ .duration = 1 });
    try testing.expectEqual(@as(usize, 1), r.screen.runtime.tween_len); // alpha is still transitioning
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 5), r.p().offset[0]); // the transition no longer writes x
    try testing.expectEqual(@as(u8, 178), r.p().alpha); // alpha keeps tweening
    // A second motion on x replaces the first: the old one is cancelled with an event.
    const second = try r.node().tweenTo(&r.bank, .{ .property = .x }, 0, .{ .duration = 1, .user = 5 });
    try testing.expect(!r.bank.isActive(slide) and r.bank.isActive(second));
    try testing.expectEqual(@as(usize, 1), r.screen.runtime.bind_len);
    const e = r.bank.pollEvent().?;
    try testing.expectEqual(mb.motion_module.motions.EventKind.cancelled, e.kind);
    try testing.expectEqual(slide, e.handle);
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 2.5), r.p().offset[0]);
    try testing.expect(r.bank.pollEvent() == null); // nothing else ended: the second motion is still running
}

test "starting a state transition, or selecting a state that writes the property, cancels the motion" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const slide = try r.node().tweenTo(&r.bank, .{ .property = .x }, 100, .{ .duration = 10, .user = 11 });
    const fade = try r.node().tweenTo(&r.bank, .{ .property = .alpha }, 0, .{ .duration = 10, .user = 12 });
    const grow = try r.node().tweenTo(&r.bank, .scale_uniform, 3, .{ .duration = 10 });
    r.frame(1);
    try testing.expectEqual(@as(f32, 10), r.p().offset[0]);
    // "alpha" writes only alpha: the fade ends, the slide and the paint scale go on.
    try r.screen.node(0).setState("look", "alpha");
    try testing.expect(!r.bank.isActive(fade) and r.bank.isActive(slide) and r.bank.isActive(grow));
    try testing.expect(!r.node().motionBound(.{ .property = .alpha }) and r.node().motionBound(.{ .property = .x }));
    var e = r.bank.pollEvent().?;
    try testing.expectEqual(mb.motion_module.motions.EventKind.cancelled, e.kind);
    try testing.expectEqual(@as(u64, 12), e.user);
    // "home" writes x too: the transition takes over x from where the motion left it.
    try r.screen.node(0).setState("look", "home");
    try testing.expect(!r.bank.isActive(slide) and r.bank.isActive(grow));
    e = r.bank.pollEvent().?;
    try testing.expectEqual(@as(u64, 11), e.user);
    r.frame(0.5);
    try testing.expectApproxEqAbs(@as(f32, 5), r.p().offset[0], 1e-3); // 10 -> 0 over a second, half way
    try testing.expect(r.screen.runtime.nodes[r.id].paint.sx > 1);
}

test "a direct set cancels the motion and the value stays; other properties are untouched" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const slide = try r.node().tweenTo(&r.bank, .{ .property = .x }, 100, .{ .duration = 1, .user = 3 });
    const fade = try r.node().tweenTo(&r.bank, .{ .property = .alpha }, 0, .{ .duration = 2 });
    r.frame(0.25);
    try r.node().set(.x, 40);
    try testing.expect(!r.bank.isActive(slide) and r.bank.isActive(fade));
    const e = r.bank.pollEvent().?;
    try testing.expectEqual(mb.motion_module.motions.EventKind.cancelled, e.kind);
    try testing.expectEqual(@as(u64, 3), e.user);
    r.frame(0.25);
    try testing.expectEqual(@as(f32, 40), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 191), r.p().alpha);
    // A paint-transform write cancels the paint motions of the node, not the property ones.
    const grow = try r.node().tweenTo(&r.bank, .scale, .{ 2, 3 }, .{ .duration = 1 });
    r.frame(0.25);
    try testing.expectEqual(@as(f32, 1.25), r.screen.runtime.nodes[r.id].paint.sx);
    try r.node().setPaintTransform(.{ .dx = 7 });
    try testing.expect(!r.bank.isActive(grow) and r.bank.isActive(fade));
    r.frame(0.25);
    try testing.expectEqual(@as(f32, 1), r.screen.runtime.nodes[r.id].paint.sx);
    try testing.expectEqual(@as(f32, 7), r.screen.runtime.nodes[r.id].paint.dx);
    // A cancel in the bank unbinds without touching the value.
    try testing.expect(r.bank.cancel(fade));
    const before = r.p().alpha;
    r.frame(0.25);
    try testing.expectEqual(before, r.p().alpha);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
}

test "bind errors: capacity, kind, property, handles" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const n = r.node();
    // x, y, rotation, alpha, tint, scale, paint rotation and paint offset fill the table of 8.
    _ = try n.tweenTo(&r.bank, .{ .property = .x }, 1, .{});
    _ = try n.tweenTo(&r.bank, .{ .property = .y }, 1, .{});
    _ = try n.tweenTo(&r.bank, .{ .property = .rotation }, 1, .{});
    _ = try n.tweenTo(&r.bank, .{ .property = .alpha }, 1, .{});
    _ = try n.tweenTo(&r.bank, .{ .property = .tint }, Rgba{ .r = 1, .g = 1, .b = 1 }, .{});
    _ = try n.tweenTo(&r.bank, .scale, .{ 1, 1 }, .{});
    _ = try n.tweenTo(&r.bank, .paint_rotation, 1, .{});
    _ = try n.tweenTo(&r.bank, .paint_offset, .{ 1, 1 }, .{});
    const used = r.bank.used();
    try testing.expectError(error.BindingCapacity, n.tweenTo(&r.bank, .{ .property = .padding }, .{ 1, 1 }, .{}));
    // The motion that could not be bound is not left running.
    try testing.expectEqual(used, r.bank.used());
    // Replacing a bound target needs no free entry.
    _ = try n.tweenTo(&r.bank, .{ .property = .x }, 2, .{});
    // Shapes must match: x takes a number, scale a pair, tint a colour.
    try testing.expectError(error.InvalidValue, n.tweenTo(&r.bank, .{ .property = .x }, .{ 1, 2 }, .{}));
    try testing.expectError(error.InvalidValue, n.tweenTo(&r.bank, .scale, 2, .{}));
    try testing.expectError(error.InvalidProperty, n.motionSource(.{ .property = .visible }));
    try testing.expectError(error.InvalidProperty, n.motionSource(.{ .property = .text }));
    try testing.expectError(error.UnknownNode, r.screen.node(9999).motionSource(.scale));
    // A stale handle, a handle of the wrong kind and a sequence cannot be bound.
    const stale = try r.bank.start(Spec.tween(f32, 0, 1, .{}));
    try testing.expect(r.bank.cancel(stale));
    try testing.expectError(error.InvalidValue, n.bindMotion(&r.bank, stale, .{ .property = .x }));
    const v2 = try r.bank.start(Spec.tween([2]f32, .{ 0, 0 }, .{ 1, 1 }, .{}));
    try testing.expectError(error.InvalidValue, n.bindMotion(&r.bank, v2, .{ .property = .x }));
    const seq = try r.bank.sequence(.{});
    try testing.expectError(error.InvalidValue, n.bindMotion(&r.bank, seq, .{ .property = .x }));
}

test "an unreserved table binds nothing" {
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var project = try host.Project.load(a, bytes);
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    defer screen.deinit();
    var bank = try mb.Motions.init(a, .{ .capacity = 4 });
    defer bank.deinit(a);
    const id = screen.runtime.find("Box").?;
    try testing.expectError(error.BindingCapacity, screen.node(id).tweenTo(&bank, .{ .property = .x }, 5, .{}));
    try testing.expectEqual(@as(u32, 0), bank.used());
}

test "items of a sequence bind to different properties and unbind when it ends" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const seq = try r.bank.sequence(.{ .user = 77 });
    const slide = try r.bank.append(seq, Spec.tween(f32, -50, 0, .{ .duration = 1, .ease = .out_quad }));
    const fade = try r.bank.join(seq, Spec.tween(i32, 0, 255, .{ .duration = 1 }));
    const pop = try r.bank.append(seq, Spec.punch(f32, 1, 0.5, .{ .duration = 0.5, .frequency = 1 }));
    try r.node().bindMotion(&r.bank, slide, .{ .property = .x });
    try r.node().bindMotion(&r.bank, fade, .{ .property = .alpha });
    try r.node().bindMotion(&r.bank, pop, .scale_uniform);
    // Items of a sequence write nothing until the sequence has run its first step.
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    r.frame(0.5);
    try testing.expectEqual(@as(f32, -12.5), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 128), r.p().alpha);
    try testing.expectEqual(@as(f32, 1), r.screen.runtime.nodes[r.id].paint.sx);
    r.frame(0.625); // 1.125: the punch is a quarter through its loop: sin(pi/2) * 0.75 left of the fade
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    try testing.expectApproxEqAbs(@as(f32, 1 + 0.5 * 0.75), r.screen.runtime.nodes[r.id].paint.sx, 1e-3);
    r.frame(1);
    try testing.expectEqual(@as(f32, 1), r.screen.runtime.nodes[r.id].paint.sx);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    const e = r.bank.pollEvent().?;
    try testing.expectEqual(@as(u64, 77), e.user);
    // A direct set cancels only the binding of an item: the rest of the sequence goes on.
    const again = try r.bank.sequence(.{});
    const move = try r.bank.append(again, Spec.tween(f32, 0, 10, .{ .duration = 1 }));
    const turn = try r.bank.join(again, Spec.tween(f32, 0, 90, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, move, .{ .property = .x });
    try r.node().bindMotion(&r.bank, turn, .{ .property = .rotation });
    try r.node().set(.x, 3);
    try testing.expect(r.bank.isActive(again));
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 3), r.p().offset[0]);
    try testing.expectEqual(@as(f32, 45), r.p().rotation);
}

test "removing an item unbinds its motions" {
    const chip_states = [_]schema.Category{};
    const chip_docs = [_]uib.Document{
        .{ .name = "Chip", .kind = .component, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &chip_states, .behaviors = &.{} },
        .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 2, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
    };
    const chip_model: uib.Model = .{
        .documents = &chip_docs,
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Box", .size = .{ .w = .{ .px = 4 }, .h = .{ .px = 4 } } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        },
    };
    var t = try tree.Tree.init(a, chip_model, "Screen", null);
    defer t.deinit();
    try t.reserveMotionBinds(4);
    var bank = try mb.Motions.init(a, .{ .capacity = 4 });
    defer bank.deinit(a);
    const item = try t.addItem(0, "Chip");
    const h = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 10 }));
    try t.bindMotion(&bank, h, item, .{ .property = .x });
    try testing.expectEqual(@as(usize, 1), t.bind_len);
    try t.removeItem(item);
    try testing.expectEqual(@as(usize, 0), t.bind_len);
    try testing.expect(!bank.isActive(h));
}

test "applying bound motions allocates nothing, tint included" {
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), model, "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    var bank = try mb.Motions.init(a, .{ .capacity = 8, .event_capacity = 8 });
    defer bank.deinit(a);
    const id = t.find("Box").?;
    try t.reserveMotionBinds(8);
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);
    // Warm round: the display list's patch storage and the tint buffer.
    for (0..2) |_| {
        const x = try bank.start(Spec.tween(f32, 0, 50, .{ .duration = 0.5 }));
        const c = try bank.start(Spec.shake(Rgba, .{ .r = 100, .g = 100, .b = 100 }, .{ .r = 40, .g = 40, .b = 40, .a = 0 }, .{ .duration = 0.5, .seed = 4 }));
        const s = try bank.start(Spec.tween(f32, 1, 2, .{ .duration = 0.5 }));
        const rot = try bank.start(Spec.tween(f32, 0, 90, .{ .duration = 0.5, .ease = .out_back }));
        try t.bindMotion(&bank, x, id, .{ .property = .x });
        try t.bindMotion(&bank, c, id, .{ .property = .tint });
        try t.bindMotion(&bank, s, id, .scale_uniform);
        try t.bindMotion(&bank, rot, id, .{ .property = .rotation });
        for (0..8) |_| {
            _ = bank.step(0.0625, 0.0625);
            _ = t.applyMotions();
            _ = try layout.ensure(&t, view);
            _ = try cache.get(&t);
        }
    }
    const before = counter.allocations;
    const resizes = counter.resize_index;
    const x = try bank.start(Spec.tween(f32, 0, 50, .{ .duration = 0.5 }));
    const c = try bank.start(Spec.shake(Rgba, .{ .r = 100, .g = 100, .b = 100 }, .{ .r = 40, .g = 40, .b = 40, .a = 0 }, .{ .duration = 0.5, .seed = 4 }));
    try t.bindMotion(&bank, x, id, .{ .property = .x });
    try t.bindMotion(&bank, c, id, .{ .property = .tint });
    for (0..8) |_| {
        _ = bank.step(0.0625, 0.0625);
        const applied = t.applyMotions();
        try testing.expect(applied.written >= 1 or applied.bound == 0);
        _ = try layout.ensure(&t, view);
        _ = try cache.get(&t);
    }
    try testing.expectEqual(before, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
    try testing.expectEqual(@as(usize, 0), t.bind_len);
}

test "the same steps give the same tree" {
    var first = try Rig.init(a);
    defer first.deinit(a);
    var second = try Rig.init(a);
    defer second.deinit(a);
    for ([_]*Rig{ first, second }) |r| {
        _ = try r.node().shake(&r.bank, .{ .property = .x }, 12, .{ .duration = 1, .seed = 9 });
        _ = try r.node().tween(&r.bank, .{ .property = .tint }, Rgba{ .r = 0, .g = 0, .b = 0 }, Rgba{ .r = 255, .g = 128, .b = 7 }, .{ .duration = 1, .loops = .{ .count = 2 }, .loop_type = .yoyo });
    }
    for ([_]f32{ 0.016, 0.033, 0.1, 0.016, 0.25, 0.7 }) |dt| {
        first.frame(dt);
        second.frame(dt);
        try testing.expect(schema.equal(first.p().*, second.p().*));
    }
}

test "punchFrom settles on the rest value even when it retriggers a running punch" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const opt: mb.Options = .{ .duration = 1, .frequency = 2 };
    _ = try r.node().punchFrom(&r.bank, .scale_uniform, 1.0, 0.5, opt);
    r.frame(0.125); // a rise: the scale is above rest
    try testing.expect(r.screen.runtime.nodes[r.id].paint.sx > 1.2);
    _ = try r.node().punchFrom(&r.bank, .scale_uniform, 1.0, 0.5, opt);
    r.frame(2);
    try testing.expectEqual(@as(f32, 1), r.screen.runtime.nodes[r.id].paint.sx);
    // A plain punch taken mid-way rests where it started.
    _ = try r.node().punch(&r.bank, .scale_uniform, 0.5, opt);
    r.frame(0.125);
    const mid = r.screen.runtime.nodes[r.id].paint.sx;
    _ = try r.node().punch(&r.bank, .scale_uniform, 0.5, opt);
    r.frame(2);
    try testing.expectEqual(mid, r.screen.runtime.nodes[r.id].paint.sx);
}

test "freeing a screen cancels the motions bound to it, endless ones included" {
    var bank = try mb.Motions.init(a, .{ .capacity = 8, .event_capacity = 8 });
    defer bank.deinit(a);
    {
        const bytes = try uib.write(a, model);
        defer a.free(bytes);
        var project = try host.Project.load(a, bytes);
        defer project.deinit();
        var screen = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
        defer screen.deinit();
        try screen.reserveMotionBinds(4);
        const node = screen.node(screen.runtime.find("Box").?);
        _ = try node.tweenTo(&bank, .scale_uniform, 2, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo, .user = 1 });
        const seq = try bank.sequence(.{ .loops = .infinite, .user = 2 });
        const item = try bank.append(seq, mb.motion_module.motions.Spec.tween(f32, 0, 5, .{ .duration = 1 }));
        try node.bindMotion(&bank, item, .{ .property = .x });
        try testing.expectEqual(@as(u32, 3), bank.used());
    }
    // Both timelines were cancelled with the screen: no slot is left, and each owner heard about it.
    try testing.expectEqual(@as(u32, 0), bank.used());
    var cancelled: u32 = 0;
    while (bank.pollEvent()) |e| {
        try testing.expectEqual(mb.motion_module.motions.EventKind.cancelled, e.kind);
        cancelled += 1;
    }
    try testing.expectEqual(@as(u32, 2), cancelled);
}

test "items of one sequence drive one target in turn: the latest reached writes" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const seq = try r.bank.sequence(.{ .user = 5 });
    const slide_in = try r.bank.append(seq, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
    const slide_out = try r.bank.insert(seq, 3, Spec.tween(f32, 100, 0, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, slide_in, .{ .property = .x });
    try r.node().bindMotion(&r.bank, slide_out, .{ .property = .x });
    try testing.expectEqual(@as(usize, 2), r.screen.runtime.bind_len);
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
    r.frame(1.5); // 2.0: the wait; the slide-in's end value stays, the slide-out is not reached
    try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
    r.frame(1.5); // 3.5
    try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
    r.frame(1); // 4.5: done; the last item's end value is the last write
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    // The same timeline stepped in one go lands on the same value.
    const r2 = try Rig.init(a);
    defer r2.deinit(a);
    const seq2 = try r2.bank.sequence(.{});
    const in2 = try r2.bank.append(seq2, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
    const out2 = try r2.bank.insert(seq2, 3, Spec.tween(f32, 100, 0, .{ .duration = 1 }));
    try r2.node().bindMotion(&r2.bank, in2, .{ .property = .x });
    try r2.node().bindMotion(&r2.bank, out2, .{ .property = .x });
    r2.frame(10);
    try testing.expectEqual(@as(f32, 0), r2.p().offset[0]);
    // A motion that is not of the sequence replaces both bindings.
    const r3 = try Rig.init(a);
    defer r3.deinit(a);
    const seq3 = try r3.bank.sequence(.{});
    const in3 = try r3.bank.append(seq3, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
    const out3 = try r3.bank.insert(seq3, 3, Spec.tween(f32, 100, 0, .{ .duration = 1 }));
    try r3.node().bindMotion(&r3.bank, in3, .{ .property = .x });
    try r3.node().bindMotion(&r3.bank, out3, .{ .property = .x });
    _ = try r3.node().tweenTo(&r3.bank, .{ .property = .x }, 7, .{ .duration = 1 });
    try testing.expectEqual(@as(usize, 1), r3.screen.runtime.bind_len);
    // A press and release on one scale: two items on one target.
    const press = try r3.bank.sequence(.{});
    const down = try r3.bank.append(press, Spec.tween(f32, 1, 0.9, .{ .duration = 0.1 }));
    const up = try r3.bank.append(press, Spec.tween(f32, 0.9, 1, .{ .duration = 0.2, .ease = .out_back }));
    try r3.node().bindMotion(&r3.bank, down, .scale_uniform);
    try r3.node().bindMotion(&r3.bank, up, .scale_uniform);
    r3.frame(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0.9), r3.screen.runtime.nodes[r3.id].paint.sx, 1e-4);
    r3.frame(1);
    try testing.expectEqual(@as(f32, 1), r3.screen.runtime.nodes[r3.id].paint.sx);
}

test "the final value is written after several steps and while the bank is full" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.node().tweenTo(&r.bank, .{ .property = .x }, 40, .{ .duration = 1 });
    // The host substeps the bank three times before applying: the motion finished in the first and would have been
    // reaped by the second.
    _ = r.bank.step(1.5, 1.5);
    _ = r.bank.step(0.1, 0.1);
    _ = r.bank.step(0.1, 0.1);
    _ = r.screen.applyMotions();
    try testing.expectEqual(@as(f32, 40), r.p().offset[0]);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    // A full bank: a start cannot take the slot of a finished motion that is still bound.
    var full = try mb.Motions.init(a, .{ .capacity = 1, .event_capacity = 4 });
    defer full.deinit(a);
    const r2 = try Rig.init(a);
    defer r2.deinit(a);
    _ = try r2.node().tweenTo(&full, .{ .property = .y }, 30, .{ .duration = 1 });
    _ = full.step(2, 2);
    try testing.expectError(error.CapacityExceeded, full.start(mb.motion_module.motions.Spec.tween(f32, 0, 1, .{})));
    _ = r2.screen.applyMotions();
    try testing.expectEqual(@as(f32, 30), r2.p().offset[1]);
    _ = full.step(0.1, 0.1);
    _ = try full.start(mb.motion_module.motions.Spec.tween(f32, 0, 1, .{}));
}

test "end values the property or the paint transform would refuse" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    // A scale that shrinks to nothing ends on the smallest scale instead of stopping a frame short.
    _ = try r.node().tweenTo(&r.bank, .scale_uniform, 0, .{ .duration = 1 });
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 0.5), r.screen.runtime.nodes[r.id].paint.sx);
    r.frame(1);
    try testing.expectEqual(@as(f32, 1e-4), r.screen.runtime.nodes[r.id].paint.sx);
    try testing.expectEqual(@as(f32, 1e-4), r.screen.runtime.nodes[r.id].paint.sy);
    _ = try r.node().tween(&r.bank, .scale, .{ 1, 1 }, .{ 0, 0 }, .{ .duration = 1 });
    r.frame(2);
    try testing.expectEqual(@as(f32, 1e-4), r.screen.runtime.nodes[r.id].paint.sx);
    // A property end value it refuses is an error at bind, and the motion is not left running.
    const before = r.bank.used();
    try testing.expectError(error.InvalidValue, r.node().tweenTo(&r.bank, .{ .property = .w }, -5, .{ .duration = 1 }));
    try testing.expectError(error.InvalidValue, r.node().tween(&r.bank, .{ .property = .w }, -5, 10, .{ .duration = 1 }));
    try testing.expectEqual(before, r.bank.used());
    try testing.expect(!r.node().motionBound(.{ .property = .w }));
    _ = try r.node().tweenTo(&r.bank, .{ .property = .w }, 20, .{ .duration = 1 });
}

test "settling bound motions for a reload: finite ones at their end, endless ones where they stand, as written values" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.node().tweenTo(&r.bank, .{ .property = .x }, 80, .{ .duration = 2 });
    _ = try r.node().tweenTo(&r.bank, .scale_uniform, 3, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo });
    r.frame(0.5);
    r.screen.runtime.settleMotions();
    try testing.expectEqual(@as(f32, 80), r.p().offset[0]);
    try testing.expectEqual(@as(f32, 2), r.screen.runtime.nodes[r.id].paint.sx);
    const x_bit = @as(u64, 1) << @backingInt(schema.Property.x);
    try testing.expect(r.screen.runtime.nodes[r.id].written & x_bit != 0);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    _ = r.bank.step(0, 0); // the completed slot goes at the next step, now that nothing holds it
    try testing.expectEqual(@as(u32, 0), r.bank.used());
}

test "growing the bind table keeps the live binds and their motions" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const h = try r.node().tweenTo(&r.bank, .{ .property = .x }, 40, .{ .duration = 1 });
    try r.screen.reserveMotionBinds(16);
    try testing.expectEqual(@as(usize, 1), r.screen.runtime.bind_len);
    try testing.expect(r.bank.isActive(h));
    r.frame(1);
    try testing.expectEqual(@as(f32, 40), r.p().offset[0]);
}

fn slideTimeline(r: *Rig, loop: mb.motion_module.motions.Options) !void {
    // Slide in over 0..1 (0 to 100), wait, slide out over 2..3 (100 to 50).
    const seq = try r.bank.sequence(loop);
    const in_ = try r.bank.append(seq, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
    const out = try r.bank.insert(seq, 2, Spec.tween(f32, 100, 50, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, in_, .{ .property = .x });
    try r.node().bindMotion(&r.bank, out, .{ .property = .x });
}

test "items of one looping sequence: the writer is the item the pass position is in, in every loop" {
    // Restart: the second pass shows the slide-in again, not the slide-out's `from`.
    {
        const r = try Rig.init(a);
        defer r.deinit(a);
        try slideTimeline(r, .{ .loops = .{ .count = 2 } });
        r.frame(2.5); // pass 0, time 2.5: the slide-out halfway
        try testing.expectEqual(@as(f32, 75), r.p().offset[0]);
        r.frame(1); // pass 1, time 0.5 (the sequence is 3 s long)
        try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
        r.frame(1); // time 1.5: the wait, the slide-in's end value
        try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
        r.frame(1); // time 2.5
        try testing.expectEqual(@as(f32, 75), r.p().offset[0]);
        r.frame(1); // done: the last item's end value
        try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
        try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    }
    // Restart, the position at the very start of pass 1 shows the first item's `from`.
    {
        const r = try Rig.init(a);
        defer r.deinit(a);
        try slideTimeline(r, .{ .loops = .{ .count = 2 } });
        r.frame(2.9);
        r.frame(0.2); // pass 1, time 0.1
        try testing.expectApproxEqAbs(@as(f32, 10), r.p().offset[0], 1e-3);
    }
    // Yoyo: the reversed pass runs the slide-out back, the wait, then the slide-in back to 0.
    {
        const r = try Rig.init(a);
        defer r.deinit(a);
        try slideTimeline(r, .{ .loops = .{ .count = 2 }, .loop_type = .yoyo });
        r.frame(3.5); // reversed pass, time 2.5
        try testing.expectApproxEqAbs(@as(f32, 75), r.p().offset[0], 1e-3);
        r.frame(1); // time 1.5: the wait
        try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
        r.frame(1); // time 0.5: the slide-in halfway back
        try testing.expectApproxEqAbs(@as(f32, 50), r.p().offset[0], 1e-3);
        r.frame(5); // done on the even pass: back at the start
        try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
        try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    }
}

test "an item's own delay counts in the writer order, not only its offset" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const seq = try r.bank.sequence(.{});
    // Both at offsets 0 and 1, but the first only begins at 1.5.
    const late = try r.bank.insert(seq, 0, Spec.tween(f32, 0, 10, .{ .duration = 1, .delay = 1.5 }));
    const early = try r.bank.insert(seq, 1, Spec.tween(f32, 50, 60, .{ .duration = 0.2 }));
    try r.node().bindMotion(&r.bank, late, .{ .property = .x });
    try r.node().bindMotion(&r.bank, early, .{ .property = .x });
    r.frame(1.1); // only the one at 1 has begun
    try testing.expectApproxEqAbs(@as(f32, 55), r.p().offset[0], 1e-3);
    r.frame(0.9); // 2.0: the delayed one began at 1.5 and starts later than 1
    try testing.expectApproxEqAbs(@as(f32, 5), r.p().offset[0], 1e-3);
}

test "a child sequence bound before it is nested keeps its holds on the outer timeline" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const outer = try r.bank.sequence(.{});
    const child = try r.bank.sequence(.{});
    const item = try r.bank.append(child, Spec.tween(f32, 0, 40, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, item, .{ .property = .x });
    try r.bank.addSequence(outer, .append, child);
    // The host steps twice before applying: the finished outer timeline must not be reaped under the binding.
    _ = r.bank.step(2, 2);
    _ = r.bank.step(0.1, 0.1);
    const applied = r.screen.applyMotions();
    try testing.expectEqual(@as(f32, 40), r.p().offset[0]);
    try testing.expectEqual(@as(usize, 0), applied.bound);
    _ = r.bank.step(0, 0);
    try testing.expectEqual(@as(u32, 0), r.bank.used());
}

test "removing the nodes bound to a sequence cancels an endless sequence with the last of them" {
    const chip_docs = [_]uib.Document{
        .{ .name = "Chip", .kind = .component, .canvas = view.reference, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
        .{ .name = "Screen", .kind = .screen, .canvas = view.reference, .base = null, .root = 2, .exposes = &.{}, .states = &.{}, .behaviors = &.{} },
    };
    const chip_model: uib.Model = .{
        .documents = &chip_docs,
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Box", .size = .{ .w = .{ .px = 4 }, .h = .{ .px = 4 } } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        },
    };
    var bank = try mb.Motions.init(a, .{ .capacity = 8, .general_capacity = 8, .event_capacity = 8 });
    defer bank.deinit(a);
    var t = try tree.Tree.init(a, chip_model, "Screen", null);
    defer t.deinit();
    try t.reserveMotionBinds(4);
    const one = try t.addItem(0, "Chip");
    const two = try t.addItem(0, "Chip");
    const seq = try bank.sequence(.{ .loops = .infinite });
    const ia = try bank.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const ib = try bank.join(seq, Spec.tween(f32, 0, 2, .{ .duration = 1 }));
    try t.bindMotion(&bank, ia, one, .{ .property = .x });
    try t.bindMotion(&bank, ib, two, .{ .property = .x });
    try t.removeItem(one);
    try testing.expect(bank.isActive(seq)); // the other node still uses it
    try t.removeItem(two);
    try testing.expectEqual(@as(usize, 0), t.bind_len);
    try testing.expect(!bank.isActive(seq));
    try testing.expectEqual(@as(u32, 0), bank.used());
    try testing.expectEqual(mb.motion_module.motions.EventKind.cancelled, bank.pollEvent().?.kind);
}

test "binding the same motion to the same target again changes nothing" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const h = try r.node().tweenTo(&r.bank, .{ .property = .x }, 40, .{ .duration = 1 });
    try r.node().bindMotion(&r.bank, h, .{ .property = .x });
    try testing.expect(r.bank.isActive(h));
    try testing.expect(r.node().motionBound(.{ .property = .x }));
    try testing.expectEqual(@as(usize, 1), r.screen.runtime.bind_len);
    r.frame(1);
    try testing.expectEqual(@as(f32, 40), r.p().offset[0]);
    // The same item twice, in a sequence: still one entry.
    const seq = try r.bank.sequence(.{});
    const item = try r.bank.append(seq, Spec.tween(f32, 0, 9, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, item, .{ .property = .y });
    try r.node().bindMotion(&r.bank, item, .{ .property = .y });
    try testing.expectEqual(@as(usize, 1), r.screen.runtime.bind_len);
}

test "freeing one of two trees that share a sequence leaves it running for the other" {
    var bank = try mb.Motions.init(a, .{ .capacity = 8, .general_capacity = 8, .event_capacity = 8 });
    defer bank.deinit(a);
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    var project = try host.Project.load(a, bytes);
    defer project.deinit();
    var first = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    var second = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    defer second.deinit();
    try first.reserveMotionBinds(2);
    try second.reserveMotionBinds(2);
    const seq = try bank.sequence(.{ .loops = .infinite });
    const ia = try bank.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const ib = try bank.join(seq, Spec.tween(f32, 0, 2, .{ .duration = 1 }));
    try first.node(first.runtime.find("Box").?).bindMotion(&bank, ia, .{ .property = .x });
    try second.node(second.runtime.find("Box").?).bindMotion(&bank, ib, .{ .property = .x });
    first.deinit();
    try testing.expect(bank.isActive(seq));
    _ = bank.step(0.5, 0.5);
    _ = second.applyMotions();
    try testing.expectEqual(@as(f32, 1), second.runtime.nodes[second.runtime.find("Box").?].p.offset[0]);
    second.unbindMotions();
    try testing.expect(!bank.isActive(seq));
}

test "items under a looping child sequence: the item in progress writes, in forward and yoyo loops" {
    inline for (.{ mb.motion_module.motions.LoopType.restart, mb.motion_module.motions.LoopType.yoyo }) |kind| {
        const r = try Rig.init(a);
        defer r.deinit(a);
        const root = try r.bank.sequence(.{});
        const child = try r.bank.sequence(.{ .loops = .{ .count = 2 }, .loop_type = kind });
        const x = try r.bank.append(child, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
        try r.bank.addSequence(root, .{ .insert = 0 }, child);
        const y = try r.bank.insert(root, 0.5, Spec.tween(f32, 500, 600, .{ .duration = 0.2 }));
        try r.node().bindMotion(&r.bank, x, .{ .property = .x });
        try r.node().bindMotion(&r.bank, y, .{ .property = .x });
        r.frame(0.6); // first pass: Y began at 0.5, X is at 60 but began earlier
        try testing.expectApproxEqAbs(@as(f32, 550), r.p().offset[0], 1e-3);
        r.frame(0.9); // 1.5: the child's second loop is in progress and began after Y
        try testing.expectApproxEqAbs(@as(f32, 50), r.p().offset[0], 1e-3);
        r.frame(0.25); // 1.75
        try testing.expectApproxEqAbs(@as(f32, if (kind == .yoyo) 25 else 75), r.p().offset[0], 1e-3);
        r.frame(1); // done
        try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);
    }
}

test "a direct set on the last bound item cancels its sequence; another bound item keeps it" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const seq = try r.bank.sequence(.{ .loops = .infinite });
    const move = try r.bank.append(seq, Spec.tween(f32, 0, 10, .{ .duration = 1 }));
    const turn = try r.bank.join(seq, Spec.tween(f32, 0, 90, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, move, .{ .property = .x });
    try r.node().bindMotion(&r.bank, turn, .{ .property = .rotation });
    try r.node().set(.x, 3);
    try testing.expect(r.bank.isActive(seq));
    try r.node().set(.rotation, 5);
    try testing.expect(!r.bank.isActive(seq));
    try testing.expectEqual(@as(u32, 0), r.bank.used());
}

const plain_docs = [_]uib.Document{.{
    .name = "Screen",
    .kind = .screen,
    .canvas = view.reference,
    .base = null,
    .root = 0,
    .exposes = &.{},
    .states = &.{},
    .behaviors = &.{},
}};

const mask_model: uib.Model = .{
    .documents = &plain_docs,
    .textures = textures,
    .nodes = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 3, .component = null, .local = .{
            .name = "Mask",
            .size = .{ .w = .{ .px = 40 }, .h = .{ .px = 40 } },
            .offset = .{ 10, 10 },
            .mask = true,
            .sprite = .{ .tex = "art.png" },
        } },
        .{ .end = 3, .component = null, .local = .{ .name = "Leaf", .size = .{ .w = .{ .px = 30 }, .h = .{ .px = 30 } }, .sprite = .{ .tex = "art.png" } } },
    },
};

test "a motion bound to a mask node moves or fades the mask: property writes patch the entry, paint targets move its slot" {
    const bytes = try uib.write(a, mask_model);
    defer a.free(bytes);
    var project = try host.Project.load(a, bytes);
    defer project.deinit();
    // The bank outlives the screen: the screen cancels what is still bound to it.
    var bank = try mb.Motions.init(a, .{ .capacity = 8, .event_capacity = 8 });
    defer bank.deinit(a);
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    defer screen.deinit();
    try screen.reserveMotionBinds(4);
    const id = screen.runtime.find("Mask").?;
    const node = screen.node(id);
    const start = try screen.collectPaint(true);
    try testing.expectEqual(@as(usize, 1), start.list.mask_table.len);
    const x0 = start.list.mask_table[0].edges[0][0];
    try testing.expectEqual(@as(f32, 1), start.list.mask_table[0].alpha);

    // x: a layout write; the entry's edges follow the mask node.
    _ = try node.tweenTo(&bank, .{ .property = .x }, 50, .{ .duration = 1 });
    _ = bank.step(0.5, 0.5);
    _ = screen.applyMotions();
    var frame = try screen.collectPaint(true);
    try testing.expectEqual(@as(f32, 30), screen.runtime.nodes[id].p.offset[0]);
    try testing.expect(frame.list.mask_table[0].edges[0][0] > x0);
    _ = bank.step(1, 1);
    _ = screen.applyMotions();

    // alpha: a paint-only write patches the entry's alpha.
    _ = try node.tweenTo(&bank, .{ .property = .alpha }, 51, .{ .duration = 1, .ease = .linear });
    _ = bank.step(0.5, 0.5);
    _ = screen.applyMotions();
    frame = try screen.collectPaint(true);
    try testing.expectApproxEqAbs(@as(f32, (255 + 51) / 2) / 255, frame.list.mask_table[0].alpha, 0.01);
    _ = bank.step(1, 1);
    _ = screen.applyMotions();

    // A paint offset moves the mask through its paint slot: after the first build, the commands and the entry's edges stay
    // and only the table's pose changes.
    _ = try node.tweenTo(&bank, .paint_offset, .{ 20, 0 }, .{ .duration = 1, .ease = .linear });
    _ = bank.step(0.25, 0.25);
    _ = screen.applyMotions();
    frame = try screen.collectPaint(true);
    const slot = frame.list.mask_table[0].slot;
    try testing.expect(slot != 0);
    const edges = frame.list.mask_table[0].edges;
    const before = frame.list.paint_table[slot].x[2];
    _ = bank.step(0.25, 0.25);
    _ = screen.applyMotions();
    frame = try screen.collectPaint(true);
    try testing.expect(!frame.changed);
    try testing.expectEqual(slot, frame.list.mask_table[0].slot);
    try testing.expectEqualSlices(f32, &edges[0], &frame.list.mask_table[0].edges[0]);
    try testing.expect(frame.list.paint_table[slot].x[2] > before);
    // The masked leaf follows the same slot, so mask and content move together.
    var leaf_slot: u16 = 0;
    for (frame.list.commands) |c| switch (c) {
        .quad => |q| if (q.mask[0] != 0) {
            leaf_slot = q.paint_slot;
        },
        else => {},
    };
    try testing.expectEqual(slot, leaf_slot);
}

test "placeFlightIcon puts the node on the flight's icon and hides it for real when it is not visible" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.screen.frame();
    const flight: mb.motion_module.RewardFlight = .{ .count = 2, .to = .{ 150, 20 } };
    const rest: [2]f32 = .{ 40, 120 };
    // Waiting: hidden, at rest.
    try r.node().placeFlightIcon(flight.icon(1, 0, rest), rest);
    try testing.expect(!r.p().visible);
    try testing.expectEqual(@as(f32, 1), r.screen.runtime.nodes[r.id].paint.sx);
    try testing.expectEqual(@as(f32, 0), r.screen.runtime.nodes[r.id].paint.dx);
    // Flying: shown, moved off its rest place and scaled, and painting costs no relayout.
    const age = flight.arrivesAt(0) - 0.05;
    const icon = flight.icon(0, age, rest);
    try testing.expect(icon.visible);
    try r.node().placeFlightIcon(icon, rest);
    _ = try r.screen.frame();
    const paint = r.screen.runtime.nodes[r.id].paint;
    try testing.expect(r.p().visible);
    try testing.expectEqual(icon.pos[0] - rest[0], paint.dx);
    try testing.expectEqual(icon.pos[1] - rest[1], paint.dy);
    try testing.expectEqual(icon.scale, paint.sx);
    try r.node().placeFlightIcon(flight.icon(0, age + 0.01, rest), rest);
    try testing.expect(!(try r.screen.frame()).relayout);
    // Landed: hidden again, back at rest.
    try r.node().placeFlightIcon(flight.icon(0, flight.duration(), rest), rest);
    try testing.expect(!r.p().visible);
    try testing.expectEqual(@as(f32, 0), r.screen.runtime.nodes[r.id].paint.dy);
}

test "reduced motion makes a state transition instant" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    try r.screen.node(0).setState("look", "away");
    try testing.expect(r.screen.transitioning(null));
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    r.screen.setReducedMotion(true);
    try r.screen.node(0).setState("look", "home");
    try testing.expect(!r.screen.transitioning(null));
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 255), r.p().alpha);
    try r.screen.node(0).setState("look", "away");
    try testing.expect(!r.screen.transitioning(null));
    try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 100), r.p().alpha);
}

test "reduced motion ends a bound motion: a finite one at its end value, an endless one back at its rest value" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    _ = try r.node().tweenTo(&r.bank, .{ .property = .rotation }, 30, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo });
    _ = try r.node().tweenTo(&r.bank, .paint_offset, .{ 40, 40 }, .{ .duration = 1, .loops = .infinite });
    _ = try r.node().tweenTo(&r.bank, .{ .property = .x }, 100, .{ .duration = 1, .delay = 5 });
    r.frame(0.5);
    try testing.expect(r.p().rotation > 0);
    r.screen.setReducedMotion(true);
    r.frame(0.01);
    try testing.expectEqual(@as(f32, 100), r.p().offset[0]);
    try testing.expectEqual(@as(f32, 0), r.p().rotation);
    try testing.expectEqual(@as(f32, 0), r.screen.runtime.nodes[r.id].paint.dx);
    try testing.expect(!r.node().motionBound(.{ .property = .x }));
    try testing.expect(!r.node().motionBound(.{ .property = .rotation }));
    try testing.expect(!r.node().motionBound(.paint_offset));
}

test "reduced motion puts back every target of one endless sequence, and of one motion bound in two trees" {
    const r = try Rig.init(a);
    defer r.deinit(a);
    const seq = try r.bank.sequence(.{ .loops = .infinite });
    const slide = try r.bank.append(seq, Spec.tween(f32, 0, 100, .{ .duration = 1 }));
    const fade = try r.bank.join(seq, Spec.tween(i32, 255, 100, .{ .duration = 1 }));
    try r.node().bindMotion(&r.bank, slide, .{ .property = .x });
    try r.node().bindMotion(&r.bank, fade, .{ .property = .alpha });
    r.frame(0.5);
    try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
    r.screen.setReducedMotion(true);
    r.frame(0.01);
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    try testing.expectEqual(@as(u8, 255), r.p().alpha);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len);

    // One endless motion in two trees: the first to end it cancels it, and the second still goes back to rest.
    const other = try Rig.init(a);
    defer other.deinit(a);
    const pulse = try r.node().tweenTo(&r.bank, .{ .property = .x }, 100, .{ .duration = 1, .loops = .infinite });
    try other.node().bindMotion(&r.bank, pulse, .{ .property = .x });
    r.screen.setReducedMotion(false);
    _ = r.bank.step(0.5, 0.5);
    _ = r.screen.applyMotions();
    _ = other.screen.applyMotions();
    try testing.expectEqual(@as(f32, 50), r.p().offset[0]);
    try testing.expectEqual(@as(f32, 50), other.p().offset[0]);
    r.screen.setReducedMotion(true);
    other.screen.setReducedMotion(true);
    _ = r.screen.applyMotions();
    _ = other.screen.applyMotions();
    try testing.expectEqual(@as(f32, 0), r.p().offset[0]);
    try testing.expectEqual(@as(f32, 0), other.p().offset[0]);
    try testing.expectEqual(@as(usize, 0), r.screen.runtime.bind_len + other.screen.runtime.bind_len);
}
