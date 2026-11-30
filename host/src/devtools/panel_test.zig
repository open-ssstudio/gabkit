const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const Dev = host.devtools.Dev;

test "devtools panel stages edits, allocates lazily and reuses the warm surface" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev panel", 960, 640, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev panel" }).input_policy),
        .origin = 0,
        .gpa = counter.allocator(),
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    var settings: struct { density: f32 = 0.5, enabled: bool = false, count: u32 = 100, large: f64 = 1 } = .{};
    try host.tune.register(&dev, "fog", &settings);
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    const attached = counter.alloc_index;
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.panel == null);
    try std.testing.expectEqual(attached, counter.alloc_index);
    try std.testing.expect(dev.frame(&ctx) == null);

    const space_down: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_SPACE, .key = sdl.SDLK_SPACE, .repeat = false } };
    const space_up: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_UP, .scancode = sdl.SDL_SCANCODE_SPACE, .key = sdl.SDLK_SPACE, .repeat = false } };
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    dev.panel_open = true;
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.frame(&ctx) != null);
    // A dummy video driver can report a mouse position; put the pointer over the game, away from every shell strip.
    dev.panel.?.mouse_position = .{ .x = 300, .y = 300 };
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    try std.testing.expect(try dev.consume(&ctx, .{ .hover = .{ .x = 900, .y = 600 } }));
    // Hovering a window gives it no keyboard, and neither does focusing it with a press (ImGui: the game keeps its keys
    // until a field has the focus); a focused field owns them.
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    // The press is on the Tunables title bar: the property grid below would take the focus itself, as a list does.
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = .{ .x = 700, .y = 64 } }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = 700, .y = 64 } } }));
    try std.testing.expect(dev.panel.?.set.focused != null and dev.panel.?.controls.focused() == null);
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    // A dropdown picked with the keyboard (Down opens its list, Enter picks) does not keep the keyboard: Space reaches
    // the game.
    const down_key: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_DOWN, .key = sdl.SDLK_DOWN, .repeat = false } };
    const enter_key: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_RETURN, .key = sdl.SDLK_RETURN, .repeat = false } };
    const quality = dev.panel.?.ids.quality;
    try std.testing.expect(try dev.panel.?.controls.focus(quality));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down_key }));
    try std.testing.expect(dev.panel.?.controls.isPopupOpen(dev.panel.?.ids.drop_quality));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down_key }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &enter_key }));
    try std.testing.expect(!dev.panel.?.controls.isPopupOpen(dev.panel.?.ids.drop_quality));
    try std.testing.expectEqual(@as(?u32, 1), dev.panel.?.controls.dropdownSelected(quality));
    try std.testing.expect(dev.panel.?.controls.focused() == null);
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    try std.testing.expect(!try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    _ = try dev.panel.?.controls.focus(dev.panel.?.search_id);
    try std.testing.expect(try dev.consumeKey(&ctx, &space_down, .{ .sdl = &space_down }));
    const warm = counter.alloc_index;
    const resized = counter.resize_index;
    counter.fail_index = warm;
    const panel_surface = dev.panel.?;
    // The bool is the second leaf under the fog section (row three).
    const toggle_row = panel_surface.controls.propRowNode(panel_surface.grid, 2).?;
    const toggle = panel_surface.screen.runtime.findFrom(toggle_row, "Check").?;
    const toggle_rect = (try panel_surface.screen.read(toggle)).rect;
    const toggle_point: host.input.Vec2 = .{ .x = toggle_rect.x + toggle_rect.w / 2, .y = toggle_rect.y + toggle_rect.h / 2 };
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = toggle_point }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = toggle_point } }));
    try std.testing.expect(!settings.enabled);
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(settings.enabled);
    try dev.submit("set fog.count 1000");
    try dev.submit("set fog.large 1e200");
    try dev.boundary(&ctx, 1.0 / 60.0);
    const expected = [_][]const u8{ "1000", "1e200" };
    for (expected, 3..) |want, i| {
        const row = panel_surface.controls.propRowNode(panel_surface.grid, @intCast(i)).?;
        const field = panel_surface.screen.runtime.findFrom(row, "Num1").?;
        const value = panel_surface.screen.runtime.findFrom(field, "Value").?;
        try std.testing.expectEqualStrings(want, panel_surface.screen.runtime.readNode(value).?.p.text.?.str.literal);
        if (i == 4) {
            const rect = (try panel_surface.screen.read(field)).rect;
            const point: host.input.Vec2 = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
            try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = point }));
            try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = point } }));
            try std.testing.expectEqualStrings(want, panel_surface.edit.value());
        }
    }
    dev.panel_open = false;
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.frame(&ctx) == null);
    try std.testing.expect(try dev.consumeKey(&ctx, &space_up, .{ .sdl = &space_up }));
    const grave: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_GRAVE, .repeat = false } };
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(try dev.consume(&ctx, .{ .text = "set fog.density 0.625" }));
    try std.testing.expect(try dev.consume(&ctx, .{ .key = .{ .key = .enter, .shift = false, .ctrl = false, .alt = false, .repeat = false } }));
    try std.testing.expectEqual(@as(f32, 0.5), settings.density);
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expectEqual(@as(f32, 0.625), settings.density);
    const ctrl_s: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_S, .mod = sdl.SDL_KMOD_CTRL } };
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &ctrl_s }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.registry.find("fog.density").?.from_file);
    var saved: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try temp.dir.readFile(io, "overrides.json", &saved), "\"fog.density\": 0.625") != null);
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{\"fog.enabled\":true}" });
    dev.watch.?.next_ns = 0;
    dev.pollOverrides(sdl.SDL_GetTicksNS());
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expectEqual(@as(f32, 0.5), settings.density);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &ctrl_s }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(std.mem.indexOf(u8, try temp.dir.readFile(io, "overrides.json", &saved), "fog.density") == null);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.frame(&ctx) == null);
    if (host.profiler.enabled) {
        try host.profiler.init(.{});
        defer host.profiler.deinit();
        dev.panel_open = true;
        const panel = dev.panel.?;
        panel.set.show(@intFromEnum(host.devtools.windows.Win.profiler));
        host.profiler.global.beginFrame();
        host.profiler.global.cur.frame_ns = 20 * std.time.ns_per_ms;
        const zone = host.profiler.zone("devtools test zone");
        zone.end();
        host.profiler.global.endFrame();
        try dev.boundary(&ctx, 1.0 / 60.0);
        const graph = panel.profile.plotRects()[0];
        const click: host.input.Vec2 = .{ .x = graph.x + graph.w / 2, .y = graph.y + graph.h / 2 };
        try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = click }));
        try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = click } }));
        try dev.boundary(&ctx, 1.0 / 60.0);
        try std.testing.expect(panel.profile.pinned);
        try std.testing.expect(panel.profile.snapshot.count != 0);
        panel.profile.pause_on_spike = true;
        host.profiler.global.beginFrame();
        host.profiler.global.cur.frame_ns = 30 * std.time.ns_per_ms;
        host.profiler.global.endFrame();
        try dev.boundary(&ctx, 1.0 / 60.0);
        try std.testing.expect(dev.time.paused);
        try std.testing.expectEqual(@as(u64, 1), panel.profile.snapshot.frame.index);
    }
    try std.testing.expect(!counter.has_induced_failure);
    try std.testing.expectEqual(warm, counter.alloc_index);
    try std.testing.expectEqual(resized, counter.resize_index);

    // The Console shown alone over the game does not open it in the layout, and F1 over it closes it.
    const console_at = @intFromEnum(host.devtools.windows.Win.console);
    const f1: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_F1, .repeat = false } };
    dev.panel_open = true;
    dev.console_open = false;
    try dev.boundary(&ctx, 1.0 / 60.0);
    dev.panel.?.set.hide(console_at);
    dev.panel_open = false;
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.console_open and dev.panel.?.set.open(console_at));
    try std.testing.expect(!dev.panel.?.set.items[console_at].state.visible);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &f1 }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(!dev.console_open and !dev.panel_open);
    try std.testing.expect(dev.frame(&ctx) == null);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &f1 }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.panel_open and !dev.panel.?.set.open(console_at));
    // With the shell open the backtick on a folded Console unfolds it instead of closing it.
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.panel.?.set.open(console_at));
    dev.panel.?.set.setCollapsed(console_at, true);
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(dev.panel.?.set.open(console_at) and !dev.panel.?.set.items[console_at].state.collapsed);
    try std.testing.expect(dev.panel.?.prompt.isFocused());

    dev.panel_open = true;
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = .{ .x = 700, .y = 180 } }));
    // With the shell open the backtick toggles the Console window: the first closes it, the second opens it focused.
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(!dev.panel.?.set.open(@intFromEnum(host.devtools.windows.Win.console)));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &grave }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(sdl.SDL_TextInputActive(ctx.window) and ctx.edit_keys);
    const Probe = struct {
        var logged = false;
        fn log(_: ?*anyopaque, _: c_int, _: sdl.SDL_LogPriority, message: [*c]const u8) callconv(.c) void {
            if (std.mem.indexOf(u8, std.mem.span(message), "panel cleanup: UnknownNode") != null) logged = true;
        }
    };
    var output: sdl.SDL_LogOutputFunction = null;
    var userdata: ?*anyopaque = null;
    sdl.SDL_GetLogOutputFunction(&output, &userdata);
    sdl.SDL_SetLogOutputFunction(Probe.log, null);
    defer sdl.SDL_SetLogOutputFunction(output, userdata);
    Probe.logged = false;
    dev.panel.?.edit_id = std.math.maxInt(@TypeOf(dev.panel.?.edit_id));
    dev.disablePanel(&ctx);
    try std.testing.expect(Probe.logged);
    try std.testing.expect(!sdl.SDL_TextInputActive(ctx.window) and !ctx.edit_keys);
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_move = .{ .position = .{ .x = 710, .y = 180 } } }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = 710, .y = 180 } } }));
    try std.testing.expect(!try dev.consume(&ctx, .{ .pointer_down = .{ .x = 600, .y = 180 } }));
}

test "devtools panel searches, collapses and scrolls 600 rows without warm allocations" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev panel scale", 960, 640, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev panel scale" }).input_policy),
        .origin = 0,
        .gpa = counter.allocator(),
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{ .tune_capacity = 1200 });
    defer dev.deinit();
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    try std.testing.expectEqual(1200, dev.registry.storage.len);

    var small: ScaleRows = .{};
    try small.fill(&dev, "small", 256);
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    try std.testing.expectEqual(2400, panel.props.len);
    const warm = counter.alloc_index;
    const resized = counter.resize_index;
    counter.fail_index = warm;
    counter.resize_fail_index = resized;

    var large: ScaleRows = .{};
    try large.fill(&dev, "large", 600);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(dev.frame(&ctx) != null);

    const last: u32 = @intCast(panel.count - 1);
    try std.testing.expect(panel.controls.propRowNode(panel.grid, last) == null);
    const needle = dev.registry.rows()[599].meta.path;
    try dev.registry.set(needle, .{ .int = 42 });
    try dev.boundary(&ctx, dt);
    try std.testing.expect(try dev.consume(&ctx, .{ .wheel = .{ .position = .{ .x = 700, .y = 300 }, .dx = 0, .dy = -10000 } }));
    try dev.boundary(&ctx, dt);
    const last_row = panel.controls.propRowNode(panel.grid, last).?;
    const last_field = panel.screen.runtime.findFrom(last_row, "Num1/Value").?;
    try std.testing.expectEqualStrings("42", panel.screen.runtime.readNode(last_field).?.p.text.?.str.literal);

    const ctrl_f: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_F, .mod = sdl.SDL_KMOD_CTRL } };
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &ctrl_f }));
    try std.testing.expect(try dev.consume(&ctx, .{ .text = needle }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(2, panel.count);
    try std.testing.expect(panel.controls.propRowNode(panel.grid, 1) != null);
    try std.testing.expect(try dev.consume(&ctx, .{ .key = .{ .key = .select_all, .shift = false, .ctrl = true, .alt = false, .repeat = false } }));
    try std.testing.expect(try dev.consume(&ctx, .{ .key = .{ .key = .backspace, .shift = false, .ctrl = false, .alt = false, .repeat = false } }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(last + 1, panel.count);

    try panel.controls.scrollTo(panel.grid, 0, 0);
    const section = panel.controls.propRowNode(panel.grid, 0).?;
    const expander = panel.screen.runtime.findFrom(section, "Expander").?;
    const rect = (try panel.screen.read(expander)).rect;
    const point: host.input.Vec2 = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = point }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = point } }));
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.props[0].collapsed);
    try std.testing.expect(panel.controls.propRowNode(panel.grid, 1) == null);

    for (1..9) |i| {
        try dev.registry.set("small0.stats0.count", .{ .int = i });
        try dev.boundary(&ctx, dt);
    }
    try std.testing.expect(!counter.has_induced_failure);
    try std.testing.expectEqual(warm, counter.alloc_index);
    try std.testing.expectEqual(resized, counter.resize_index);
}

const ScaleRows = struct {
    const Stats = struct { heat: f32 = 0, speed: f32 = 0, enabled: bool = false, count: u32 = 0 };
    const Batch = struct {
        stats0: Stats = .{},
        stats1: Stats = .{},
        stats2: Stats = .{},
        stats3: Stats = .{},
        stats4: Stats = .{},
        stats5: Stats = .{},
    };
    batches: [25]Batch = @splat(.{}),
    extra: [24]struct { count: u32 = 0 } = @splat(.{}),

    fn fill(rows: *ScaleRows, dev: *Dev, comptime prefix: []const u8, target: usize) !void {
        @setEvalBranchQuota(100_000);
        inline for (&rows.batches, 0..) |*batch, i| {
            if (dev.registry.count + 24 <= target)
                try dev.addTunables(std.fmt.comptimePrint("{s}{d}", .{ prefix, i }), batch);
        }
        inline for (&rows.extra, 0..) |*extra, i| {
            if (dev.registry.count < target)
                try dev.addTunables(std.fmt.comptimePrint("{s}extra{d}", .{ prefix, i }), extra);
        }
        try std.testing.expectEqual(target, dev.registry.count);
    }
};
