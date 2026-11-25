//! State transitions: bake, binary v7 and the runtime tween.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree = @import("tree.zig");
const layout = @import("layout.zig");
const emit = @import("emit.zig");
const bake = @import("bake.zig");
const zon = @import("zon.zig");
const host = @import("host.zig");

const testing = std.testing;
const a = testing.allocator;
const view: tree.Tree.View = .{ .reference = .{ 200, 200 }, .pixels = .{ 200, 200 } };
const textures: []const uib.Texture = &.{.{ .path = "art.png", .width = 30, .height = 20 }};

fn document(name: []const u8, kind: schema.Kind, root: u32, states: []const schema.Category) uib.Document {
    return .{ .name = name, .kind = kind, .canvas = view.reference, .base = null, .root = root, .exposes = &.{}, .states = states, .behaviors = &.{} };
}

fn box(comptime path: []const u8, prop: schema.Property, value: schema.Value) schema.Patch {
    return .{ .node = path, .prop = prop, .value = value };
}

const look = [_]schema.Category{.{ .name = "look", .transition = .{ .duration_ms = 1000 }, .states = &.{
    .{ .name = "away", .set = &.{
        box("Box", .x, .{ .number = 100 }),
        box("Box", .alpha, .{ .byte = 100 }),
        box("Box", .tint, .{ .string = "#FF8000" }),
        box("Box", .anchor, .{ .anchor = .center }),
    } },
    .{ .name = "home", .set = &.{
        box("Box", .x, .{ .number = 0 }),
        box("Box", .alpha, .{ .byte = 255 }),
        box("Box", .tint, .{ .string = "#000000" }),
        box("Box", .anchor, .{ .anchor = .top_start }),
    } },
    .{ .name = "hide", .set = &.{box("Box", .visible, .{ .boolean = false })} },
    .{ .name = "show", .set = &.{box("Box", .visible, .{ .boolean = true })} },
    .{ .name = "snap", .transition = .{}, .set = &.{box("Box", .x, .{ .number = 7 })} },
    .{ .name = "pop", .transition = .{ .duration_ms = 1000, .ease = .out_quad, .delay_ms = 500 }, .set = &.{
        box("Box", .x, .{ .number = 100 }),
    } },
} }};

const sizing = [_]schema.Category{.{ .name = "size", .transition = .{ .duration_ms = 1000 }, .states = &.{
    .{ .name = "fill", .set = &.{box("Box", .w, .{ .size = .fill })} },
    .{ .name = "percent", .set = &.{box("Box", .w, .{ .size = .{ .percent = 50 } })} },
    .{ .name = "px", .set = &.{box("Box", .w, .{ .size = .{ .px = 20 } })} },
} }};

/// Each model keeps its document in its own slot, because a model borrows its documents.
var documents: [16]uib.Document = undefined;
var documents_used: usize = 0;

fn boxModel(states: []const schema.Category) uib.Model {
    documents[documents_used % documents.len] = document("Screen", .screen, 0, states);
    documents_used += 1;
    return .{
        .documents = documents[(documents_used - 1) % documents.len ..][0..1],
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
}

fn tint(t: *const tree.Tree, id: tree.Id) []const u8 {
    return t.nodes[id].p.sprite.?.tint;
}

test "a transition blends from the on-screen value, retargets, delays, holds visibility off and finishes" {
    var t = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer t.deinit();
    const id = t.find("Box").?;
    const p = &t.nodes[id].p;

    try t.setState(0, "look", "away");
    try testing.expectEqual(schema.Anchor.center, p.anchor);
    try testing.expectEqual(@as(f32, 0), p.offset[0]);
    try testing.expect(t.transitioning(null) and t.transitioning(id));

    var step = t.stepTransitions(0.5);
    try testing.expectEqual(@as(usize, 3), step.running);
    try testing.expectEqual(@as(f32, 50), p.offset[0]);
    try testing.expectEqual(@as(u8, 178), p.alpha);
    try testing.expectEqualStrings("#804000", tint(&t, id));

    // Retarget halfway: the new tween starts from what is on screen.
    try t.setState(0, "look", "home");
    step = t.stepTransitions(0.5);
    try testing.expectEqual(@as(f32, 25), p.offset[0]);
    try testing.expectEqual(@as(u8, 217), p.alpha);
    try testing.expectEqualStrings("#402000", tint(&t, id));
    step = t.stepTransitions(0.5);
    try testing.expectEqual(@as(usize, 3), step.finished);
    try testing.expectEqual(@as(usize, 0), step.running);
    try testing.expectEqual(@as(f32, 0), p.offset[0]);
    try testing.expectEqual(@as(u8, 255), p.alpha);
    try testing.expectEqualStrings("#000000", tint(&t, id));
    try testing.expect(!t.transitioning(null));

    // The state's own easing and delay replace the category default.
    try t.setState(0, "look", "pop");
    _ = t.stepTransitions(0.4);
    try testing.expectEqual(@as(f32, 0), p.offset[0]);
    _ = t.stepTransitions(0.6);
    try testing.expectApproxEqAbs(@as(f32, 75), p.offset[0], 1e-3);
    _ = t.stepTransitions(10);
    try testing.expectEqual(@as(f32, 100), p.offset[0]);

    // A zero-duration state is instant even though its category declares a transition.
    try t.setState(0, "look", "snap");
    try testing.expectEqual(@as(f32, 7), p.offset[0]);
    try testing.expect(!t.transitioning(null));

    // Visibility turning off waits for the end; turning on is immediate.
    try t.setState(0, "look", "hide");
    _ = t.stepTransitions(0.5);
    try testing.expect(p.visible);
    step = t.stepTransitions(0.5);
    try testing.expect(!p.visible);
    try testing.expectEqual(@as(usize, 1), step.finished);
    try t.setState(0, "look", "show");
    try testing.expect(p.visible and !t.transitioning(null));

    // Selecting a state again before a step cancels the pending tween instead of leaving it running.
    try t.setState(0, "look", "home");
    _ = t.stepTransitions(10);
    try testing.expectEqual(@as(f32, 0), p.offset[0]);
    try t.setState(0, "look", "away");
    try t.setState(0, "look", "home");
    try testing.expectEqual(@as(usize, 0), t.tween_len);

    // finish snaps every tween to its target.
    try t.setState(0, "look", "away");
    _ = t.stepTransitions(0.25);
    _ = t.finishTransitions(null);
    try testing.expect(!t.transitioning(null));
    try testing.expectEqual(@as(f32, 100), p.offset[0]);
    try testing.expectEqual(@as(u8, 100), p.alpha);
    try testing.expectEqualStrings("#FF8000", tint(&t, id));

    // A direct write replaces the running tween of that property.
    try t.setState(0, "look", "home");
    try t.set(id, .x, 40);
    _ = t.stepTransitions(1);
    try testing.expectEqual(@as(f32, 40), p.offset[0]);
    try testing.expectEqual(@as(u8, 255), p.alpha);
}

test "steps are deterministic for one dt sequence" {
    var first = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer first.deinit();
    var second = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer second.deinit();
    for ([_]*tree.Tree{ &first, &second }) |t| try t.setState(0, "look", "away");
    for ([_]f32{ 0.016, 0.033, 0.1, 0.016, 0.25 }) |dt| {
        _ = first.stepTransitions(dt);
        _ = second.stepTransitions(dt);
        try testing.expect(schema.equal(first.nodes[1].p, second.nodes[1].p));
    }
}

test "a full slot table applies the remaining properties instantly" {
    const patch = [_]schema.Patch{
        box("Box", .w, .{ .size = .{ .px = 20 } }),
        box("Box", .h, .{ .size = .{ .px = 20 } }),
        box("Box", .min_w, .{ .limit = 2 }),
        box("Box", .min_h, .{ .limit = 2 }),
        box("Box", .max_w, .{ .limit = 200 }),
        box("Box", .max_h, .{ .limit = 200 }),
        box("Box", .x, .{ .number = 5 }),
        box("Box", .y, .{ .number = 5 }),
        box("Box", .pivot, .{ .pair = .{ 0.5, 0.5 } }),
        box("Box", .padding, .{ .pair = .{ 2, 2 } }),
        box("Box", .alpha, .{ .byte = 10 }),
        box("Box", .border, .{ .number = 2 }),
        box("Box", .tint, .{ .string = "#FFFFFF" }),
        box("Box", .border_scale, .{ .number = 2 }),
        box("Box", .x_percent, .{ .limit = 20 }),
        box("Box", .y_percent, .{ .limit = 20 }),
        box("Box", .rotation, .{ .number = 30 }),
    };
    const states = [_]schema.Category{.{ .name = "all", .transition = .{ .duration_ms = 100 }, .states = &.{.{ .name = "go", .set = &patch }} }};
    const model: uib.Model = .{
        .documents = &.{document("Screen", .screen, 0, &states)},
        .textures = textures,
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Box",
                .size = .{ .w = .{ .px = 10 }, .h = .{ .px = 10 } },
                .min = .{ .w = 1, .h = 1 },
                .max = .{ .w = 100, .h = 100 },
                .x_percent = 10,
                .y_percent = 10,
                .nine = .{ .tex = "art.png", .border = 1, .tint = "#000000" },
            } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 16), t.tweens.len);
    try t.setState(0, "all", "go");
    try testing.expectEqual(@as(usize, 16), t.tween_len);
    // Rotation sorts last among the numeric properties, so it is the one that found the table full.
    try testing.expectEqual(@as(f32, 30), t.nodes[1].p.rotation);
    _ = t.stepTransitions(1);
    try testing.expectEqual(@as(usize, 0), t.tween_len);
    try testing.expectEqual(@as(u8, 10), t.nodes[1].p.alpha);
}

test "a model without transitions allocates no slots" {
    var states = look;
    states[0].transition = null;
    states[0].states = &.{.{ .name = "away", .set = look[0].states[0].set }};
    var t = try tree.Tree.init(a, boxModel(&states), "Screen", null);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.tweens.len);
    try t.setState(0, "look", "away");
    try testing.expectEqual(@as(f32, 100), t.nodes[1].p.offset[0]);
}

test "warm steps allocate nothing and match direct writes on the paint path" {
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), boxModel(&look), "Screen", null);
    defer t.deinit();
    var cache = emit.Cache.init(counter.allocator());
    defer cache.deinit();
    const id = t.find("Box").?;
    _ = try layout.ensure(&t, view);
    _ = try cache.get(&t);
    // One round trip warms the display list's patch storage and the tint buffer.
    for ([_][]const u8{ "away", "home" }) |state| {
        try t.setState(0, "look", state);
        while (t.transitioning(null)) {
            _ = t.stepTransitions(0.25);
            _ = try layout.ensure(&t, view);
            _ = try cache.get(&t);
        }
    }
    try t.setState(0, "look", "away");
    const selected = counter.allocations;
    var frames: usize = 0;
    while (t.transitioning(null)) : (frames += 1) {
        _ = t.stepTransitions(0.0625);
        _ = try layout.ensure(&t, view);
        _ = try cache.get(&t);
    }
    try testing.expectEqual(@as(usize, 16), frames);
    try testing.expectEqual(selected, counter.allocations);
    try testing.expectEqual(@as(f32, 100), t.nodes[id].p.offset[0]);

    // An alpha-only tween is a paint change: no relayout, and the same commands as a direct write.
    var direct = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer direct.deinit();
    var twin: emit.Cache = .init(a);
    defer twin.deinit();
    var other: emit.Cache = .init(a);
    defer other.deinit();
    var tweened = try tree.Tree.init(a, boxModel(&[_]schema.Category{.{ .name = "look", .transition = .{ .duration_ms = 1000 }, .states = &.{
        .{ .name = "dim", .set = &.{box("Box", .alpha, .{ .byte = 100 })} },
    } }}), "Screen", null);
    defer tweened.deinit();
    _ = try layout.ensure(&tweened, view);
    _ = try other.get(&tweened);
    _ = try layout.ensure(&direct, view);
    _ = try twin.get(&direct);
    try tweened.setState(0, "look", "dim");
    _ = tweened.stepTransitions(0.5);
    try direct.set(direct.find("Box").?, .alpha, 178);
    try testing.expect(!try layout.ensure(&tweened, view));
    try testing.expect(!try layout.ensure(&direct, view));
    const lhs = (try other.get(&tweened)).list.commands;
    const rhs = (try twin.get(&direct)).list.commands;
    try testing.expectEqualDeep(rhs, lhs);
}

test "removing an item drops its tweens" {
    const chip_states = [_]schema.Category{.{ .name = "look", .transition = .{ .duration_ms = 100 }, .states = &.{
        .{ .name = "away", .set = &.{box("Box", .x, .{ .number = 10 })} },
    } }};
    const model: uib.Model = .{
        .documents = &.{ document("Chip", .component, 0, &chip_states), document("Screen", .screen, 2, &.{}) },
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Box", .size = .{ .w = .{ .px = 4 }, .h = .{ .px = 4 } } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const item = try t.addItem(0, "Chip");
    try t.setState(item, "look", "away");
    try testing.expect(t.transitioning(item) and t.transitioning(null));
    try t.removeItem(item);
    try testing.expect(!t.transitioning(null));
    try testing.expectEqual(@as(usize, 0), t.tween_len);
}

test "the host steps, queries and finishes a screen" {
    const bytes = try uib.write(a, boxModel(&look));
    defer a.free(bytes);
    var project = try host.Project.load(a, bytes);
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 200, 200 } });
    defer screen.deinit();
    const id = screen.runtime.find("Box").?;
    try screen.node(0).setState("look", "away");
    try testing.expect(screen.transitioning(null) and screen.node(0).transitioning());
    const half = screen.step(0.5);
    try testing.expectEqual(@as(usize, 3), half.running);
    try testing.expectEqual(@as(f32, 50), screen.runtime.nodes[id].p.offset[0]);
    screen.node(0).finishTransitions();
    try testing.expect(!screen.transitioning(null));
    try testing.expectEqual(@as(f32, 100), screen.runtime.nodes[id].p.offset[0]);
    const end = screen.step(0.5);
    try testing.expectEqual(@as(usize, 0), end.running + end.finished);
}

test "binary v7 round trips transitions, v6 and older blobs still load, and bad eases are rejected" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bytes = try uib.write(a, boxModel(&look));
    defer a.free(bytes);
    try testing.expectEqual(uib.transition_version, std.mem.readInt(u16, bytes[4..6], .little));
    const model = try uib.read(a, arena.allocator(), bytes);
    const category = model.documents[0].states[0];
    try testing.expect(schema.equal(category.transition, @as(?schema.Transition, .{ .duration_ms = 1000 })));
    try testing.expect(category.states[0].transition == null);
    try testing.expect(schema.equal(category.states[5].transition, @as(?schema.Transition, .{ .duration_ms = 1000, .ease = .out_quad, .delay_ms = 500 })));

    // No transition declared: the lowest version that fits, as before. A dynamic paint hint needs v6.
    var plain = look;
    plain[0].transition = null;
    plain[0].states = &.{};
    const old = try uib.write(a, boxModel(&plain));
    defer a.free(old);
    try testing.expectEqual(@as(u16, 4), std.mem.readInt(u16, old[4..6], .little));
    _ = try uib.read(a, arena.allocator(), old);
    var dynamic = boxModel(&plain);
    dynamic.nodes = &.{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Box", .dynamic = .{ .transform = true } } },
    };
    const v6 = try uib.write(a, dynamic);
    defer a.free(v6);
    try testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, v6[4..6], .little));
    try testing.expect((try uib.read(a, arena.allocator(), v6)).nodes[1].local.dynamic.transform);

    for ([_]schema.Transition{
        .{ .duration_ms = 10, .ease = @fromBackingInt(@intCast(99)) },
        .{ .duration_ms = 10, .ease = .unset },
        .{ .duration_ms = 10, .ease = .custom_curve },
        .{ .duration_ms = -1 },
        .{ .duration_ms = 10, .delay_ms = std.math.inf(f32) },
    }) |bad| {
        var states = look;
        states[0].transition = bad;
        const blob = try uib.write(a, boxModel(&states));
        defer a.free(blob);
        try testing.expectError(error.BadUiBinary, uib.read(a, arena.allocator(), blob));
    }
}

fn bakeSource(diag: *zon.Diagnostics, source: []const u8) !uib.Model {
    const zero = try a.dupeSentinel(u8, source, 0);
    defer a.free(zero);
    const parsed = try zon.parse(a, "T.ui.zon", zero, diag);
    return bake.build(a, diag, testing.io, std.Io.Dir.cwd(), &.{.{ .path = "T.ui.zon", .document = parsed }}, .{});
}

test "the baker moves valid transitions onto categories and states" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    errdefer for (diag.messages.items) |message| std.debug.print("{s}\n", .{message});
    const model = try bakeSource(&diag,
        \\.{
        \\    .kind = .screen, .name = "T", .root = .{ .name = "Root" },
        \\    .states = .{
        \\        .look = .{ .on = .{ .{ "", .alpha, 10 } }, .off = .{} },
        \\        .none = .{ .idle = .{} },
        \\    },
        \\    .transitions = .{
        \\        .look = .{
        \\            .default = .{ .duration_ms = 120, .ease = .out_back, .delay_ms = 20 },
        \\            .states = .{ .off = .{} },
        \\        },
        \\        .none = .{ .default = .{ .duration_ms = 0 } },
        \\    },
        \\}
    );
    const states = model.documents[0].states;
    try testing.expect(schema.equal(states[0].transition, @as(?schema.Transition, .{ .duration_ms = 120, .ease = .out_back, .delay_ms = 20 })));
    try testing.expect(states[0].states[0].transition == null);
    try testing.expect(schema.equal(states[0].states[1].transition, @as(?schema.Transition, .{})));
    try testing.expect(states[1].transition == null);
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    const decoded = try uib.read(a, arena.allocator(), bytes);
    try testing.expect(schema.equal(decoded.documents[0].states[0], states[0]));
}

test "the baker reports bad transition declarations" {
    const head =
        \\.{ .kind = .screen, .name = "T", .root = .{ .name = "Root" },
        \\  .states = .{ .look = .{ .on = .{} } },
        \\  .transitions =
    ;
    const cases = [_]struct { body: []const u8, message: []const u8 }{
        .{ .body = head ++ " .{ .look = .{ .default = .{ .duration_ms = -5 } } } }", .message = ".transitions.look.default: expected finite non-negative" },
        .{ .body = head ++ " .{ .look = .{ .default = .{ .duration_ms = inf } } } }", .message = ".transitions.look.default: expected finite non-negative" },
        .{ .body = head ++ " .{ .look = .{ .default = .{ .duration_ms = 1, .delay_ms = nan } } } }", .message = ".transitions.look.default: expected finite non-negative" },
        .{ .body = head ++ " .{ .look = .{ .default = .{ .duration_ms = 1, .ease = .unset } } } }", .message = "named ease other than unset" },
        .{ .body = head ++ " .{ .look = .{ .default = .{ .duration_ms = 1, .ease = .custom_curve } } } }", .message = "named ease other than unset" },
        .{ .body = head ++ " .{ .look = .{ .states = .{ .on = .{ .duration_ms = -1 } } } } }", .message = ".transitions.look.states.on: expected finite non-negative" },
        .{ .body = head ++ " .{ .look = .{ .states = .{ .gone = .{ .duration_ms = 1 } } } } }", .message = "no state 'gone' in category 'look'" },
        .{ .body = head ++ " .{ .other = .{ .default = .{ .duration_ms = 1 } } } }", .message = "no state category 'other'" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
        try testing.expectError(error.BakeFailed, bakeSource(&diag, case.body));
        try testing.expectEqual(@as(usize, 1), diag.messages.items.len);
        try testing.expect(std.mem.indexOf(u8, diag.messages.items[0], case.message) != null);
        try testing.expect(std.mem.startsWith(u8, diag.messages.items[0], "T.ui.zon:"));
    }
    for ([_][]const u8{
        head ++ " .{ .look = .{ .default = .{ .duration_ms = 1, .ease = .bouncy } } } }",
        head ++ " .{ .look = .{ .states = .{ .on = .{ .duration_ms = 1, .ease = .bouncy } } } } }",
        head ++ " .{ .look = .{ .states = .{ .on = .{ .speed = 1 } } } } }",
        head ++ " .{ .look = .{ .states = .{ .on = .{ .duration_ms = true } } } } }",
        head ++ " .{ .look = .{ .default = .{ .speed = 1 } } } }",
        head ++ " .{ .look = .{ .states = .{ .on = .{ .duration_ms = 1 }, .on = .{} } } } }",
        head ++ " .{ .look = .{}, .look = .{} } }",
    }) |source| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
        const zero = try a.dupeSentinel(u8, source, 0);
        defer a.free(zero);
        try testing.expectError(error.ParseZon, zon.parse(a, "T.ui.zon", zero, &diag));
        try testing.expect(diag.messages.items.len == 1);
    }
}

test "a state that starts no tween leaves nothing running" {
    var t = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer t.deinit();
    // Already at the target values.
    try t.setState(0, "look", "home");
    try testing.expect(!t.transitioning(0) and !t.transitioning(null));
    // An instant override, and a hold that was cancelled before it began.
    try t.setState(0, "look", "snap");
    try testing.expect(!t.transitioning(0));
    try t.setState(0, "look", "hide");
    try testing.expect(t.transitioning(0));
    try t.setState(0, "look", "show");
    try testing.expect(!t.transitioning(0));
}

test "a layout write retargets the gap tween instead of adding a second slot" {
    const states = [_]schema.Category{.{ .name = "g", .transition = .{ .duration_ms = 1000 }, .states = &.{
        .{ .name = "wide", .set = &.{box("Box", .gap, .{ .number = 20 })} },
        .{ .name = "tight", .set = &.{box("Box", .layout, .{ .layout = .{ .row = .{ .gap = 5, .align_cross = .center } } })} },
    } }};
    var model = boxModel(&states);
    model.nodes = &.{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Box", .layout = .{ .row = .{ .gap = 10 } } } },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const stack = &t.nodes[1].p.layout.row;
    try t.setState(0, "g", "wide");
    _ = t.stepTransitions(0.5);
    try testing.expectEqual(@as(f32, 15), stack.gap);
    try t.setState(0, "g", "tight");
    try testing.expectEqual(@as(usize, 1), t.tween_len);
    try testing.expectEqual(schema.Align.center, stack.align_cross);
    _ = t.stepTransitions(0.5);
    try testing.expectEqual(@as(f32, 10), stack.gap);
    _ = t.stepTransitions(0.5);
    try testing.expectEqual(@as(f32, 5), stack.gap);
    try testing.expectEqual(@as(usize, 0), t.tween_len);
}

test "a state whose tweened and snapped values would conflict applies instantly" {
    const states = [_]schema.Category{.{ .name = "m", .transition = .{ .duration_ms = 1000 }, .states = &.{
        .{ .name = "bounds", .set = &.{
            box("A", .min_w, .{ .limit = 150 }),
            box("A", .max_w, .{ .limit = 200 }),
        } },
        .{ .name = "texture", .set = &.{
            box("B", .region, .{ .region = .{ 0, 0, 10, 10 } }),
            box("B", .border, .{ .number = 2 }),
        } },
    } }};
    var model = boxModel(&states);
    model.nodes = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "A", .max = .{ .w = 100 } } },
        .{ .end = 3, .component = null, .local = .{ .name = "B", .nine = .{ .tex = "art.png", .border = 8 } } },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    // The max bound alone would tween from 100 beside a min of 150.
    try t.setState(0, "m", "bounds");
    try testing.expectEqual(@as(?f32, 150), t.nodes[1].p.min.w);
    try testing.expectEqual(@as(?f32, 200), t.nodes[1].p.max.w);
    try testing.expectEqual(@as(usize, 0), t.tween_len);
    // A border of 8 would sit beside the new 10 by 10 region.
    try t.setState(0, "m", "texture");
    try testing.expectEqual(@as(f32, 2), t.nodes[2].p.nine.?.border);
    try testing.expectEqual(@as(?[4]u32, .{ 0, 0, 10, 10 }), t.nodes[2].p.nine.?.region);
    try testing.expectEqual(@as(usize, 0), t.tween_len);
}

test "size kinds that differ snap, dt edge cases, and re-showing a held hide" {
    const states = look ++ sizing;
    var t = try tree.Tree.init(a, boxModel(&states), "Screen", null);
    defer t.deinit();
    const p = &t.nodes[1].p;
    try t.setState(0, "size", "fill");
    try testing.expect(p.size.w == .fill and !t.transitioning(null));
    try t.setState(0, "size", "px");
    try testing.expectEqual(@as(f32, 20), p.size.w.px);
    try testing.expect(!t.transitioning(null));
    try t.setState(0, "size", "percent");
    try testing.expectEqual(@as(f32, 50), p.size.w.percent);
    try testing.expect(!t.transitioning(null));

    // Zero, negative and NaN steps do nothing; infinity finishes everything.
    try t.setState(0, "look", "away");
    for ([_]f32{ 0, -1, std.math.nan(f32) }) |dt| {
        const step = t.stepTransitions(dt);
        try testing.expectEqual(@as(usize, 3), step.running);
        try testing.expectEqual(@as(usize, 0), step.finished);
        try testing.expectEqual(@as(f32, 0), p.offset[0]);
    }
    const done = t.stepTransitions(std.math.inf(f32));
    try testing.expectEqual(@as(usize, 3), done.finished);
    try testing.expectEqual(@as(usize, 0), done.running);
    try testing.expectEqual(@as(f32, 100), p.offset[0]);

    // Showing again halfway through a held hide cancels it.
    try t.setState(0, "look", "hide");
    _ = t.stepTransitions(0.5);
    try t.setState(0, "look", "show");
    try testing.expect(!t.transitioning(null));
    _ = t.stepTransitions(10);
    try testing.expect(p.visible);
}

test "a step drops tweens whose node generation moved on without removeItem" {
    const chip_states = [_]schema.Category{.{ .name = "look", .transition = .{ .duration_ms = 100 }, .states = &.{
        .{ .name = "away", .set = &.{box("Box", .x, .{ .number = 10 })} },
    } }};
    const model: uib.Model = .{
        .documents = &.{ document("Chip", .component, 0, &chip_states), document("Screen", .screen, 2, &.{}) },
        .textures = &.{},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Box", .size = .{ .w = .{ .px = 4 }, .h = .{ .px = 4 } } } },
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
        },
    };
    var t = try tree.Tree.init(a, model, "Screen", null);
    defer t.deinit();
    const item = try t.addItem(0, "Chip");
    try t.setState(item, "look", "away");
    t.nodes[t.slot(try t.itemNode(item, 1)).?].generation +%= 1;
    try testing.expect(!t.transitioning(null));
    const step = t.stepTransitions(0.05);
    try testing.expectEqual(@as(usize, 0), step.running + step.finished);
    try testing.expectEqual(@as(usize, 0), t.tween_len);
}

test "baked resets tween back to the base value" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    errdefer for (diag.messages.items) |message| std.debug.print("{s}\n", .{message});
    const model = try bakeSource(&diag,
        \\.{
        \\    .kind = .screen, .name = "T",
        \\    .root = .{ .name = "Root", .children = .{ .{ .name = "Box", .size = .{ .w = 10, .h = 10 } } } },
        \\    .states = .{ .look = .{ .A = .{ .{ "Box", .alpha, 10 } }, .B = .{ .{ "Box", .x, 5 } } } },
        \\    .transitions = .{ .look = .{ .default = .{ .duration_ms = 1000 } } },
        \\}
    );
    var t = try tree.Tree.init(a, model, "T", null);
    defer t.deinit();
    const p = &t.nodes[t.find("Box").?].p;
    try t.setState(0, "look", "A");
    _ = t.stepTransitions(10);
    try testing.expectEqual(@as(u8, 10), p.alpha);
    try t.setState(0, "look", "B");
    _ = t.stepTransitions(0.5);
    try testing.expectEqual(@as(u8, 133), p.alpha);
    try testing.expectEqual(@as(f32, 2.5), p.offset[0]);
    _ = t.stepTransitions(0.5);
    try testing.expectEqual(@as(u8, 255), p.alpha);
    try testing.expectEqual(@as(f32, 5), p.offset[0]);
}

test "line height tweens step without allocating and reserveTransitions grows the table" {
    const states = [_]schema.Category{.{ .name = "text", .transition = .{ .duration_ms = 1000 }, .states = &.{
        .{ .name = "tall", .set = &.{box("Label", .line_height, .{ .number = 2 })} },
    } }};
    var model = boxModel(&states);
    model.nodes = &.{
        .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Label", .text = .{ .style = "body" } } },
    };
    var counter = testing.FailingAllocator.init(a, .{});
    var t = try tree.Tree.init(counter.allocator(), model, "Screen", null);
    defer t.deinit();
    try t.setState(0, "text", "tall");
    const before = counter.allocations;
    for (0..4) |_| _ = t.stepTransitions(0.25);
    try testing.expectEqual(before, counter.allocations);
    try testing.expectEqual(@as(f32, 2), t.nodes[1].p.text.?.line_height);

    try testing.expectEqual(@as(usize, 16), t.tweens.len);
    try t.reserveTransitions(40);
    try testing.expectEqual(@as(usize, 40), t.tweens.len);
    try t.setState(0, "text", "tall");
}

test "seeking a transition shows the runtime's own blend at any time, back and forth, and keeps it running" {
    var t = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer t.deinit();
    var stepped = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer stepped.deinit();
    const id = t.find("Box").?;
    const p = &t.nodes[id].p;

    // `pop` has a 500 ms delay, then 1000 ms with out_quad.
    try t.setState(0, "look", "pop");
    try stepped.setState(0, "look", "pop");
    for ([_]f32{ 0, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 3 }) |at| {
        t.seekTransitions(at);
        _ = stepped.stepTransitions(@max(at, 0) - stepped.tweens[0].elapsed);
        try testing.expectEqual(stepped.nodes[id].p.offset[0], p.offset[0]);
    }
    // Back to the start: the property shows its starting value, and the tween is still running.
    t.seekTransitions(0);
    try testing.expectEqual(@as(f32, 0), p.offset[0]);
    try testing.expect(t.transitioning(null));
    t.seekTransitions(1.0);
    try testing.expectApproxEqAbs(@as(f32, 75), p.offset[0], 1e-3);
    // A step after a seek continues from the seek point.
    t.seekTransitions(0.75);
    _ = t.stepTransitions(0.5);
    var fresh = try tree.Tree.init(a, boxModel(&look), "Screen", null);
    defer fresh.deinit();
    try fresh.setState(0, "look", "pop");
    fresh.seekTransitions(1.25);
    try testing.expectEqual(fresh.nodes[id].p.offset[0], p.offset[0]);
    _ = t.finishTransitions(null);
    try testing.expectEqual(@as(f32, 100), p.offset[0]);
    try testing.expect(!t.transitioning(null));

    // A visibility turning off shows visible until the end, whichever way the scrub goes.
    try t.setState(0, "look", "hide");
    t.seekTransitions(1.0);
    try testing.expect(!p.visible);
    t.seekTransitions(0.5);
    try testing.expect(p.visible);
    t.seekTransitions(0);
    try testing.expect(p.visible);
}
