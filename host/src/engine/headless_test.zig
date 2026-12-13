//! The engine loop with no window: the default plugins stand down, the game's start and tick run, and the World hashes
//! the same for the same seed and ticks. Also the plugin lifecycle, the failure rules and what the frame hands to
//! `present`. Tests that need loop internals use `Loop` directly; the public face is `engine.headless`.
const std = @import("std");
const testing = std.testing;
const host = @import("../../root.zig");
const gpu = host.gpu;
const engine = @import("engine.zig");
const Loop = @import("loop.zig").Loop;
const app_mod = @import("app.zig");
const Frame = engine.Frame;

const Probe = struct {
    pub const config: engine.Config = .{ .title = "probe", .hz = 30 };
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        total: u64 = 0,
        steps: u32 = 0,
        log: [4]u8 = @splat(0),
    };

    var started: u32 = 0;
    var quit_seen: u32 = 0;
    var fail_at: ?u32 = null;
    var quit_at: ?u32 = null;

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.rng = ctx.rng(.probe);
        started += 1;
    }

    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        if (fail_at == world.steps) return error.Probe;
        world.total +%= world.rng.next() >> 40;
        world.steps += 1;
        if (quit_at == world.steps) engine.quit(ctx);
    }

    pub fn quit(_: *World, _: *engine.Ctx) void {
        quit_seen += 1;
    }
};

const Order = struct {
    var seen: [16]u8 = undefined;
    var n: usize = 0;
    fn push(c: u8) void {
        seen[n] = c;
        n += 1;
    }
};

const First = struct {
    pub const State = struct {};
    pub fn start(_: *State, _: *engine.Ctx) !void {
        Order.push('a');
    }
    pub fn tick(_: *State, _: *engine.Ctx) !void {
        Order.push('A');
    }
};
const Second = struct {
    pub fn start(_: *engine.Ctx) !void {
        Order.push('b');
    }
    pub fn tick(_: *engine.Ctx) !void {
        Order.push('B');
    }
};

const Ordered = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(First);
        try app.add(Second);
    }
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        Order.push('g');
        return Probe.start(world, ctx);
    }
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        Order.push('G');
        return Probe.tick(world, ctx);
    }
};

fn run(gpa: std.mem.Allocator, seed: u64, ticks: usize) !u64 {
    var h = try engine.headless(Probe, gpa, .{ .seed = seed });
    defer h.deinit();
    try h.tick(ticks);
    return h.hash();
}

test "engine headless: the same seed and ticks give the same hash, another seed differs" {
    const a = try run(testing.allocator, 7, 500);
    const b = try run(testing.allocator, 7, 500);
    const c = try run(testing.allocator, 8, 500);
    const d = try run(testing.allocator, 7, 501);
    try testing.expectEqual(a, b);
    try testing.expect(a != c);
    try testing.expect(a != d);
}

test "engine headless: default plugins run without a window and ticking does not allocate" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    Probe.quit_seen = 0;
    var h = try engine.headless(Probe, counting.allocator(), .{ .seed = 1 });
    try testing.expect(h.loop.app.count == 8);
    try h.tick(8);
    const before = counting.allocations;
    try h.tick(1000);
    try testing.expectEqual(before, counting.allocations);
    try testing.expectEqual(@as(u64, 1008), h.ticks());
    h.deinit();
    try testing.expectEqual(@as(u32, 1), Probe.quit_seen);
}

test "engine headless: plugin hooks run in the order they were added, then the game's" {
    Order.n = 0;
    var h = try engine.headless(Ordered, testing.allocator, .{});
    defer h.deinit();
    try h.tick(2);
    try testing.expectEqualStrings("abgABGABG", Order.seen[0..Order.n]);
}

test "engine headless: quit stops tick" {
    Probe.quit_at = 3;
    defer Probe.quit_at = null;
    var h = try engine.headless(Probe, testing.allocator, .{});
    defer h.deinit();
    try h.tick(10);
    try testing.expectEqual(@as(u32, 3), h.world().steps);
}

test "engine headless: a failing tick ends the run by default, or holds with state kept and resumes" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const L = Loop(Probe);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .seed = 3, .hz = 10 });
    defer loop.teardown();
    Probe.fail_at = 5;
    defer Probe.fail_at = null;
    try testing.expectError(error.Probe, loop.tickN(20));
    try testing.expectEqual(@as(u32, 5), loop.core.world.steps);
    try testing.expect(loop.app.failure == null);

    loop.app.pause_on_error = true;
    const ticks_before = loop.core.tick_count;
    try loop.tickN(20);
    try testing.expectEqual(@as(u32, 5), loop.core.world.steps);
    // The failed tick is not counted, and a held run stays where it is.
    try testing.expectEqual(ticks_before, loop.core.tick_count);
    try testing.expectEqual(ticks_before, loop.app.ticks);
    try loop.tickN(5);
    try testing.expectEqual(ticks_before, loop.core.tick_count);
    try testing.expectEqual(ticks_before, loop.app.ticks);
    try testing.expectEqualStrings("game", loop.app.failure.?.who);
    try testing.expectEqual(engine.Hook.tick, loop.app.failure.?.hook);
    try testing.expectEqualStrings("tick hook of game failed: Probe", loop.app.failureText());
    Probe.fail_at = null;
    loop.app.resumeRun();
    try loop.tickN(3);
    try testing.expectEqual(@as(u32, 8), loop.core.world.steps);
}

const Lives = struct {
    var deinits: [3]u32 = @splat(0);
    var fail_start: bool = false;

    const Only = struct {
        pub const name = "only";
        pub fn deinit(_: *engine.Ctx) void {
            deinits[0] += 1;
        }
    };
    const WithStart = struct {
        pub const name = "with-start";
        pub const State = struct { open: bool = false };
        pub fn start(s: *State, _: *engine.Ctx) !void {
            s.open = true;
        }
        pub fn deinit(s: *State, _: *engine.Ctx) void {
            if (s.open) deinits[1] += 1;
        }
    };
    const Failing = struct {
        pub const name = "failing";
        pub fn start(_: *engine.Ctx) !void {
            if (fail_start) return error.NoStart;
        }
        pub fn deinit(_: *engine.Ctx) void {
            deinits[2] += 1;
        }
    };

    pub const config = Probe.config;
    pub const World = Probe.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(Only);
        try app.add(WithStart);
        try app.add(Failing);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine headless: a plugin with only deinit is torn down, in reverse order" {
    Lives.deinits = @splat(0);
    Lives.fail_start = false;
    var h = try engine.headless(Lives, testing.allocator, .{});
    h.deinit();
    try testing.expectEqual([3]u32{ 1, 1, 1 }, Lives.deinits);
}

test "engine headless: teardown after a failed start runs the deinit of the plugins that started" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    Lives.deinits = @splat(0);
    Lives.fail_start = true;
    defer Lives.fail_start = false;
    try testing.expectError(error.NoStart, engine.headless(Lives, testing.allocator, .{}));
    try testing.expectEqual([3]u32{ 1, 1, 0 }, Lives.deinits);
}

test "engine headless: adding the defaults twice is refused" {
    var app: engine.App = undefined;
    app.init(testing.allocator);
    defer app.deinit();
    try app.add(engine.defaults);
    try testing.expectError(error.PluginAlreadyAdded, app.add(engine.defaults));
    try testing.expectEqual(@as(usize, 8), app.count);
}

/// Records what reaches `present`, and counts the hooks a held failure must and must not skip.
const Spy = struct {
    pub const name = "spy";
    pub const State = struct {
        frames: u32 = 0,
        draws: u32 = 0,
        presents: u32 = 0,
        below: usize = 0,
        above: usize = 0,
        kinds: [8]u8 = @splat(0),
        kind_count: usize = 0,
        ui_textures: usize = 0,
        ui_paints: usize = 0,
        effects: usize = 0,
        has_text: bool = false,
        uploads: usize = 0,
        last_dt: f32 = -1,
        hook_dt: f32 = -1,
        /// The last display layer's world commands, and how many display layers are `TopSetter.worlds`.
        last_world: ?[*]const gpu.World = null,
        top_matches: usize = 0,
    };
    pub fn frame(s: *State, ctx: *engine.Ctx) !void {
        s.frames += 1;
        s.hook_dt = ctx.frame_dt;
    }
    var saw_engine = false;
    pub fn draw(s: *State, f: *engine.Frame) !void {
        s.draws += 1;
        saw_engine = f.text_engine != null;
        // `Frame.get` must compile and find this plugin's own state (a comptime name in its panic message once did not).
        if (f.get(Spy) != s) return error.WrongState;
    }
    pub fn present(s: *State, f: *engine.Frame) !void {
        s.presents += 1;
        s.last_dt = f.dt;
        s.below = f.below.len;
        s.above = f.above.len;
        const display = f.display();
        s.kind_count = display.layers.len;
        for (display.layers, 0..) |layer, i| {
            s.kinds[i] = switch (layer) {
                .world => 'w',
                .ui => 'u',
                else => '?',
            };
            if (layer == .ui) {
                s.ui_textures = layer.ui.textures.len;
                s.ui_paints = layer.ui.paint_table.len;
            }
        }
        s.last_world = null;
        s.top_matches = 0;
        const top_ptr: [*]const gpu.World = &TopSetter.worlds;
        for (display.layers) |layer| {
            if (layer == .world and layer.world.ptr == top_ptr) s.top_matches += 1;
        }
        if (display.layers.len != 0) {
            const last = display.layers[display.layers.len - 1];
            if (last == .world) s.last_world = last.world.ptr;
        }
        s.effects = display.frame_effects.len;
        s.has_text = display.text != null;
        s.uploads = if (display.text) |t| t.uploads.len else 0;
    }
};

const Drawing = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub const frame_capacity: engine.FrameCapacity = .{ .world = 8, .overlay = 4096, .layers = 4, .screens = 2, .effects = 1 };
    var draws: u32 = 0;
    var fail_draw = false;
    var fail_tick = false;
    var layered = false;
    var skip = false;
    var game_frame_dt: f32 = -1;
    var tick_frame_dt: f32 = -1;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.replace(engine.render, Spy);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, ctx: *engine.Ctx) !void {
        tick_frame_dt = ctx.frame_dt;
        if (fail_tick) return error.TickBoom;
    }
    pub fn frame(_: *World, ctx: *engine.Ctx) !void {
        game_frame_dt = ctx.frame_dt;
    }
    pub fn draw(_: *const World, f: *engine.Frame) !void {
        draws += 1;
        try f.solid(0, 0, 4, 4, .{ .r = 1, .g = 2, .b = 3, .a = 255 });
        if (layered) {
            const quad: host.ui.draw.Command = .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 } } };
            const worlds = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 1, .y = 1, .w = 2, .h = 2 }, .tint = .{ .r = 9, .g = 9, .b = 9, .a = 255 } } }};
            try f.layer(.{ .world = &worlds });
            try f.layer(.{ .world = &worlds });
            const paints = [_]host.ui.draw.PaintEntry{.{}};
            const textures = [_]?gpu.Texture{null};
            try f.screens.push(.{ .commands = &.{quad}, .paint_table = &paints, .textures = &textures });
            try f.over(.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .tint = .{ .r = 5, .g = 5, .b = 5, .a = 255 } } });
        }
        if (skip) f.skipPresent();
        if (fail_draw) return error.DrawBoom;
    }
};

fn drawingLoop() !*Loop(Drawing) {
    const loop = try testing.allocator.create(Loop(Drawing));
    errdefer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    Drawing.draws = 0;
    Drawing.fail_draw = false;
    Drawing.fail_tick = false;
    Drawing.layered = false;
    Drawing.skip = false;
    return loop;
}

/// Lays out `text` the way a game's `draw` does, through the frame's text engine, and returns how many glyph quads it got.
fn layOut(f: *engine.Frame, text: []const u8) !usize {
    const api = f.text_engine orelse return error.NoTextEngine;
    const style = try api.style("pop");
    const layout = try api.layout(&.{ .style = style, .text = text, .max_width = null, .wrap = .none });
    defer api.release(layout.id);
    return api.glyphs(layout.id).len;
}

/// Stands in for the screens the ui plugin paints before the game's `draw`.
const ScreenLike = struct {
    pub const name = "screen_like";
    var attached = false;
    var quads: usize = 0;
    pub fn draw(f: *engine.Frame) !void {
        if (attached) quads = try layOut(f, "abc");
    }
};

const TextDrawing = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    var quads: usize = 0;
    var line: []const u8 = "123";
    var skip = false;
    var own_capture = false;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.replace(engine.render, Spy);
        try app.add(ScreenLike);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
    pub fn draw(_: *const World, f: *engine.Frame) !void {
        quads = try layOut(f, line);
        if (own_capture) f.text = .capture(f.text_engine.?);
        if (skip) f.skipPresent();
    }
};

/// A loop whose ui plugin owns a real text engine, as it does under a host window (a headless loop makes none).
fn textLoop() !*Loop(TextDrawing) {
    const loop = try testing.allocator.create(Loop(TextDrawing));
    errdefer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    errdefer loop.teardown();
    const ui = loop.core.context().get(engine.ui).?;
    ui.engine = try host.text.Engine.init(testing.allocator, .failing, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
    _ = try ui.engine.?.addStyle(.{ .name = "pop", .fonts = host.text.bundled_fonts, .size = 24, .mode = .sdf });
    TextDrawing.line = "123";
    TextDrawing.skip = false;
    TextDrawing.own_capture = false;
    ScreenLike.attached = false;
    return loop;
}

test "engine frame: glyphs a game's draw lays out on the first frame reach present, with no screen attached" {
    const loop = try textLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(TextDrawing.quads == 3);
    try testing.expect(spy.has_text);
    try testing.expect(spy.uploads > 0);
    // Nothing is left pending in the engine: the Loop took the uploads once.
    const api = loop.core.context().get(engine.ui).?.engine.?.apiEngine();
    try testing.expectEqual(@as(usize, 0), api.takeUploads().len);
    // The glyphs are resident, so the next frame has no new upload.
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(usize, 0), spy.uploads);
    TextDrawing.line = "9";
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(spy.uploads > 0);
}

test "engine frame: one capture covers the screens' glyphs and the game's, laid out in the same frame" {
    const loop = try textLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    ScreenLike.attached = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(ScreenLike.quads == 3 and TextDrawing.quads == 3);
    try testing.expect(spy.uploads > 0);
    const api = loop.core.context().get(engine.ui).?.engine.?.apiEngine();
    try testing.expectEqual(@as(usize, 0), api.takeUploads().len);
}

test "engine frame: a game that sets f.text itself keeps its capture, and the Loop takes nothing twice" {
    const loop = try textLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    TextDrawing.own_capture = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expect(spy.has_text and spy.uploads > 0);
    const api = loop.core.context().get(engine.ui).?.engine.?.apiEngine();
    try testing.expectEqual(@as(usize, 0), api.takeUploads().len);
}

test "engine frame: the text engine is set for a plugin whose draw runs before the ui plugin's" {
    const loop = try textLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    ScreenLike.attached = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    // `ScreenLike` was added after the defaults; `Spy` replaced the render plugin, which is first. Its draw saw the engine too.
    try testing.expect(Spy.saw_engine);
}

test "engine frame: a skipped frame still captures the game's glyphs, so they are not lost with it" {
    const loop = try textLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    TextDrawing.skip = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 0), spy.presents);
    // The capture took them from the engine (the drawer keeps them for the next presented frame; this loop has none).
    const api = loop.core.context().get(engine.ui).?.engine.?.apiEngine();
    try testing.expectEqual(@as(usize, 0), api.takeUploads().len);
}

test "engine frame: a frame that skips present runs no present hook, and the next frame presents again" {
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    Drawing.skip = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), Drawing.draws);
    try testing.expectEqual(@as(u32, 0), spy.presents);
    Drawing.skip = false;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), spy.presents);
}

test "engine headless: a replaced render still gets the frame, and the profiler overlay fits" {
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    try testing.expectEqualStrings("spy", loop.app.entries[0].name);
    try testing.expectEqual(@as(usize, 8), loop.app.count);
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    const spy = loop.core.context().get(Spy).?;
    try testing.expectEqual(@as(u32, 1), spy.presents);
    try testing.expectEqual(@as(usize, 1), spy.below);
    try testing.expectEqualStrings("w", spy.kinds[0..spy.kind_count]);
    try testing.expectError(error.PluginAlreadyAdded, loop.app.replace(engine.render, Spy));
    try testing.expectError(error.PluginNotAdded, loop.app.replace(engine.render, Lives.Only));
}

test "engine frame: layers, a textured UI screen, effects and the over list reach present in order" {
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    Drawing.layered = true;
    try loop.frameOnce(.{ 100, 100 }, 0.5, 0);
    const spy = loop.core.context().get(Spy).?;
    try testing.expectEqualStrings("wwwuw", spy.kinds[0..spy.kind_count]);
    try testing.expectEqual(@as(usize, 1), spy.ui_textures);
    try testing.expectEqual(@as(usize, 1), spy.ui_paints);
}

test "engine frame: Frame.dt is the dt the host gave the frame, and 0 where a frame has no host" {
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(f32, 0), spy.last_dt);
    try loop.frameOnce(.{ 100, 100 }, 0, 0.016);
    try testing.expectEqual(@as(f32, 0.016), spy.last_dt);
    try loop.frameOnce(.{ 100, 100 }, 0.5, 0.25);
    try testing.expectEqual(@as(f32, 0.25), spy.last_dt);
    // The frame hooks of a plugin and of the game see the same value as draw and present; a tick sees 0, like alpha.
    try testing.expectEqual(@as(f32, 0.25), spy.hook_dt);
    try testing.expectEqual(@as(f32, 0.25), Drawing.game_frame_dt);
    try loop.tickN(1);
    try testing.expectEqual(@as(f32, 0), Drawing.tick_frame_dt);
    // The fixed tick step stays the Ctx's, whatever the frame time is.
    try testing.expectEqual(@as(f32, 0.1), loop.core.context().dt);
    var ctx = loop.core.context();
    try testing.expectEqual(@as(f32, 0), loop.storage.frame(&ctx, 0, .{ 1, 1 }).dt);
    ctx.frame_dt = 0.5;
    try testing.expectEqual(@as(f32, 0.5), loop.storage.frame(&ctx, 0, .{ 1, 1 }).dt);
}

test "engine frame: a full list fails the push, and the capacity is the game's" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    var frame_ctx = loop.core.context();
    var f = loop.storage.frame(&frame_ctx, 0, .{ 1, 1 });
    for (0..8) |_| try f.solid(0, 0, 1, 1, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
    try testing.expectError(error.CapacityExceeded, f.solid(0, 0, 1, 1, .{ .r = 0, .g = 0, .b = 0, .a = 255 }));
    try testing.expect(loop.storage.notes[0].warned);
}

test "engine headless: a held failure skips tick and frame hooks but still draws and presents" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    loop.app.pause_on_error = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    const spy = loop.core.context().get(Spy).?;
    try testing.expectEqual(@as(u32, 1), spy.frames);
    Drawing.fail_tick = true;
    try loop.tickN(1);
    try testing.expect(loop.app.failure != null);
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), spy.frames);
    try testing.expectEqual(@as(u32, 3), spy.draws);
    try testing.expectEqual(@as(u32, 3), spy.presents);
    try testing.expectEqual(@as(u32, 3), Drawing.draws);
    try testing.expectEqual(@as(usize, 1), spy.below);
    loop.app.resumeRun();
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 2), spy.frames);
}

test "engine headless: a failed game draw presents without the game's commands and is not retried" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    loop.app.pause_on_error = true;
    Drawing.fail_draw = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    const spy = loop.core.context().get(Spy).?;
    try testing.expectEqual(engine.Hook.draw, loop.app.failure.?.hook);
    try testing.expectEqual(@as(u32, 1), spy.presents);
    try testing.expectEqual(@as(usize, 0), spy.below);
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), Drawing.draws);
    try testing.expectEqual(@as(u32, 2), spy.presents);

    loop.app.pause_on_error = false;
    loop.app.resumeRun();
    try testing.expectError(error.DrawBoom, loop.frameOnce(.{ 100, 100 }, 0, 0));
}

test "engine headless: a draw that fails while another failure is held still leaves out its commands" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const loop = try drawingLoop();
    defer testing.allocator.destroy(loop);
    defer loop.teardown();
    loop.app.pause_on_error = true;
    Drawing.fail_tick = true;
    try loop.tickN(1);
    try testing.expectEqual(engine.Hook.tick, loop.app.failure.?.hook);
    Drawing.fail_draw = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    const spy = loop.core.context().get(Spy).?;
    try testing.expectEqual(engine.Hook.tick, loop.app.failure.?.hook);
    try testing.expectEqual(@as(u32, 1), Drawing.draws);
    try testing.expectEqual(@as(usize, 0), spy.below);
}

test "engine headless: ctx.rng seeds a stream with the run seed xor fnv64 of its name (GKIT-D42)" {
    var h1 = try engine.headless(Probe, testing.allocator, .{});
    defer h1.deinit();
    const ctx = h1.loop.core.context();
    const seed = ctx.seed;
    try testing.expectEqual(engine.default_seed, seed);
    var r = ctx.rng(.combat);
    var want = engine.Rng.init(seed ^ engine.hash.fnv64("combat"));
    try testing.expectEqual(want.next(), r.next());
}

/// One game's functions, written once: they run under a plain `gabkit.world.App.headless` and under the engine. The
/// tick folds `dt`, `time` and `hz` into the World, so a Ctx that differs between the two changes the hash; the step a
/// plugin's `tick` hook takes is `pluginStep`, which the plain side calls itself where the engine runs the plugin.
const Shared = struct {
    pub const World = struct {
        loot: engine.Rng = .{},
        total: u64 = 0,
        last_ticks: u64 = 0,
        mix: u64 = 0,
        plugin_sum: u64 = 0,
    };
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.loot = ctx.rng(.loot);
    }
    pub fn pluginStep(world: *World, ctx: *const engine.Ctx) void {
        world.plugin_sum +%= ctx.ticks * 3 + ctx.hz;
    }
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        world.total +%= (world.loot.next() >> 32) +% world.plugin_sum;
        world.last_ticks = ctx.ticks;
        world.mix = world.mix *% 31 +% @as(u32, @bitCast(ctx.dt)) +% @as(u64, @bitCast(ctx.time)) +% ctx.hz;
    }
};
const PlainShared = struct {
    pub const config = .{ .hz = 30 };
    pub const World = Shared.World;
    pub const start = Shared.start;
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        Shared.pluginStep(world, ctx);
        try Shared.tick(world, ctx);
    }
};
/// The plugin side of `Shared.pluginStep`: its `tick` hook runs before the game's, and reaches the World through the
/// pointer the game's `start` leaves (a plugin has no World access of its own).
const StepPlugin = struct {
    var world: ?*Shared.World = null;
    pub fn tick(ctx: *engine.Ctx) !void {
        Shared.pluginStep(world.?, ctx);
    }
};
const EngineShared = struct {
    pub const config: engine.Config = .{ .title = "shared", .hz = 30 };
    pub const World = Shared.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(StepPlugin);
    }
    pub fn start(w: *World, ctx: *engine.Ctx) !void {
        StepPlugin.world = w;
        try Shared.start(w, ctx);
    }
    pub const tick = Shared.tick;
};

test "engine headless: the same tick function gives the same World hash under gk_world and under the engine" {
    var plain = try engine.world.App.headless(testing.allocator, .{ .seed = 99 }, PlainShared);
    defer plain.deinit();
    try plain.tick(250);
    var eng = try engine.headless(EngineShared, testing.allocator, .{ .seed = 99 });
    defer eng.deinit();
    try eng.tick(250);
    try testing.expectEqual(plain.hash(), eng.hash());
    try testing.expectEqual(plain.tick_count, eng.ticks());
    try testing.expect(plain.world.total != 0);
    try testing.expect(plain.world.plugin_sum != 0 and plain.world.plugin_sum == eng.world().plugin_sum);
    // A plain run has no plugins to reach; the engine's Ctx does.
    try testing.expect(plain.context().get(engine.audio) == null);
    try testing.expect(eng.loop.core.context().get(engine.audio) != null);
    try testing.expect(engine.host(&eng.loop.core.context()) == null);
}

test "engine headless: a different hz changes the hash, so the Ctx fields are really compared" {
    var plain = try engine.world.App.headless(testing.allocator, .{ .seed = 99, .hz = 60 }, PlainShared);
    defer plain.deinit();
    try plain.tick(250);
    var eng = try engine.headless(EngineShared, testing.allocator, .{ .seed = 99 });
    defer eng.deinit();
    try eng.tick(250);
    try testing.expect(plain.hash() != eng.hash());
}

test "engine headless: snapshot and restore carry ticks and seed through gk.app, in both directions" {
    var eng = try engine.headless(EngineShared, testing.allocator, .{ .seed = 5 });
    defer eng.deinit();
    try eng.tick(40);
    const image = try eng.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try eng.tick(10);
    var report: engine.world.RestoreReport = .{};
    try eng.restore(image, &report);
    try testing.expectEqual(@as(u64, 40), eng.ticks());
    try eng.tick(10);
    // The plain App is built with another seed: the image's seed wins.
    var plain = try engine.world.App.headless(testing.allocator, .{ .seed = 6 }, PlainShared);
    defer plain.deinit();
    try plain.restore(image, &report);
    try testing.expectEqual(@as(u64, 40), plain.tick_count);
    try testing.expectEqual(@as(u64, 5), plain.seed);
    try plain.tick(10);
    try testing.expectEqual(plain.hash(), eng.hash());
    try testing.expectEqual(@as(u64, 50), eng.loop.app.ticks);
}

test "engine headless: an image from a plain App restores into the engine with its ticks and seed" {
    var plain = try engine.world.App.headless(testing.allocator, .{ .seed = 5 }, PlainShared);
    defer plain.deinit();
    try plain.tick(40);
    const image = try plain.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try plain.tick(10);
    var eng = try engine.headless(EngineShared, testing.allocator, .{ .seed = 6 });
    defer eng.deinit();
    try eng.tick(3);
    var report: engine.world.RestoreReport = .{};
    try eng.restore(image, &report);
    try testing.expectEqual(@as(u64, 40), eng.ticks());
    try testing.expectEqual(@as(u64, 40), eng.loop.app.ticks);
    try testing.expectEqual(@as(u64, 5), eng.loop.core.seed);
    try testing.expectEqual(@as(u64, 5), eng.loop.app.seed);
    try eng.tick(10);
    try testing.expectEqual(plain.hash(), eng.hash());
}

const Bagged = struct {
    pub const config: engine.Config = .{ .title = "bagged", .hz = 30 };
    pub const World = struct {
        steps: u32 = 0,
        bag: engine.world.TableOf(struct { v: u32 = 0 }, .runtime, .{ .warn = false }) = .{},
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.steps += 1;
        _ = world.bag.add(.{ .v = world.steps }) catch {};
    }
};

test "engine headless: restoreWith over the budget changes nothing: ticks, seed and World stay" {
    var eng = try engine.headless(Bagged, testing.allocator, .{ .seed = 7 });
    defer eng.deinit();
    try eng.loop.core.world.bag.start(testing.allocator, 64);
    try eng.tick(5);
    const image = try eng.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);

    var other = try engine.headless(Bagged, testing.allocator, .{ .seed = 9 });
    defer other.deinit();
    try other.tick(3);
    const h0 = other.hash();
    var report: engine.world.RestoreReport = .{};
    try testing.expectError(error.RestoreBudgetExceeded, other.restoreWith(image, &report, .{ .max_container_bytes = 1 }));
    try testing.expectError(error.BadImage, other.restoreWith(image, &report, .{ .max_type_bytes = 1 }));
    try testing.expectEqual(h0, other.hash());
    try testing.expectEqual(@as(u64, 3), other.ticks());
    try testing.expectEqual(@as(u64, 3), other.loop.app.ticks);
    try testing.expectEqual(@as(u64, 9), other.loop.core.seed);
    try testing.expectEqual(@as(u64, 9), other.loop.app.seed);

    try other.restoreWith(image, &report, .{});
    try testing.expectEqual(eng.hash(), other.hash());
    try testing.expectEqual(@as(u64, 5), other.loop.app.ticks);
    try testing.expectEqual(@as(u64, 7), other.loop.app.seed);
}

test "engine headless: a snapshot is refused while a tick failure is held" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const L = Loop(Probe);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .seed = 3, .hz = 10 });
    defer loop.teardown();
    loop.app.pause_on_error = true;
    Probe.fail_at = 2;
    defer Probe.fail_at = null;
    try loop.tickN(5);
    try testing.expectError(error.TickHeld, loop.writeSnapshotAlloc(testing.allocator));
    loop.app.resumeRun();
    Probe.fail_at = null;
    const image = try loop.writeSnapshotAlloc(testing.allocator);
    testing.allocator.free(image);
}

/// Uses `engine.args` and `engine.quit` the way a game's `start` and `tick` do.
const ArgsQuit = struct {
    pub const World = struct { argc: usize = 0, ticks: u32 = 0 };
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.argc = engine.args(ctx).len;
    }
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        world.ticks += 1;
        engine.quit(ctx);
    }
};

test "engine: args and quit are harmless under a plain gk_world headless run" {
    var plain = try engine.world.App.headless(testing.allocator, .{}, ArgsQuit);
    defer plain.deinit();
    try plain.tick(3);
    try testing.expectEqual(@as(usize, 0), plain.world.argc);
    try testing.expectEqual(@as(u32, 3), plain.world.ticks);
}

test "engine headless: a hook that fails in the frame a live script passed fails that script" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const L = Loop(Probe);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .seed = 3, .hz = 10 });
    defer loop.teardown();
    // Only the tick hooks run here, and no default plugin has one, so the stand-in host context is never read.
    var hc: host.app.Context = undefined;
    hc.agent = .{ .script_live = true, .has_script = true, .status = .passed };
    loop.app.host = &hc;
    defer loop.app.host = null;
    Probe.fail_at = 2;
    defer Probe.fail_at = null;
    try loop.tickN(3);
    try testing.expectEqual(host.agent.Agent.Status.failed, hc.agent.status);
    try testing.expect(std.mem.indexOf(u8, hc.agent.message(), "tick hook of game failed: Probe") != null);
    // The script is over (reported at the frame's end) and nothing holds the run: the next failure ends it.
    try testing.expectError(error.Probe, loop.tickN(1));
}

const Tuned = struct {
    pub const config: engine.Config = .{ .title = "tuned", .hz = 30 };
    pub const World = struct { steps: u32 = 0 };
    var settings: struct { speed: f32 = 1 } = .{};
    var registered: bool = false;

    pub fn start(_: *World, ctx: *engine.Ctx) !void {
        try host.tune.register(&ctx.get(engine.devtools).?.dev, "tuned", &settings);
        registered = true;
    }
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.steps += 1;
    }
};

test "engine devtools: headless keeps the registry for register and attaches nothing" {
    Tuned.registered = false;
    var h = try engine.headless(Tuned, testing.allocator, .{});
    defer h.deinit();
    try h.tick(5);
    try testing.expect(Tuned.registered);
    try testing.expectEqual(@as(u32, 5), h.world().steps);
    const dev = &h.loop.core.context().get(engine.devtools).?.dev;
    if (host.devtools.enabled) {
        try testing.expect(dev.agent == null);
        try testing.expect(dev.panel == null);
        try testing.expect(dev.override_storage == null);
        try testing.expect(dev.registry.count > 0);
    }
}

/// The play-test cheats recipe (docs/devtools.md "Cheats for play-testing", recipes.md 19): a command writes the World at the frame
/// boundary, where the rewind history sees it (its hash changed, so it is a cut), and the switches and multipliers live in the
/// World too, so a tunable edit is a cut as well.
const CheatGame = struct {
    pub const config: engine.Config = .{ .title = "cheats", .hz = 30 };

    pub const Kind = enum { grunt, brute, boss };

    /// Switches and multipliers the rules read from the World (`w.knobs`): they show in the Tunables window.
    pub const Knobs = struct {
        god_mode: bool = false,
        damage_taken: f32 = 1,
        gold_gain: f32 = 1,
        pub const tune = .{
            .damage_taken = .{ .min = 0, .max = 10, .step = 0.1, .doc = "Damage the player takes." },
            .gold_gain = .{ .min = 0, .max = 100, .step = 0.5, .doc = "Gold earned." },
        };
    };

    pub const World = struct {
        gold: u32 = 0,
        level: u8 = 1,
        clock: f32 = 0,
        foes: u16 = 0,
        outcome: enum { playing, won, lost } = .playing,
        knobs: Knobs = .{},
    };

    pub const Cheats = struct {
        pub const State = struct { world: *World = undefined };

        pub fn start(s: *State, ctx: *engine.Ctx) !void {
            s.world = ctx.world(World);
            const dev = &ctx.get(engine.devtools).?.dev;
            try host.tune.register(dev, "cheat", &s.world.knobs);
            try dev.command("give_gold", giveGold, s, .{ .doc = "Add gold", .args = &.{"amount"} });
            try dev.command("set_level", setLevel, s, .{ .doc = "Jump to a level", .args = &.{"level"} });
            try dev.command("skip_time", skipTime, s, .{ .doc = "Move the clock on", .args = &.{"seconds"} });
            try dev.command("spawn_foe", spawnFoe, s, .{ .doc = "Add foes", .args = &.{ "kind", "count" } });
            try dev.command("win", win, s, .{ .doc = "Win this fight" });
            try dev.command("lose", lose, s, .{ .doc = "Lose this fight" });
        }

        fn giveGold(s: *State, amount: u32) void {
            s.world.gold +|= amount;
        }
        fn setLevel(s: *State, level: u8) void {
            s.world.level = level;
        }
        fn skipTime(s: *State, seconds: f32) void {
            s.world.clock += seconds;
        }
        fn spawnFoe(s: *State, kind: Kind, count: u16) void {
            _ = kind;
            s.world.foes +|= count; // the game's own spawn call goes here
        }
        fn win(s: *State) void {
            s.world.outcome = .won;
        }
        fn lose(s: *State) void {
            s.world.outcome = .lost;
        }
    };

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(Cheats);
    }

    pub fn start(_: *World, _: *engine.Ctx) !void {}

    pub fn tick(w: *World, ctx: *engine.Ctx) !void {
        w.clock += ctx.dt;
        if (w.foes != 0 and !w.knobs.god_mode) w.gold +|= @intFromFloat(w.knobs.damage_taken);
    }
};

test "engine headless: devtools play-test cheats run as commands, with a hint for a mistyped value" {
    if (!host.devtools.enabled) return error.SkipZigTest;
    var h = try engine.headless(CheatGame, testing.allocator, .{});
    defer h.deinit();
    try h.tick(1);
    const dev = &h.loop.app.get(@import("defaults.zig").devtools).?.dev;
    try testing.expect(dev.registry.find("cheat.god_mode") != null);
    for ([_][]const u8{ "give_gold 50", "set_level 7", "skip_time 2.5", "spawn_foe boss 3", "spawn_foe gurnt 1" }) |line| try dev.commands.submit(line);
    dev.commands.drain(&dev.registry, null);
    try testing.expectEqualStrings("Did you mean: spawn_foe grunt 1", dev.commands.recent(0));
    const w = h.world();
    try testing.expectEqual(@as(u32, 50), w.gold);
    try testing.expectEqual(@as(u8, 7), w.level);
    try testing.expectEqual(@as(u16, 3), w.foes);
    try testing.expect(w.clock > 2.5);
    try dev.commands.submit("win");
    dev.commands.drain(&dev.registry, null);
    try testing.expect(h.world().outcome == .won);
}

test "engine headless: devtools play-test cheats are cuts, so history verifies, replays and marks them" {
    if (!host.devtools.enabled or !@import("history.zig").enabled) return error.SkipZigTest;
    const L = Loop(CheatGame);
    const Ops = L.History;
    var h = try engine.headless(CheatGame, testing.allocator, .{});
    defer h.deinit();
    const loop = h.loop;
    try loop.startHistory(30, 64 << 20, 1 << 20);
    try Ops.attachDevtools(loop);
    const dev = &loop.app.get(@import("defaults.zig").devtools).?.dev;

    try h.tick(40);
    // Each cheat writes the World and the history cuts, the way the toolbar and the console run them.
    for ([_][]const u8{ "give_gold 50", "set_level 7", "spawn_foe boss 3" }) |line| try dev.commands.submit(line);
    dev.commands.drain(&dev.registry, dev.commandTouch());
    try testing.expectEqual(@as(u64, 3), loop.hist.cuts);
    // A multiplier is a tunable inside the World: also a cut once applied.
    try dev.commands.submit("set cheat.damage_taken 4");
    dev.commands.drain(&dev.registry, dev.commandTouch());
    dev.apply();
    try testing.expectEqual(@as(u64, 4), loop.hist.cuts);
    try h.tick(80);
    const head = h.hash();
    try testing.expectEqual(@as(u8, 7), h.world().level);

    const v = try Ops.verify(loop, 0, std.math.maxInt(u64));
    try testing.expect(!v.mismatch);
    try testing.expect(v.stopped == null);
    try testing.expectEqual(head, h.hash());

    // Back to just after the cheats and forward again: the same World, cheats and all.
    _ = try Ops.rewind(loop, 45);
    const replayed = try Ops.replayTo(loop, null, true, false);
    try testing.expect(!replayed.diverged);
    try testing.expectEqual(head, h.hash());
    try testing.expectEqual(@as(u16, 3), h.world().foes);

    // A mark in history records the cursor, which is where `replay` goes after `--gk-restore`.
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: host.agent.Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    dev.agent = &agent;
    defer dev.agent = null;
    _ = try Ops.rewind(loop, 60);
    const saved = try dev.mark("cursor");
    try testing.expect(saved.state);
    const rel = saved.dir[std.mem.indexOf(u8, saved.dir, "playtest/").?..];
    var path: [200]u8 = undefined;
    const manifest = try temp.dir.readFileAlloc(std.testing.io, try std.fmt.bufPrint(&path, "{s}/mark.json", .{rel}), testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expect(std.mem.indexOf(u8, manifest, "\"tick\":60,") != null);
}

// Config.render, ctx.world / Frame.readWorld and the devtools overlay slot (GKIT-39).

const Linear = struct {
    pub const config: engine.Config = .{ .title = "linear", .hz = 30, .render = .{ .linear = true, .max_quads = 1234 } };
    pub const World = Probe.World;
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine config: Config.render reaches the render plugin's Drawer options, and the default is unchanged" {
    var h = try engine.headless(Linear, testing.allocator, .{});
    defer h.deinit();
    const ctx = h.loop.core.context();
    const options = engine.render.options(&ctx);
    try testing.expect(options.linear);
    try testing.expectEqual(@as(u32, 1234), options.max_quads);
    var plain = try engine.headless(Probe, testing.allocator, .{});
    defer plain.deinit();
    const plain_ctx = plain.loop.core.context();
    try testing.expect(!engine.render.options(&plain_ctx).linear);
    try testing.expectEqual((gpu.Options{}).max_quads, engine.render.options(&plain_ctx).max_quads);
}

const Worldly = struct {
    pub const config = Probe.config;
    pub const World = struct {
        in_start: u32 = 0,
        plugin_ticks: u32 = 0,
        game_ticks: u32 = 0,
        in_frame: u32 = 0,
    };
    var drawn: u32 = 0;
    var plugin_drawn: u32 = 0;
    var ctx_cleared = false;

    /// A game plugin: it knows the game's World, the engine plugins do not.
    const Reader = struct {
        pub fn start(ctx: *engine.Ctx) !void {
            // Plugin `start` hooks run after the Loop set the pointer, before the game's `start`.
            ctx.world(World).in_start += 10;
        }
        pub fn tick(ctx: *engine.Ctx) !void {
            ctx.world(World).plugin_ticks += 1;
        }
        pub fn draw(f: *engine.Frame) !void {
            plugin_drawn = f.readWorld(World).game_ticks;
            ctx_cleared = f.ctx.world_ptr == null;
        }
    };

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(Reader);
    }
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        // The pointer is the World the game's `start` was given.
        std.debug.assert(ctx.world(World) == world);
        world.in_start += 1;
    }
    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        std.debug.assert(ctx.world(World) == world);
        world.game_ticks += 1;
    }
    pub fn frame(_: *World, ctx: *engine.Ctx) !void {
        ctx.world(World).in_frame += 1;
    }
    pub fn draw(world: *const World, f: *engine.Frame) !void {
        drawn = world.game_ticks;
        // `f.ctx.world` is cleared in draw; `readWorld` is the const view of the same World.
        try testing.expectEqual(world, f.readWorld(World));
    }
};

test "engine world: a plugin writes the World in start and tick, draw reads it const, headless works too" {
    var h = try engine.headless(Worldly, testing.allocator, .{});
    defer h.deinit();
    try testing.expectEqual(@as(u32, 11), h.world().in_start);
    try h.tick(5);
    try testing.expectEqual(@as(u32, 5), h.world().plugin_ticks);
    try testing.expectEqual(@as(u32, 5), h.world().game_ticks);
    const same = h.loop.core.context().world(Worldly.World);
    try testing.expect(same == h.loop.core.world);

    try h.loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), h.world().in_frame);
    try testing.expectEqual(@as(u32, 5), Worldly.drawn);
    try testing.expectEqual(@as(u32, 5), Worldly.plugin_drawn);
    try testing.expect(Worldly.ctx_cleared);
}

test "engine world: the plain gk_world headless Ctx carries the World too" {
    const G = struct {
        pub const World = struct { n: u32 = 0 };
        pub fn tick(_: *World, ctx: *engine.Ctx) !void {
            ctx.world(World).n += 2;
        }
    };
    var h = try engine.world.App.headless(testing.allocator, .{}, G);
    defer h.deinit();
    try h.tick(3);
    try testing.expectEqual(@as(u32, 6), h.world.n);
}

/// Sets the overlay slot the way `engine.devtools` does.
const TopSetter = struct {
    pub const worlds = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 2, .y = 2, .w = 2, .h = 2 }, .tint = .{ .r = 7, .g = 7, .b = 7, .a = 255 } } }};
    var game_pushes_it = false;
    pub fn draw(f: *engine.Frame) !void {
        f.top = .{ .world = &worlds };
    }
    pub const Game = struct {
        pub const config = Probe.config;
        pub const World = Probe.World;
        pub fn plugins(app: *engine.App) !void {
            try app.add(engine.defaults);
            try app.replace(engine.render, Spy);
            try app.add(TopSetter);
        }
        pub fn start(_: *@This().World, _: *engine.Ctx) !void {}
        pub fn tick(_: *@This().World, _: *engine.Ctx) !void {}
        pub fn draw(_: *const @This().World, f: *engine.Frame) !void {
            try f.solid(0, 0, 4, 4, .{ .r = 1, .g = 2, .b = 3, .a = 255 });
            // Sentinels over the dev overlay's slot: a UI screen and an `above` command.
            const quad: host.ui.draw.Command = .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 } } };
            const paints = [_]host.ui.draw.PaintEntry{.{}};
            const textures = [_]?gpu.Texture{null};
            try f.screens.push(.{ .commands = &.{quad}, .paint_table = &paints, .textures = &textures });
            try f.over(.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .tint = .{ .r = 5, .g = 5, .b = 5, .a = 255 } } });
            if (game_pushes_it) try f.layer(.{ .world = &worlds });
        }
    };
};

test "engine frame: the top layer is composed last, and not twice when the game pushed the same layer" {
    const loop = try testing.allocator.create(Loop(TopSetter.Game));
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    defer loop.teardown();
    const spy = loop.core.context().get(Spy).?;
    const top_ptr: [*]const gpu.World = &TopSetter.worlds;
    TopSetter.game_pushes_it = false;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    // below, UI screen, above, then the top layer last.
    try testing.expectEqualStrings("wuww", spy.kinds[0..spy.kind_count]);
    try testing.expect(spy.last_world.? == top_ptr);
    try testing.expectEqual(@as(usize, 1), spy.top_matches);
    // The game still pushes the overlay itself, below the UI: it appears once, and not in the last slot.
    TopSetter.game_pushes_it = true;
    try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqualStrings("wwuw", spy.kinds[0..spy.kind_count]);
    try testing.expect(spy.last_world.? != top_ptr);
    try testing.expectEqual(@as(usize, 1), spy.top_matches);
}

test "engine frame: rewind restores top with the lists" {
    var f: Frame = .{ .ctx = undefined, .alpha = 0 };
    const m = f.mark();
    f.top = .{ .world = &TopSetter.worlds };
    f.rewind(m);
    try testing.expect(f.top == null);
}

const Fog = struct {
    density: f32 = 0.5,
    steps: u8 = 4,
    pub const tune = .{ .density = .{ .min = 0, .max = 2, .step = 0.01 } };
};

const TuneGame = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        fog: Fog = .{},
        battle: struct { haze: Fog = .{ .density = 1 }, wave: u32 = 0 } = .{},
        plain: struct { n: u32 = 0 } = .{},
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine headless: a World field whose type declares tune joins the tune registry with no registration" {
    if (!host.devtools.enabled) return error.SkipZigTest;
    var h = try engine.headless(TuneGame, testing.allocator, .{});
    defer h.deinit();
    try @import("world_agent.zig").registerTunables(@TypeOf(h.loop.*), h.loop);
    const dev = &h.loop.app.get(@import("defaults.zig").devtools).?.dev;
    const density = dev.registry.find("fog.density") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(f64, 0), density.min);
    try testing.expectEqual(@as(f64, 2), density.max);
    try testing.expect(dev.registry.find("fog.steps") != null);
    const haze = dev.registry.find("battle.haze.density") orelse return error.TestUnexpectedResult;
    // The reset value is the type's field default; the World's own initializer is the current value.
    try testing.expectEqual(@as(f64, 0.5), haze.default.float);
    try testing.expectEqual(@as(f64, 1), haze.value().float);
    try testing.expect(dev.registry.find("battle.wave") == null);
    try testing.expect(dev.registry.find("plain.n") == null);
    // A staged write reaches the World when the registry applies it.
    try dev.registry.set("fog.density", .{ .float = 1.5 });
    _ = dev.registry.apply();
    try testing.expectEqual(@as(f32, 1.5), h.loop.core.world.fog.density);
}

const ActFlags = packed struct(u8) {
    burning: bool = false,
    frozen: bool = false,
    _pad: u6 = 0,
};
const ActTeam = enum(u8) { cats, dogs };
const ActUnit = struct { hp: u16 = 10, team: ActTeam = .cats, flags: ActFlags = .{} };
const ActUnits = @import("gk_world").Table(ActUnit, 8);

const ActGame = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        units: ActUnits = .{},
        focus: ActUnits.Id = .{},
        steps: u32 = 0,
        fog: Fog = .{},
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        if (Probe.fail_at == world.steps) return error.Probe;
        world.steps += 1;
    }
};

fn act(comptime name: []const u8, loop: anytype, args: []const u8, buf: []u8) ![]const u8 {
    const A = @import("world_agent.zig").Actions(@TypeOf(loop.*));
    var w: std.Io.Writer = .fixed(buf);
    try @field(A, name)(loop, args, &w);
    return w.buffered();
}

test "engine world actions: JSON strings carry flags, ids and none, for set and for spawn" {
    var h = try engine.headless(ActGame, testing.allocator, .{});
    defer h.deinit();
    const loop = h.loop;
    var buf: [1024]u8 = undefined;
    const spawned = try act("spawn", loop, "{\"table\":\"units\",\"row\":{\"hp\":30,\"team\":\"dogs\",\"flags\":\"burning|frozen\"}}", &buf);
    try testing.expect(std.mem.indexOf(u8, spawned, "\"ok\":true") != null);
    const id = loop.core.world.units.idAt(0).?;
    const row = loop.core.world.units.read(id).?;
    try testing.expect(row.flags.burning and row.flags.frozen);
    try testing.expectEqual(ActTeam.dogs, row.team);
    // set with a quoted flag list, then none.
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"units#0.flags\",\"value\":\"burning\"}", &buf), "\"ok\":true") != null);
    try testing.expect(!loop.core.world.units.read(id).?.flags.frozen);
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"units#0.flags\",\"value\":\"none\"}", &buf), "\"ok\":true") != null);
    try testing.expect(!loop.core.world.units.read(id).?.flags.burning);
    // An id field takes "index:generation" and "none".
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"focus\",\"value\":\"0:1\"}", &buf), "\"ok\":true") != null);
    try testing.expectEqual(id, loop.core.world.focus);
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"focus\",\"value\":\"none\"}", &buf), "\"ok\":true") != null);
    try testing.expect(loop.core.world.focus.isNone());
    // A mask with a padding bit is refused and nothing changes.
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"units#0.flags\",\"value\":128}", &buf), "\"ok\":false") != null);
}

test "engine world actions: a held failure refuses set, spawn and despawn with wrong_state" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const L = Loop(ActGame);
    const loop = try testing.allocator.create(L);
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .seed = 3, .hz = 10 });
    defer loop.teardown();
    _ = try loop.core.world.units.add(.{});
    loop.app.pause_on_error = true;
    Probe.fail_at = 2;
    defer Probe.fail_at = null;
    try loop.tickN(5);
    try testing.expect(loop.app.failure != null);
    var buf: [1024]u8 = undefined;
    inline for (.{
        .{ "set", "{\"path\":\"units#0.hp\",\"value\":5}" },
        .{ "spawn", "{\"table\":\"units\",\"row\":{}}" },
        .{ "despawn", "{\"path\":\"units#0\"}" },
    }) |c| {
        const reply = try act(c[0], loop, c[1], &buf);
        try testing.expect(std.mem.indexOf(u8, reply, "wrong_state") != null);
    }
    try testing.expectEqual(@as(u16, 10), loop.core.world.units.read(loop.core.world.units.idAt(0).?).?.hp);
    try testing.expectEqual(@as(u32, 1), loop.core.world.units.count());
    // The reads stay available while held.
    try testing.expect(std.mem.indexOf(u8, try act("get", loop, "{\"path\":\"units#0.hp\"}", &buf), "\"value\":10") != null);
    // The console's source refuses too.
    const A = @import("world_agent.zig").Actions(L);
    var d: gk_world_path.Diag = .{};
    try testing.expectError(error.BadValue, A.srcSet(loop, "units#0.hp", "5", &d));
    try testing.expect(std.mem.indexOf(u8, d.text(), "held") != null);
    loop.app.resumeRun();
    Probe.fail_at = null;
    try testing.expect(std.mem.indexOf(u8, try act("set", loop, "{\"path\":\"units#0.hp\",\"value\":5}", &buf), "\"ok\":true") != null);
}

test "engine headless: tune by type leaves a field the game registered by hand alone" {
    if (!host.devtools.enabled) return error.SkipZigTest;
    var h = try engine.headless(ActGame, testing.allocator, .{});
    defer h.deinit();
    const dev = &h.loop.app.get(@import("defaults.zig").devtools).?.dev;
    try host.tune.register(dev, "fog", &h.loop.core.world.fog);
    const before = dev.registry.count;
    try @import("world_agent.zig").registerTunables(@TypeOf(h.loop.*), h.loop);
    try testing.expectEqual(before, dev.registry.count);
    try @import("world_agent.zig").registerTunables(@TypeOf(h.loop.*), h.loop);
}

const gk_world_path = @import("gk_world").path;

test "a build without development control refuses snapshot load and allows save" {
    try std.testing.expect(@import("world_agent.zig").snapshotOpAllowed(true, "load"));
    try std.testing.expect(@import("world_agent.zig").snapshotOpAllowed(true, "save"));
    try std.testing.expect(@import("world_agent.zig").snapshotOpAllowed(false, "save"));
    try std.testing.expect(!@import("world_agent.zig").snapshotOpAllowed(false, "load"));
}

const FxRow = union(enum) { none, dmg: i32, burn: struct { ticks: u8 = 0 } };

const UnionGame = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        fx: @import("gk_world").List(FxRow, 8) = .{},
        steps: u32 = 0,
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.steps += 1;
    }
};

test "engine world actions: a World with union List rows compiles every action, the register path and the panel source" {
    const L = Loop(UnionGame);
    // Referencing `init` instantiates `world_agent.register` and the whole action table for this World.
    _ = &L.init;
    var h = try engine.headless(UnionGame, testing.allocator, .{});
    defer h.deinit();
    const loop = h.loop;
    _ = @import("../devtools/world_source.zig").of(UnionGame.World, loop.core.world);
    _ = try loop.core.world.fx.push(.{ .dmg = 3 });
    var buf: [1024]u8 = undefined;
    inline for (.{
        .{ "get", "{\"path\":\"fx#0.dmg\"}", "\"value\":3" },
        .{ "set", "{\"path\":\"fx#0.dmg\",\"value\":5}", "\"ok\":true" },
        .{ "find", "{\"table\":\"fx\",\"where\":\"dmg == 5\"}", "fx#0" },
        .{ "list", "{\"path\":\"fx\"}", "#0" },
        .{ "count", "{\"path\":\"fx\"}", "\"ok\":true" },
        .{ "spawn", "{\"table\":\"fx\",\"row\":{}}", "\"ok\":true" },
        .{ "despawn", "{\"path\":\"fx#1\"}", "\"ok\":true" },
        .{ "hash", "{}", "\"hash\"" },
    }) |c| {
        const reply = try act(c[0], loop, c[1], &buf);
        try testing.expect(std.mem.indexOf(u8, reply, c[2]) != null);
    }
    try testing.expectEqual(@as(i32, 5), loop.core.world.fx.read(0).?.dmg);
    try testing.expectEqual(@as(u32, 1), loop.core.world.fx.len());
}

const CellRow = packed struct { a: u4 = 0, b: u12 = 0, flag: bool = false };

const CellGame = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        cells: @import("gk_world").List(CellRow, 8) = .{},
        steps: u32 = 0,
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.steps += 1;
    }
};

test "engine world actions: a World with packed List rows runs get, set, find, list and spawn" {
    const L = Loop(CellGame);
    _ = &L.init;
    var h = try engine.headless(CellGame, testing.allocator, .{});
    defer h.deinit();
    const loop = h.loop;
    _ = @import("../devtools/world_source.zig").of(CellGame.World, loop.core.world);
    _ = try loop.core.world.cells.push(.{ .a = 3, .b = 100 });
    var buf: [1024]u8 = undefined;
    inline for (.{
        .{ "get", "{\"path\":\"cells#0.a\"}", "\"value\":3" },
        .{ "set", "{\"path\":\"cells#0.b\",\"value\":9}", "\"ok\":true" },
        .{ "find", "{\"table\":\"cells\",\"where\":\"b == 9\"}", "cells#0" },
        .{ "list", "{\"path\":\"cells#0\"}", ".flag" },
        .{ "spawn", "{\"table\":\"cells\",\"row\":{\"a\":2,\"flag\":true}}", "\"ok\":true" },
        .{ "count", "{\"path\":\"cells\"}", "\"ok\":true" },
    }) |c| {
        const reply = try act(c[0], loop, c[1], &buf);
        try testing.expect(std.mem.indexOf(u8, reply, c[2]) != null);
    }
    const cells = &loop.core.world.cells;
    try testing.expectEqual(@as(u12, 9), cells.read(0).?.b);
    try testing.expectEqual(@as(u32, 2), cells.len());
    try testing.expectEqual(@as(u4, 2), cells.read(1).?.a);
    try testing.expect(cells.read(1).?.flag);
}

const PkInner = packed struct { lo: u3 = 0, hi: u5 = 0 };
const PkBits = packed struct {
    a: u4 = 0,
    b: u12 = 0,
    flag: bool = false,
    inner: PkInner = .{},
};
const PkRow = struct { hp: u16 = 10, bits: PkBits = .{} };

const PackedGame = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        bits: PkBits = .{ .a = 5, .b = 300, .flag = true, .inner = .{ .lo = 2, .hi = 17 } },
        rows: @import("gk_world").Table(PkRow, 4) = .{},
        fog: Fog = .{},
    };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine headless: a World with packed structs lists, reads and writes by path, and tune by type skips them" {
    var h = try engine.headless(PackedGame, testing.allocator, .{});
    defer h.deinit();
    const loop = h.loop;
    const A = @import("world_agent.zig").Actions(@TypeOf(loop.*));
    _ = try loop.core.world.rows.add(.{ .bits = .{ .a = 9, .b = 4000 } });
    // The World panel's source lists a packed field like a plain struct.
    var out: [8]gk_world_path.Entry = undefined;
    var d: gk_world_path.Diag = .{};
    const root = try A.srcList(loop, "", 0, &out, &d);
    try testing.expectEqual(@as(u32, 4), root.total);
    try testing.expectEqualStrings(".bits", out[1].suffixText());
    try testing.expect(out[1].kind == .object);
    const bits = try A.srcList(loop, "bits", 0, &out, &d);
    try testing.expectEqual(@as(u32, 4), bits.total);
    try testing.expectEqualStrings(".b", out[1].suffixText());
    try testing.expectEqualStrings("300", out[1].valueText());
    try testing.expect(out[1].editable);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try A.srcGet(loop, "rows#0.bits", &w, &d);
    try testing.expectEqualStrings("{\"a\":9,\"b\":4000,\"flag\":false,\"inner\":{\"lo\":0,\"hi\":0}}", w.buffered());
    try A.srcSet(loop, "bits.b", "77", &d);
    try A.srcSet(loop, "rows#0.bits.inner.hi", "5", &d);
    try testing.expectEqual(@as(u12, 77), loop.core.world.bits.b);
    try testing.expectEqual(@as(u4, 5), loop.core.world.bits.a);
    try testing.expect(loop.core.world.bits.flag);
    try testing.expectEqual(@as(u5, 17), loop.core.world.bits.inner.hi);
    const row = loop.core.world.rows.read(loop.core.world.rows.idAt(0).?).?;
    try testing.expectEqual(@as(u5, 5), row.bits.inner.hi);
    try testing.expectEqual(@as(u12, 4000), row.bits.b);
    // Tune by type walks past the packed struct (a `tune` declaration on one is a compile error) and still registers the rest.
    if (!host.devtools.enabled) return;
    try @import("world_agent.zig").registerTunables(@TypeOf(loop.*), loop);
    const dev = &loop.app.get(@import("defaults.zig").devtools).?.dev;
    try testing.expect(dev.registry.find("bits.a") == null);
    try testing.expect(dev.registry.find("fog.density") != null);
}

const Element = enum { fire, ice };
const QueryWorld = struct { wave: u32 = 3, element: Element = .fire, armed: bool = true, label: []const u8 = "boss" };

fn queryRuneReady(w: *const QueryWorld, e: Element) bool {
    return w.element == e;
}
fn queryWaveAtLeast(w: *const QueryWorld, n: u8) bool {
    return w.wave >= n;
}
fn queryArmed(w: *const QueryWorld, on: bool) bool {
    return w.armed == on;
}
fn queryLabel(w: *const QueryWorld, text: []const u8) bool {
    return std.mem.eql(u8, w.label, text);
}
fn queryAnyWave(w: *const QueryWorld) bool {
    return w.wave > 0;
}

/// Runs `source` against a World with the five queries registered; the agent after the run.
fn runQueryScript(world: *QueryWorld, source: []const u8) !host.agent.Agent {
    return runQueryScriptFlipping(world, source, null);
}

/// As `runQueryScript`, and at frame `flip_frame` the World's element turns to ice.
fn runQueryScriptFlipping(world: *QueryWorld, source: []const u8, flip_frame: ?u32) !host.agent.Agent {
    var a: host.agent.Agent = .{ .hz = 60 };
    errdefer a.deinit();
    try a.setScript("q.zon", source);
    const wa = @import("world_agent.zig");
    try a.registerWorldQuery("rune_ready", world, wa.queryRunner(QueryWorld, queryRuneReady));
    try a.registerWorldQuery("wave_at_least", world, wa.queryRunner(QueryWorld, queryWaveAtLeast));
    try a.registerWorldQuery("armed", world, wa.queryRunner(QueryWorld, queryArmed));
    try a.registerWorldQuery("label_is", world, wa.queryRunner(QueryWorld, queryLabel));
    try a.registerWorldQuery("any_wave", world, wa.queryRunner(QueryWorld, queryAnyWave));
    while (a.frame < 50 and !a.finished()) {
        if (flip_frame == a.frame) world.element = .ice;
        _ = a.pump();
        a.endFrame();
    }
    return a;
}

test "engine worldQuery: a typed argument reaches the query, true and false" {
    var world: QueryWorld = .{};
    var ok = try runQueryScript(&world,
        \\.{ .steps = .{
        \\    .{ .expect = .{ .query = .{ .name = "rune_ready", .arg = .fire } } },
        \\    .{ .expect = .{ .query = .{ .name = "rune_ready", .arg = "fire" } } },
        \\    .{ .wait_until = .{ .query = .{ .name = "wave_at_least", .arg = 3 } } },
        \\    .{ .expect = .{ .query = .{ .name = "armed", .arg = true } } },
        \\    .{ .expect = .{ .query = .{ .name = "label_is", .arg = "boss" } } },
        \\    .{ .expect = .{ .query = "any_wave" } },
        \\    .quit,
        \\} }
    );
    defer ok.deinit();
    try testing.expectEqual(host.agent.Agent.Status.passed, ok.status);
    // A query that answers false names the argument it was asked with.
    var no = try runQueryScript(&world, ".{ .steps = .{ .{ .expect = .{ .query = .{ .name = \"rune_ready\", .arg = .ice } } } } }");
    defer no.deinit();
    try testing.expectEqual(host.agent.Agent.Status.failed, no.status);
    try testing.expectEqualStrings("query \"rune_ready\" with arg .ice is false", no.message());
    // A wait that never holds times out with the same text.
    var late = try runQueryScript(&world, ".{ .steps = .{ .{ .wait_until = .{ .query = .{ .name = \"wave_at_least\", .arg = 9 }, .timeout_frames = 3 } } } }");
    defer late.deinit();
    try testing.expectEqualStrings("timed out after 3 frames: query \"wave_at_least\" with arg 9 is false", late.message());
    // The World changes between frames inside one wait: the query runs again each frame, so the wait ends only once the
    // element is ice, not at the first look.
    var flipped = try runQueryScriptFlipping(&world, ".{ .steps = .{ .{ .wait_until = .{ .query = .{ .name = \"rune_ready\", .arg = .ice }, .timeout_frames = 40 } }, .quit } }", 7);
    defer flipped.deinit();
    try testing.expectEqual(host.agent.Agent.Status.passed, flipped.status);
    try testing.expect(flipped.frame >= 7);
}

test "engine worldQuery: a bad, missing or surplus argument fails the step and says what the query takes" {
    var world: QueryWorld = .{};
    const cases = [_]struct { []const u8, []const u8 }{
        .{ ".{ .name = \"rune_ready\", .arg = .lava }", "query \"rune_ready\": arg must be an enum name (fire|ice), got .lava" },
        .{ ".{ .name = \"rune_ready\", .arg = 1 }", "query \"rune_ready\": arg must be an enum name (fire|ice), got 1" },
        .{ "\"rune_ready\"", "query \"rune_ready\": needs an arg: an enum name (fire|ice)" },
        .{ ".{ .name = \"wave_at_least\", .arg = 300 }", "query \"wave_at_least\": arg must be an integer (u8), got 300" },
        .{ ".{ .name = \"wave_at_least\", .arg = .three }", "query \"wave_at_least\": arg must be an integer (u8), got .three" },
        .{ ".{ .name = \"armed\", .arg = 1 }", "query \"armed\": arg must be true or false, got 1" },
        .{ ".{ .name = \"label_is\", .arg = 4 }", "query \"label_is\": arg must be a string, got 4" },
        .{ ".{ .name = \"any_wave\", .arg = 1 }", "query \"any_wave\": takes no arg, got 1" },
        .{ ".{ .name = \"nope\", .arg = 1 }", "no World query \"nope\" is registered" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(testing.allocator, ".{{ .steps = .{{ .{{ .wait_until = .{{ .query = {s}, .timeout_frames = 500 }} }} }} }}", .{case[0]});
        defer testing.allocator.free(source);
        var a = try runQueryScript(&world, source);
        defer a.deinit();
        try testing.expectEqual(host.agent.Agent.Status.failed, a.status);
        // A bad arg fails at once instead of waiting out the timeout.
        try testing.expect(a.frame < 10);
        if (std.mem.indexOf(u8, a.message(), case[1]) == null) {
            std.debug.print("message: {s}\nwanted: {s}\n", .{ a.message(), case[1] });
            return error.TestExpectedEqual;
        }
    }
}

// -- lifecycle defaults: after_event, audio pause, saves --------------------------------------------------------------

const AfterA = struct {
    pub const name = "after_a";
    pub fn event(_: *engine.Ctx, _: engine.Event) !void {
        Order.push('1');
    }
    pub fn after_event(_: *engine.Ctx, _: engine.Event) !void {
        Order.push('A');
    }
};
const AfterB = struct {
    pub const name = "after_b";
    pub const State = struct { fail: bool = false, past_seen: bool = false };
    pub fn event(_: *State, _: *engine.Ctx, _: engine.Event) !void {
        Order.push('2');
    }
    pub fn after_event(s: *State, ctx: *engine.Ctx, _: engine.Event) !void {
        Order.push('B');
        s.past_seen = engine.appOf(ctx).past;
        if (s.fail) return error.Boom;
    }
};
const AfterGame = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(AfterA);
        try app.add(AfterB);
    }
    pub const start = Probe.start;
    pub const tick = Probe.tick;
    pub fn event(_: *World, _: *engine.Ctx, _: engine.Event) !void {
        Order.push('g');
    }
};

test "engine after_event: runs after the game's event, in reverse plugin order, and a failure is the event's failure" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    var h = try engine.headless(AfterGame, testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    Order.n = 0;
    try h.loop.deliver(.background);
    try testing.expectEqualStrings("12gBA", Order.seen[0..Order.n]);
    try testing.expect(!h.loop.app.get(AfterB).?.past_seen);
    h.loop.app.past = true;
    try h.loop.deliver(.foreground);
    try testing.expect(h.loop.app.get(AfterB).?.past_seen);
    h.loop.app.past = false;
    h.loop.app.get(AfterB).?.fail = true;
    Order.n = 0;
    try testing.expectError(error.Boom, h.loop.deliver(.background));
    // B failed first, so A's after_event did not run.
    try testing.expectEqualStrings("12gB", Order.seen[0..Order.n]);
    h.loop.app.get(AfterB).?.fail = false;
}

fn startDummyAudio() !void {
    host.sdl.SDL_SetMainReady();
    try testing.expect(host.sdl.SDL_SetHintWithPriority(host.sdl.SDL_HINT_AUDIO_DRIVER, "dummy", host.sdl.SDL_HINT_OVERRIDE));
}

const AudioGame = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub const start = Probe.start;
    pub const tick = Probe.tick;
    /// The resss04 pattern: the game pauses the mixer in its own background handler.
    var pauses_itself = false;
    pub fn event(_: *World, ctx: *engine.Ctx, ev: engine.Event) !void {
        if (ev == .background and pauses_itself) try ctx.get(engine.audio).?.mixer.?.pause();
    }
};

fn audioOf(h: anytype) *engine.StateOf(engine.audio) {
    return h.loop.core.context().get(engine.audio).?;
}

test "engine audio: background pauses a running mixer and foreground resumes it; a game that paused keeps control" {
    try startDummyAudio();
    defer host.sdl.SDL_Quit();
    var h = try engine.headless(AudioGame, testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    const audio = audioOf(&h);
    const mixer = try audio.open(.{ .voices = 1, .clips = 1 });

    // A mixer the game never started is not running: nothing to pause, nothing to resume.
    try h.loop.deliver(.background);
    try testing.expect(!audio.paused_by_us and !mixer.isRunning());
    try h.loop.deliver(.foreground);
    try testing.expect(!mixer.isRunning());

    try mixer.@"resume"();
    try h.loop.deliver(.background);
    try testing.expect(!mixer.isRunning() and audio.paused_by_us);
    try h.loop.deliver(.foreground);
    try testing.expect(mixer.isRunning() and !audio.paused_by_us);

    // The game's own handler paused it first: the plugin neither claims nor resumes it.
    AudioGame.pauses_itself = true;
    defer AudioGame.pauses_itself = false;
    try h.loop.deliver(.background);
    try testing.expect(!mixer.isRunning() and !audio.paused_by_us);
    try h.loop.deliver(.foreground);
    try testing.expect(!mixer.isRunning());
    AudioGame.pauses_itself = false;

    // Opt out.
    try mixer.@"resume"();
    audio.pause_in_background = false;
    try h.loop.deliver(.background);
    try testing.expect(mixer.isRunning() and !audio.paused_by_us);
    audio.pause_in_background = true;

    // Replays and history never pause or resume.
    h.loop.app.past = true;
    try h.loop.deliver(.background);
    try testing.expect(mixer.isRunning() and !audio.paused_by_us);
    h.loop.app.past = false;
    try h.loop.deliver(.background);
    try testing.expect(!mixer.isRunning());
    h.loop.app.past = true;
    try h.loop.deliver(.foreground);
    try testing.expect(!mixer.isRunning() and audio.paused_by_us);
    h.loop.app.past = false;
    try h.loop.deliver(.foreground);
    try testing.expect(mixer.isRunning());
    // Low memory reclaims finished streams and does not stop the mixer.
    try h.loop.deliver(.low_memory);
    try testing.expect(mixer.isRunning());
}

const SaveGame = struct {
    pub const config: engine.Config = .{ .title = "saves", .hz = 30 };
    pub const World = struct {
        pub const save = .{ .total, .flag };
        total: u32 = 0,
        flag: u8 = 0,
        /// Not saved.
        scratch: u8 = 0,
    };
    pub const Save = engine.save.WorldModule(World, .{});
    var root: []const u8 = "";
    var loaded: bool = false;
    var write_on_background = false;
    /// Non-zero: the `terminating` event writes this into `flag`, with no tick.
    var terminating_flag: u8 = 0;
    var disabled = false;
    /// Set by a test that wants `Save` to be loaded with `try`-less error capture.
    var load_error: ?anyerror = null;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        const saves = app.get(engine.saves).?;
        saves.root = if (root.len == 0) null else root;
        saves.enabled = !disabled;
    }
    pub fn start(_: *World, ctx: *engine.Ctx) !void {
        load_error = null;
        loaded = ctx.get(engine.saves).?.load(ctx) catch |err| blk: {
            load_error = err;
            break :blk false;
        };
    }
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.total += 1;
    }
    pub fn event(world: *World, _: *engine.Ctx, ev: engine.Event) !void {
        if (ev == .background and write_on_background) world.flag = 7;
        if (ev == .terminating and terminating_flag != 0) world.flag = terminating_flag;
    }
};

/// A game with no `Save`: the plugin is there, wired to nothing.
const NoSaveGame = struct {
    pub const config = SaveGame.config;
    pub const World = SaveGame.World;
    pub const start = SaveGame.start;
    pub const tick = SaveGame.tick;
    pub const plugins = SaveGame.plugins;
};

var save_root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

fn useTmpRoot(tmp: *std.testing.TmpDir) !void {
    const n = try tmp.dir.realPath(testing.io, &save_root_buf);
    SaveGame.root = save_root_buf[0..n];
    SaveGame.loaded = false;
    SaveGame.write_on_background = false;
    SaveGame.terminating_flag = 0;
    SaveGame.load_error = null;
    SaveGame.disabled = false;
}

fn savesOf(h: anytype) *engine.StateOf(engine.saves) {
    return h.loop.core.context().get(engine.saves).?;
}

fn savedFile(tmp: *std.testing.TmpDir) bool {
    tmp.dir.access(testing.io, "saves/run.json", .{}) catch return false;
    return true;
}

test "engine saves: background writes the declared Save, a new run loads it with the clock, and the game's own background write is in it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    SaveGame.write_on_background = true;
    {
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        try testing.expect(!SaveGame.loaded);
        const saves = savesOf(&h);
        try testing.expect(saves.fill != null);
        try h.tick(10);
        try testing.expect(!savedFile(&tmp));
        try h.loop.deliver(.background);
        try testing.expect(savedFile(&tmp));
        try testing.expectEqual(@as(u32, 1), saves.written);
        // Nothing changed since: terminating right after background writes nothing again.
        try h.loop.deliver(.terminating);
        try testing.expectEqual(@as(u32, 1), saves.written);
        // Ticking on, the quit at the end of the scope saves again.
        try h.tick(5);
    }
    // The quit save (tick 15) replaced the background one.
    var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 2 });
    defer h.deinit();
    try testing.expect(SaveGame.loaded);
    try testing.expectEqual(@as(u32, 15), h.world().total);
    try testing.expectEqual(@as(u8, 7), h.world().flag);
    try testing.expectEqual(@as(u64, 15), h.ticks());
}

test "engine saves: held failure, replay, opt-out, no Save and a missing root write nothing" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    {
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        const saves = savesOf(&h);
        try h.tick(3);
        // A held failure: the World is part-way through a tick, the last good save stays (here: none).
        h.loop.app.failure = .{ .hook = .tick, .who = "game", .err = error.Boom };
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        h.loop.app.failure = null;
        // A failure that is not held (a release build) ends the run, and the World may be half-mutated: no save ever.
        try testing.expectError(error.Boom, h.loop.app.check(.tick, "game", error.Boom));
        try testing.expect(h.loop.app.aborted);
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        h.loop.app.aborted = false;
        // The past: replays and history never save.
        h.loop.app.past = true;
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        h.loop.app.past = false;
        // Nor does the History view of the past World.
        var held = true;
        h.loop.app.history_held = &held;
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        h.loop.app.history_held = null;
        // `--gk-restore` gave the start state.
        h.loop.app.restored = true;
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        h.loop.app.restored = false;
        // The dev watcher's run does not save.
        h.loop.app.live = true;
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), saves.written);
        var ctx = h.loop.core.context();
        try testing.expectEqual(false, try saves.saveNow(&ctx));
        h.loop.app.live = false;
        // Held failure at teardown: the quit save is skipped too.
        h.loop.app.failure = .{ .hook = .tick, .who = "game", .err = error.Boom };
    }
    try testing.expect(!savedFile(&tmp));
    {
        // A failed tick that was not held also skips the quit save.
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        try h.tick(3);
        try testing.expectError(error.Boom, h.loop.app.check(.event, "game", error.Boom));
    }
    try testing.expect(!savedFile(&tmp));
    {
        // Opt-out through the State, set in `plugins`.
        SaveGame.disabled = true;
        defer SaveGame.disabled = false;
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        try h.tick(3);
        try h.loop.deliver(.background);
        h.deinit();
        try testing.expect(!savedFile(&tmp));
    }
    {
        // A game that declares no `Save` and registers no writer saves nothing.
        var h = try engine.headless(NoSaveGame, testing.allocator, .{ .seed = 1 });
        try testing.expect(savesOf(&h).fill == null);
        try h.tick(3);
        try h.loop.deliver(.background);
        h.deinit();
        try testing.expect(!savedFile(&tmp));
    }
    {
        // No window and no root: a plain headless run never touches the disk.
        SaveGame.root = "";
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        try h.tick(3);
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 0), savesOf(&h).written);
    }
}

test "engine saves: saveNow writes at a checkpoint, on_quit off skips the quit save, and a writer set by the game is kept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    {
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        const saves = savesOf(&h);
        saves.on_quit = false;
        try h.tick(4);
        var ctx = h.loop.core.context();
        try testing.expectEqual(true, try saves.saveNow(&ctx));
        try h.tick(4);
    }
    var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 2 });
    defer h.deinit();
    try testing.expectEqual(@as(u32, 4), h.world().total);

    // `autoWorld` keeps a writer the game set; `setWriter` drops the loader.
    var s: engine.StateOf(engine.saves) = .{};
    const Fill = struct {
        fn fill(_: ?*anyopaque, _: *engine.Ctx, _: *engine.save.Doc) anyerror!void {}
    };
    s.setWriter(null, Fill.fill);
    s.autoWorld(SaveGame.Save);
    try testing.expect(s.fill.? == &Fill.fill and s.apply == null);
    s.useWorld(SaveGame.Save, .{ .slot = "other" });
    try testing.expect(s.fill.? != &Fill.fill and s.apply != null);
    try testing.expectEqualStrings("other", s.slot);
}

test "engine saves: a draw or present failure (a lost device) still saves, an event-only write after a save is saved" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    {
        var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        const saves = savesOf(&h);
        try h.tick(3);
        try testing.expectError(error.DeviceLost, h.loop.app.check(.draw, "render", error.DeviceLost));
        try testing.expectError(error.DeviceLost, h.loop.app.check(.present, "render", error.DeviceLost));
        try testing.expect(!h.loop.app.aborted);
        try h.loop.deliver(.background);
        try testing.expectEqual(@as(u32, 1), saves.written);
        // An event that writes the World without a tick (the clock is unchanged): the next lifecycle save sees it.
        SaveGame.terminating_flag = 9;
        try h.loop.deliver(.terminating);
        try testing.expectEqual(@as(u32, 2), saves.written);
        // The same content again writes nothing.
        try h.loop.deliver(.terminating);
        try testing.expectEqual(@as(u32, 2), saves.written);
    }
    var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 2 });
    defer h.deinit();
    try testing.expectEqual(@as(u8, 9), h.world().flag);
    try testing.expectEqual(@as(u32, 3), h.world().total);
}

/// Writes `text` as the slot's save, then runs a game that loads it.
fn writeSave(tmp: *std.testing.TmpDir, text: []const u8) !void {
    try tmp.dir.createDirPath(testing.io, "saves");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "saves/run.json", .data = text });
}

test "engine saves: a corrupt save is nothing loaded and the next background writes a fresh one" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    try writeSave(&tmp, "{ not a save");
    var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    // The store set the corrupt file aside: no error, nothing loaded, nothing to protect.
    try testing.expect(SaveGame.load_error == null);
    try testing.expect(!SaveGame.loaded);
    const saves = savesOf(&h);
    try testing.expect(saves.load_failed == null);
    try testing.expect(!savedFile(&tmp));
    try h.tick(3);
    try h.loop.deliver(.background);
    try testing.expectEqual(@as(u32, 1), saves.written);
    try testing.expect(savedFile(&tmp));
}

test "engine saves: a save from a newer build or one that does not apply stops automatic saves until the game decides" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    const cases = [_]struct { text: []const u8, err: ?anyerror }{
        .{ .text = "{\"schemaVersion\":99,\"modules\":{}}", .err = error.VersionMismatch },
        // The world module without the clock module: it does not apply.
        .{ .text = "{\"schemaVersion\":1,\"modules\":{\"world\":{\"version\":1,\"data\":{}}}}", .err = null },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try useTmpRoot(&tmp);
        try writeSave(&tmp, case.text);
        {
            var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
            defer h.deinit();
            try testing.expect(SaveGame.load_error != null);
            if (case.err) |want| try testing.expectEqual(want, SaveGame.load_error.?);
            const saves = savesOf(&h);
            try testing.expect(saves.load_failed != null);
            var ctx = h.loop.core.context();
            try testing.expect(!saves.active(&ctx));
            try h.tick(3);
            try h.loop.deliver(.background);
            try h.loop.deliver(.terminating);
            try testing.expectEqual(@as(u32, 0), saves.written);
            // The refusal is logged once.
            try testing.expectEqual(@as(u2, 2), saves.refusal_logged);
        }
        // The quit save wrote nothing either: the player's file is still the one that failed to load.
        const kept = try tmp.dir.readFileAlloc(testing.io, "saves/run.json", testing.allocator, .limited(1 << 12));
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings(case.text, kept);
        {
            // The game accepts the loss: `clearLoadFailure` and automatic saves resume.
            var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
            defer h.deinit();
            const saves = savesOf(&h);
            saves.clearLoadFailure();
            try h.tick(2);
            try h.loop.deliver(.background);
            try testing.expectEqual(@as(u32, 1), saves.written);
        }
        {
            // Or `saveNow` writes and clears it (the file is put back as it was).
            try writeSave(&tmp, case.text);
            var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
            defer h.deinit();
            const saves = savesOf(&h);
            try testing.expect(saves.load_failed != null);
            try h.tick(1);
            var ctx = h.loop.core.context();
            try testing.expectEqual(true, try saves.saveNow(&ctx));
            try testing.expect(saves.load_failed == null);
        }
    }
}

test "engine saves: a failed frame or after_event hook sets aborted and refuses the saves" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    inline for (.{ .frame, .after_event }) |hook| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try useTmpRoot(&tmp);
        {
            var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
            defer h.deinit();
            const saves = savesOf(&h);
            try h.tick(3);
            try testing.expect(!h.loop.app.aborted);
            try testing.expectError(error.Boom, h.loop.app.check(hook, "game", error.Boom));
            try testing.expect(h.loop.app.aborted);
            try h.loop.deliver(.background);
            try testing.expectEqual(@as(u32, 0), saves.written);
            try testing.expectEqual(@as(u2, 1), saves.refusal_logged);
        }
        try testing.expect(!savedFile(&tmp));
    }
}

test "engine saves: a failed write keeps the last key, so the same document is written once the store works again" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    var h = try engine.headless(SaveGame, testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    const saves = savesOf(&h);
    try h.tick(3);
    try h.loop.deliver(.background);
    try testing.expectEqual(@as(u32, 1), saves.written);
    const key = saves.last_key.?;
    // The World changed, and the store refuses the slot name: the write fails and the key stays.
    try h.tick(2);
    saves.slot = "no/slash";
    try h.loop.deliver(.background);
    try testing.expectEqual(@as(u32, 1), saves.written);
    try testing.expect(saves.last_error != null);
    try testing.expectEqual(key, saves.last_key.?);
    // Back to a good slot: the changed document is written.
    saves.slot = "run";
    try h.loop.deliver(.terminating);
    try testing.expectEqual(@as(u32, 2), saves.written);
    try testing.expect(saves.last_error == null);
    try testing.expect(saves.last_key.? != key);
    // The same document under another slot is not "the last one written".
    saves.slot = "other";
    try h.loop.deliver(.terminating);
    try testing.expectEqual(@as(u32, 3), saves.written);
}

var quit_written: u32 = 0;
var quit_saw_total: u32 = 0;
var fill_alive: u32 = 0;
var fill_dead: u32 = 0;

const QuitProbe = struct {
    pub const name = "quit_probe";
    pub const State = struct { deinited: bool = false };
    pub fn deinit(s: *State, _: *engine.Ctx) void {
        s.deinited = true;
    }
};

/// A game whose save writer reads a plugin added after `engine.defaults`, and whose `quit` looks at the saves plugin.
const QuitGame = struct {
    pub const config = SaveGame.config;
    pub const World = SaveGame.World;
    pub const start = SaveGame.start;
    pub const tick = SaveGame.tick;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(QuitProbe);
        const saves = app.get(engine.saves).?;
        saves.root = SaveGame.root;
        saves.setWriter(null, fill);
    }
    fn fill(_: ?*anyopaque, ctx: *engine.Ctx, doc: *engine.save.Doc) anyerror!void {
        if (ctx.get(QuitProbe).?.deinited) fill_dead += 1 else fill_alive += 1;
        try doc.putApp(SaveGame.Save, ctx);
    }
    pub fn quit(world: *World, ctx: *engine.Ctx) void {
        quit_written = ctx.get(engine.saves).?.written;
        quit_saw_total = world.total;
    }
};

test "engine saves: the quit save runs before the game's quit, while every plugin is alive" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try useTmpRoot(&tmp);
    quit_written = 0;
    quit_saw_total = 0;
    fill_alive = 0;
    fill_dead = 0;
    {
        var h = try engine.headless(QuitGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        try h.tick(6);
    }
    try testing.expect(savedFile(&tmp));
    try testing.expectEqual(@as(u32, 1), quit_written);
    try testing.expectEqual(@as(u32, 6), quit_saw_total);
    try testing.expectEqual(@as(u32, 1), fill_alive);
    try testing.expectEqual(@as(u32, 0), fill_dead);
}

/// A game whose `start` allocates World storage and then fails, beside plugins with `ready` and `deinit` hooks.
const FailStart = struct {
    pub const config = Probe.config;
    pub const World = struct {
        rows: engine.world.TableOf(struct { v: u32 = 0 }, .runtime, .{ .warn = false }) = .{},
    };
    var fail_game_start = false;
    var fail_ready = false;
    var deinits: u32 = 0;

    const Late = struct {
        pub const name = "late";
        pub fn ready(_: *engine.Ctx) !void {
            if (fail_ready) return error.NotReady;
        }
        pub fn deinit(_: *engine.Ctx) void {
            deinits += 1;
        }
    };

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(Late);
    }
    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        try world.rows.start(engine.appOf(ctx).gpa, 8);
        if (fail_game_start) return error.NoStart;
    }
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

fn resetFailStart() void {
    FailStart.fail_game_start = false;
    FailStart.fail_ready = false;
    FailStart.deinits = 0;
}

test "engine headless: a game start or a ready hook that fails leaves nothing behind" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    defer resetFailStart();
    resetFailStart();
    FailStart.fail_game_start = true;
    try testing.expectError(error.NoStart, engine.headless(FailStart, testing.allocator, .{}));
    try testing.expectEqual(@as(u32, 1), FailStart.deinits);
    resetFailStart();
    FailStart.fail_ready = true;
    try testing.expectError(error.NotReady, engine.headless(FailStart, testing.allocator, .{}));
    try testing.expectEqual(@as(u32, 1), FailStart.deinits);
}

/// A plugin whose `deinit` reads the World, as a game's own plugin does at shutdown.
const WorldReader = struct {
    pub const config = Probe.config;
    pub const World = struct { value: u32 = 0 };
    var seen_world: bool = false;
    var fail_start = false;

    const Reads = struct {
        pub const name = "reads";
        pub fn deinit(ctx: *engine.Ctx) void {
            seen_world = ctx.world_ptr != null and ctx.world(World).value == 7;
        }
    };
    pub fn plugins(app: *engine.App) !void {
        try app.add(Reads);
    }
    pub fn start(world: *World, _: *engine.Ctx) !void {
        world.value = 7;
        if (fail_start) return error.NoStart;
    }
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine headless: a plugin deinit after a failed launch still sees the World" {
    app_mod.quiet_in_tests = true;
    defer app_mod.quiet_in_tests = false;
    defer WorldReader.fail_start = false;
    WorldReader.seen_world = false;
    WorldReader.fail_start = true;
    try testing.expectError(error.NoStart, engine.headless(WorldReader, testing.allocator, .{}));
    try testing.expect(WorldReader.seen_world);
}

const PaintGame = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    var skip = false;
    var pushed_over: bool = false;
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.replace(engine.render, Spy);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
    pub fn draw(_: *const World, f: *engine.Frame) !void {
        if (pushed_over) try f.screens.push(.{ .commands = &.{}, .paint_table = &.{} });
        if (skip) f.skipPresent();
    }
};

var paint_loads: u32 = 0;

fn countLoad(_: ?*anyopaque, _: *engine.Ctx, _: host.ui.draw.CommandList, _: []?gpu.Texture) anyerror!void {
    paint_loads += 1;
}

test "engine ui: screens paint after the game's draw, and a frame that skips its present paints nothing" {
    const loop = try testing.allocator.create(Loop(PaintGame));
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    defer loop.teardown();
    var ts: host.agent.TestUi = undefined;
    try ts.init(.{ 100, 200 });
    defer ts.deinit();
    var ctx = loop.core.context();
    const ui = ctx.get(engine.ui).?;
    try ui.attach(&ctx, &ts.screen, .{ .load = countLoad });
    // The ui plugin reads only the metrics of the host context (and the agent's screen list, which is empty here).
    var hc: host.app.Context = undefined;
    hc.metrics = .{ .pixels = .{ 100, 200 }, .window = .{ 100, 200 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 };
    hc.agent = .{ .gpa = testing.allocator };
    defer hc.agent.screens.deinit(testing.allocator);
    loop.app.host = &hc;
    defer loop.app.host = null;
    const spy = loop.core.context().get(Spy).?;
    paint_loads = 0;
    PaintGame.pushed_over = false;

    PaintGame.skip = true;
    try loop.frameOnce(.{ 100, 200 }, 0, 0);
    try testing.expectEqual(@as(u32, 0), paint_loads);
    try testing.expectEqual(@as(u32, 0), spy.presents);

    // The next frame presents: the screen paints once and nothing the skipped frame did is missing.
    PaintGame.skip = false;
    try loop.frameOnce(.{ 100, 200 }, 0, 0);
    try testing.expectEqual(@as(u32, 1), paint_loads);
    try testing.expectEqual(@as(u32, 1), spy.presents);
    try testing.expectEqual(@as(usize, 1), spy.kind_count);
    try testing.expectEqual(@as(u8, 'u'), spy.kinds[0]);

    // A screen the game's draw pushes still lands over the ui plugin's: the reserved layer keeps its place.
    PaintGame.pushed_over = true;
    try loop.frameOnce(.{ 100, 200 }, 0, 0);
    try testing.expectEqual(@as(u32, 2), paint_loads);
    try testing.expectEqual(@as(usize, 2), spy.kind_count);
}

/// A screen document with a looping clip and a one-shot clip, baked the way a game's build bakes it.
const ClipFixture = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []align(8) u8,
    project: host.ui.Project,

    const source =
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 200 },
        \\  .root = .{ .name = "Root", .children = .{ .{ .name = "Box", .size = .{ .w = 40, .h = 40 } } } },
        \\  .clips = .{
        \\    .spin = .{ .length = 1, .loop = true, .tracks = .{ .{ "Box", .rotation, .{ .{ .dur = 1, .from = 0, .to = 90 } } } } },
        \\    .drop = .{ .length = 1, .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 1, .from = 0, .to = 100 } } } } },
        \\  },
        \\}
    ;

    fn init(c: *ClipFixture) !void {
        const ui = host.ui;
        c.arena = .init(testing.allocator);
        errdefer c.arena.deinit();
        var diag: ui.zon.Diagnostics = .{ .arena = c.arena.allocator() };
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const palette = try ui.bake.readPalette(&diag, "palette.json", "{}");
        const inputs = [_]ui.bake.Input{.{ .path = "Hud.ui.zon", .document = try ui.zon.parse(testing.allocator, "Hud.ui.zon", source, &diag) }};
        const model = try ui.bake.build(testing.allocator, &diag, testing.io, tmp.dir, &inputs, palette);
        c.bytes = try ui.uib.write(testing.allocator, model);
        errdefer testing.allocator.free(c.bytes);
        c.project = try ui.Project.load(testing.allocator, c.bytes);
    }

    fn deinit(c: *ClipFixture) void {
        c.project.deinit();
        testing.allocator.free(c.bytes);
        c.arena.deinit();
    }
};

/// A game with no `frame` or `draw` code: whatever moves on its screens, the ui plugin moved.
const StillGame = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
};

test "engine ui: each frame steps the attached screens by the frame time, so a looping clip plays with no game code" {
    var fixture: ClipFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // Counts every allocation the screens make, so the warm frames below can show none.
    var counting = testing.FailingAllocator.init(testing.allocator, .{});
    var stepped = try fixture.project.create(counting.allocator(), "Hud", .{ .pixels = .{ 100, 200 } });
    defer stepped.deinit();
    var opted_out = try fixture.project.create(counting.allocator(), "Hud", .{ .pixels = .{ 100, 200 } });
    defer opted_out.deinit();
    const loop = try testing.allocator.create(Loop(StillGame));
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    defer loop.teardown();
    var ctx = loop.core.context();
    const ui = ctx.get(engine.ui).?;
    try ui.attach(&ctx, &stepped, .{});
    try ui.attach(&ctx, &opted_out, .{ .step = false });
    const spin = try stepped.playNamed("spin", .{});
    const held = try opted_out.playNamed("spin", .{});
    // A clip the game poses from its own clock is paused, and the plugin's step leaves it where the game put it.
    const posed = try stepped.playNamed("drop", .{});
    try stepped.pause(posed);
    try stepped.seek(posed, 0.3, .{});

    try loop.frameOnce(.{ 100, 200 }, 0, 0.25);
    try testing.expectEqual(@as(f32, 0.25), stepped.clipTime(spin).?);
    try loop.frameOnce(.{ 100, 200 }, 0, 1);
    try testing.expectEqual(@as(f32, 0.25), stepped.clipTime(spin).?);
    try testing.expectEqual(@as(f32, 0.3), stepped.clipTime(posed).?);
    // The opted-out screen moves only when the game steps it.
    try testing.expectEqual(@as(f32, 0), opted_out.clipTime(held).?);
    _ = opted_out.step(0.5);
    try testing.expectEqual(@as(f32, 0.5), opted_out.clipTime(held).?);

    // A logged frame replayed by the rewind history is the past: the plugin does not step then.
    loop.app.past = true;
    try loop.frameOnce(.{ 100, 200 }, 0, 0.25);
    loop.app.past = false;
    try testing.expectEqual(@as(f32, 0.25), stepped.clipTime(spin).?);

    // Warm frames allocate nothing.
    const allocations = counting.allocations;
    for (0..64) |_| try loop.frameOnce(.{ 100, 200 }, 0, 1.0 / 64.0);
    try testing.expectEqual(allocations, counting.allocations);
    try testing.expectEqual(@as(f32, 0.25), stepped.clipTime(spin).?);
    try testing.expectEqual(@as(f32, 0.5), opted_out.clipTime(held).?);
    try testing.expect(!ui.slots.items[0].stepped_twice);

    // A game that also steps a screen the plugin steps would play it twice as fast: the plugin notices.
    _ = stepped.step(0.1);
    try loop.frameOnce(.{ 100, 200 }, 0, 0.1);
    try testing.expect(ui.slots.items[0].stepped_twice);
    try testing.expect(!ui.slots.items[1].stepped_twice);
}

/// A game whose `frame` polls the clip events of one screen, as a game reacting to a clip's end does.
const ClipEventGame = struct {
    pub const config = Probe.config;
    pub const World = Probe.World;
    var screen: ?*host.ui.Screen = null;
    var ended: u32 = 0;
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
    }
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
    pub fn frame(_: *World, _: *engine.Ctx) !void {
        while (screen.?.pollClipEvent()) |ev| {
            if (ev.kind == .ended) ended += 1;
        }
    }
};

test "engine ui: the game's frame reads the clip events of the plugin's step in the same frame" {
    var fixture: ClipFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var screen = try fixture.project.create(testing.allocator, "Hud", .{ .pixels = .{ 100, 200 } });
    defer screen.deinit();
    const loop = try testing.allocator.create(Loop(ClipEventGame));
    defer testing.allocator.destroy(loop);
    try loop.setup(testing.allocator, null, &.{}, .{ .hz = 10 });
    defer loop.teardown();
    var ctx = loop.core.context();
    try ctx.get(engine.ui).?.attach(&ctx, &screen, .{});
    ClipEventGame.screen = &screen;
    defer ClipEventGame.screen = null;
    ClipEventGame.ended = 0;
    _ = try screen.playNamed("drop", .{});
    try loop.frameOnce(.{ 100, 200 }, 0, 0.5);
    try testing.expectEqual(@as(u32, 0), ClipEventGame.ended);
    // The step that ends the one-second clip runs first, so the game's frame of that same frame sees the end.
    try loop.frameOnce(.{ 100, 200 }, 0, 0.5);
    try testing.expectEqual(@as(u32, 1), ClipEventGame.ended);
}
