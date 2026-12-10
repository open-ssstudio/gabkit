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

test "devtools panel touch: a finger drag scrolls the Console log and the Tunables grid, a tap still taps, and a zoomed panel hit-tests in canvas pixels" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev panel touch", 960, 640, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev panel touch" }).input_policy),
        .origin = 0,
        .gpa = std.testing.allocator,
        .tune_file = path[0..path_len],
        .pointer_device = .touch,
    };
    defer ctx.agent.deinit();
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{ .tune_capacity = 600 });
    defer dev.deinit();
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    var rows: ScaleRows = .{};
    try rows.fill(&dev, "rows", 300);
    var line: [32]u8 = undefined;
    for (0..80) |i| dev.log(try std.fmt.bufPrint(&line, "log line {d}", .{i}));
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    const Pointer = host.input.Vec2;

    // The Console: a drag down shows older lines, a drag up comes back; the press under the finger is not a click.
    const console_body = panel.set.bodyRect(@intFromEnum(host.devtools.windows.Win.console));
    const cx = console_body.x + 80;
    const cy = console_body.y + console_body.h / 2;
    try std.testing.expectEqual(@as(usize, 0), panel.log_view.offset);
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = Pointer{ .x = cx, .y = cy } }));
    var moved: f32 = 0;
    while (moved < 64) : (moved += 8) try std.testing.expect(try dev.consume(&ctx, .{ .pointer_move = .{ .position = .{ .x = cx, .y = cy + moved + 8 } } }));
    try std.testing.expectEqual(@as(usize, 4), panel.log_view.offset);
    while (moved > 0) : (moved -= 8) _ = try dev.consume(&ctx, .{ .pointer_move = .{ .position = .{ .x = cx, .y = cy + moved - 8 } } });
    try std.testing.expectEqual(@as(usize, 0), panel.log_view.offset);
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = cx, .y = cy } } }));

    // The Tunables grid scrolls by the controls' own drag: a finger moving up moves later rows into view.
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.controls.propRowNode(panel.grid, 0) != null);
    const gx: f32 = 700;
    var gy: f32 = 560;
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = Pointer{ .x = gx, .y = gy } }));
    while (gy > 100) {
        gy -= 25;
        _ = try dev.consume(&ctx, .{ .pointer_move = .{ .position = .{ .x = gx, .y = gy } } });
        try dev.boundary(&ctx, dt);
    }
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = gx, .y = gy } } }));
    for (0..30) |_| try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.controls.propRowNode(panel.grid, 0) == null);

    // A tap on a section's expander still toggles it.
    try panel.controls.scrollTo(panel.grid, 0, 0);
    try dev.boundary(&ctx, dt);
    const expander = panel.screen.runtime.findFrom(panel.controls.propRowNode(panel.grid, 0).?, "Expander").?;
    const rect = (try panel.screen.read(expander)).rect;
    const tap: Pointer = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = tap }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = tap } }));
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.props[0].collapsed);

    // At a zoom of 2 the windows sit in a canvas half the size, and a press at device pixels still finds them.
    dev.touch_ui = .always;
    dev.touch_scale = 2;
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(f32, 2), panel.zoom);
    try std.testing.expectEqual(@as(f32, 480), panel.canvas[0]);
    try std.testing.expectEqual(@as(f32, 320), panel.canvas[1]);
    const tunables = panel.set.items[0].state.rect;
    try std.testing.expect(tunables.x + tunables.w <= 480.01);
    const inside: Pointer = .{ .x = (tunables.x + tunables.w / 2) * 2, .y = (tunables.y + 40) * 2 };
    try std.testing.expect(dev.overUi(inside));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = inside }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = inside } }));
    // The strips are twice as tall in device pixels: 52 canvas pixels of menu bar and toolbar are 104.
    try std.testing.expect(dev.overUi(.{ .x = 3, .y = 100 }));
    // Back at 1 the old layout returns.
    dev.touch_ui = .never;
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(f32, 960), panel.canvas[0]);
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

const timeline = @import("../profile_timeline.zig");
const capture = @import("../profile_capture.zig");

test {
    // The expansion list's own tests.
    _ = @import("profile_panel.zig");
}

test "devtools panel Profiler call tree: a thread label picks the lane, a toggle outlives the frame, the wheel clamps, a hovered row lights" {
    if (host.profiler.enabled) try profilerCallTree() else return error.SkipZigTest;
}

const call_leaves = 70;
const call_names = names: {
    @setEvalBranchQuota(100_000);
    var out: [6 + call_leaves][]const u8 = undefined;
    out[0..6].* = .{ "ct.frame", "ct.a", "ct.b", "ct.c", "ct.big", "ct.job" };
    for (0..call_leaves) |i| out[6 + i] = std.fmt.comptimePrint("ct.z{d:0>2}", .{i});
    break :names out;
};

fn callZone(name: []const u8, thread: u8, depth: u8, start: u64, end: u64) capture.Event {
    return .{ .name = timeline.findName(name).?, .thread = thread, .depth = depth, .start_ns = start, .end_ns = end };
}

/// Pins a synthetic frame. Main lane: frame > a (4000 ns) > {c (1000), b (800)}, then 70 leaves of 50 ns, and with `big`
/// a 5000 ns leaf that sorts first. The worker lane: job > b.
fn pinCallFrame(tab: anytype, index: u64, shift: u64, big: bool) void {
    const events = &tab.snapshot.events;
    var n: usize = 0;
    events[n] = callZone("ct.frame", 0, 0, 0, 20_000);
    n += 1;
    for ([_]capture.Event{
        callZone("ct.a", 0, 1, shift, shift + 4000),
        callZone("ct.b", 0, 2, shift + 100, shift + 900),
        callZone("ct.c", 0, 2, shift + 1000, shift + 2000),
        callZone("ct.job", 1, 0, 0, 5000),
        callZone("ct.b", 1, 1, 10, 20),
    }) |e| {
        events[n] = e;
        n += 1;
    }
    inline for (call_names[6..], 0..) |name, i| {
        events[n] = callZone(name, 0, 1, 4100 + i * 80, 4100 + i * 80 + 50);
        n += 1;
    }
    if (big) {
        events[n] = callZone("ct.big", 0, 1, 10_000, 15_000);
        n += 1;
    }
    tab.snapshot.count = n;
    tab.snapshot.frame = .{ .index = index, .start_ns = 0, .cpu_ns = 20_000 };
    tab.pinned = true;
    tab.has_frame = true;
}

fn profilerCallTree() !void {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev profiler", 1280, 1000, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 1280, 1000 }, .window = .{ 1280, 1000 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev profiler" }).input_policy),
        .origin = 0,
        .gpa = std.testing.allocator,
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    try host.profiler.init(.{});
    defer host.profiler.deinit();
    const dt = 1.0 / 60.0;
    // The tree shows names from the timeline's table: record each once.
    @setEvalBranchQuota(20_000);
    host.profiler.global.beginFrame();
    inline for (call_names) |name| host.profiler.zone(name).end();
    host.profiler.global.endFrame();

    dev.panel_open = true;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    const Win = host.devtools.windows.Win;
    for ([_]Win{ .tunables, .world, .console }) |w| panel.set.hide(@intFromEnum(w));
    panel.set.show(@intFromEnum(Win.profiler));
    try dev.boundary(&ctx, dt);
    const tab = &panel.profile;
    pinCallFrame(tab, 1, 0, false);
    tab.invalidate();
    try dev.boundary(&ctx, dt);

    const Probe = struct {
        fn name(t: anytype, row: usize) []const u8 {
            return timeline.name(t.tree.nodes[t.flat[row]].name);
        }
        fn shows(t: anytype, text: []const u8) bool {
            for (t.flat[0..t.flat_len]) |node| if (std.mem.eql(u8, timeline.name(t.tree.nodes[node].name), text)) return true;
            return false;
        }
        fn zoneTint(t: anytype, p: anytype, row: usize) []const u8 {
            return p.screen.runtime.readNode(t.cells[row].zone).?.p.text.?.tint;
        }
        fn press(d: *Dev, c: *host.app.Context, x: f32, y: f32) !void {
            try std.testing.expect(try d.consume(c, .{ .pointer_down = .{ .x = x, .y = y } }));
            try std.testing.expect(try d.consume(c, .{ .pointer_up = .{ .position = .{ .x = x, .y = y } } }));
        }
    };
    const threads, const rows = tab.treeRects();
    const visible: usize = @intFromFloat(rows.h / 16);
    try std.testing.expect(visible >= 4 and visible < 74);
    const row_x = rows.x + 20;
    const rowY = struct {
        fn at(box: anytype, row: usize) f32 {
            return box.y + 16 * @as(f32, @floatFromInt(row)) + 8;
        }
    }.at;
    try std.testing.expectEqual(@as(u8, 0), tab.lane);
    // frame, a, a's children (c before b, by total), then the leaves: the first two depths are open.
    try std.testing.expectEqual(@as(usize, 74), tab.flat_len);
    try std.testing.expectEqualStrings("ct.a", Probe.name(tab, 1));
    try std.testing.expectEqualStrings("ct.c", Probe.name(tab, 2));

    // Hovering a row lights its name.
    try std.testing.expect(try dev.consume(&ctx, .{ .hover = .{ .x = row_x, .y = rowY(rows, 2) } }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("#6AA5F2", Probe.zoneTint(tab, panel, 2));
    try std.testing.expectEqualStrings("#D8DBE2", Probe.zoneTint(tab, panel, 1));
    try std.testing.expect(try dev.consume(&ctx, .{ .hover = .{ .x = row_x, .y = rowY(rows, 3) } }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("#D8DBE2", Probe.zoneTint(tab, panel, 2));
    try std.testing.expectEqualStrings("#6AA5F2", Probe.zoneTint(tab, panel, 3));

    // Collapsing `a` hides its two children.
    try Probe.press(&dev, &ctx, row_x, rowY(rows, 1));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 72), tab.flat_len);
    try std.testing.expect(!Probe.shows(tab, "ct.c"));
    // A newer frame where `a` moved in time and sorts second: it stays collapsed, by its name path.
    pinCallFrame(tab, 2, 50, true);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 73), tab.flat_len);
    try std.testing.expectEqualStrings("ct.big", Probe.name(tab, 1));
    try std.testing.expectEqualStrings("ct.a", Probe.name(tab, 2));
    try std.testing.expect(!Probe.shows(tab, "ct.c") and !Probe.shows(tab, "ct.b"));
    try Probe.press(&dev, &ctx, row_x, rowY(rows, 2));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 75), tab.flat_len);
    try std.testing.expectEqualStrings("ct.c", Probe.name(tab, 3));

    // Wheel down (SDL dy < 0) stops at the last full page, wheel up at the top, even between draws.
    const last = tab.flat_len - visible;
    for (0..40) |_| {
        try std.testing.expect(try dev.consume(&ctx, .{ .wheel = .{ .position = .{ .x = row_x, .y = rowY(rows, 1) }, .dx = 0, .dy = -1 } }));
        try std.testing.expect(tab.tree_offset <= last);
    }
    try std.testing.expectEqual(last, tab.tree_offset);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(last, tab.tree_offset);
    for (0..40) |_| try std.testing.expect(try dev.consume(&ctx, .{ .wheel = .{ .position = .{ .x = row_x, .y = rowY(rows, 1) }, .dx = 0, .dy = 1 } }));
    try std.testing.expectEqual(@as(usize, 0), tab.tree_offset);
    try dev.boundary(&ctx, dt);

    // The second thread label shows the worker's tree; the first brings the main thread back.
    try Probe.press(&dev, &ctx, threads.x + 4, rowY(threads, 1));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u8, 1), tab.lane);
    try std.testing.expectEqual(@as(usize, 2), tab.flat_len);
    try std.testing.expectEqualStrings("ct.job", Probe.name(tab, 0));
    try Probe.press(&dev, &ctx, threads.x + 4, rowY(threads, 0));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u8, 0), tab.lane);
    try std.testing.expectEqual(@as(usize, 75), tab.flat_len);
}

test "devtools panel World window pages a table of 5000 rows, follows live values and edits through the console" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev world", 1280, 900, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 1280, 900 }, .window = .{ 1280, 900 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev world" }).input_policy),
        .origin = 0,
        .gpa = counter.allocator(),
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();

    const gk_world = @import("gk_world");
    const Crate = struct { hp: u16 = 10, alive: bool = true };
    const World = struct { wave: u32 = 3, crates: gk_world.Table(Crate, 5000) = .{} };
    const world = try std.testing.allocator.create(World);
    defer std.testing.allocator.destroy(world);
    world.* = .{};
    for (0..5000) |i| _ = try world.crates.add(.{ .hp = @intCast(i % 100) });

    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    dev.commands.world = world_source.of(World, world);
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    const world_at: usize = @intFromEnum(windows.Win.world);
    panel.set.show(world_at);
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    const view = &panel.world_view;
    try std.testing.expect(view.visible_rows > 4);
    // The World's own children: the fields, never a row per table row.
    try std.testing.expectEqual(@as(u32, 2), view.total);
    try std.testing.expectEqualStrings(".wave", view.shown(0).entry.suffixText());
    try std.testing.expectEqualStrings("3", view.shown(0).entry.valueText());
    try std.testing.expectEqualStrings("wave", view.shown(0).pathText());

    // Into the table: one page of rows, and the range says how many there are.
    view.goTo("crates");
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 5000), view.total);
    try std.testing.expect(view.shown(0).visible);
    try std.testing.expectEqualStrings("crates#0@1", view.shown(0).pathText());
    const warm = counter.alloc_index;
    counter.fail_index = warm;
    view.page(1);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("#" ++ "", view.shown(0).entry.suffixText()[0..1]);
    try std.testing.expectEqual(view.visible_rows, @as(usize, @intCast(view.offset)));
    // A live value follows the World with no allocation.
    view.goTo("wave");
    world.wave = 9;
    try dev.boundary(&ctx, dt);
    view.goTo("");
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("9", view.shown(0).entry.valueText());
    // A node that goes away returns to its parent.
    view.goTo("crates#4999");
    try dev.boundary(&ctx, dt);
    _ = world.crates.remove(world.crates.idAt(4999).?);
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("crates", view.current());
    // The reason stays on screen across frames until the user navigates.
    try std.testing.expect(view.lost_len != 0);
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(view.lost_len != 0);
    try std.testing.expectEqual(view.lost_len, view.note_len);
    // Paging and scrolling are navigation too: they clear it.
    view.page(1);
    try std.testing.expectEqual(@as(usize, 0), view.lost_len);
    view.lost_len = 1;
    view.scroll(1);
    try std.testing.expectEqual(@as(usize, 0), view.lost_len);
    view.goTo("crates");
    try std.testing.expectEqual(@as(usize, 0), view.lost_len);
    // A table that shrank under the page lands on its real last page.
    view.goTo("crates");
    try dev.boundary(&ctx, dt);
    view.offset = 100_000;
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    const rows: u32 = @intCast(view.visible_rows);
    try std.testing.expectEqual((view.total - 1) / rows * rows, view.offset);

    // A bool flips through the console's `set`, which runs at the next boundary.
    view.goTo("crates#1");
    try dev.boundary(&ctx, dt);
    var alive: ?usize = null;
    for (0..view.visible_rows) |i| {
        if (std.mem.eql(u8, view.shown(i).entry.suffixText(), ".alive")) alive = i;
    }
    try std.testing.expect(alive != null);
    try panel.worldAction(&dev, .{ .row = alive.? });
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(!(world.crates.read(world.crates.idAt(1).?).?.alive));
}

const GameState = struct {
    speed: f32 = 1,
    lives: u32 = 3,
    god: bool = false,
    clicks: u32 = 0,
    runs: u32 = 0,
    extra: u32 = 0,
    /// `lives` as the game saw it when the button's click reached it.
    lives_at_click: u32 = 0,
};

fn drawGame(g: *GameState, rows: *host.devtools.Rows) void {
    g.runs += 1;
    rows.text("runs {d}", .{g.runs});
    rows.value("speed", &g.speed);
    rows.value("lives", &g.lives);
    rows.value("god", &g.god);
    if (rows.button("Spawn")) {
        g.clicks += 1;
        g.lives_at_click = g.lives;
    }
    for (0..g.extra) |i| rows.text("extra {d}", .{i});
}

fn drawCrowded(g: *GameState, rows: *host.devtools.Rows) void {
    g.runs += 1;
    for (0..10) |i| rows.text("line {d}", .{i});
}

/// A drag with the pointer through the dev tools' own event path, ending where `to` is (held there when `release` is false).
fn dragVia(dev: *Dev, ctx: *host.app.Context, from: host.input.Vec2, to: host.input.Vec2, release: bool) !void {
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_down = from }));
    // Out to the middle first: a short move stays under the drag slop.
    const middle: host.input.Vec2 = .{ .x = 480, .y = 330 };
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_move = .{ .position = middle } }));
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_move = .{ .position = to } }));
    if (release) try std.testing.expect(try dev.consume(ctx, .{ .pointer_up = .{ .position = to } }));
}

fn press(dev: *Dev, ctx: *host.app.Context, panel: *@import("panel.zig").Panel, node: @import("gk_ui").host.Id) !void {
    const rect = (try panel.screen.read(node)).rect;
    const point: host.input.Vec2 = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_down = point }));
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_up = .{ .position = point } }));
}

test "devtools panel game window shows the callback's rows, writes edits and queues a button click, with no warm allocation" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev game window", 960, 640, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev game window" }).input_policy),
        .origin = 0,
        .gpa = counter.allocator(),
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();

    var game: GameState = .{};
    var crowded: GameState = .{};
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try dev.window("game", .{ .title = "Game", .rows = 6 }, &game, drawGame);
    try dev.window("crowded", .{ .title = "Crowded", .rows = 3 }, &crowded, drawCrowded);
    try std.testing.expectError(error.DuplicateWindow, dev.window("game", .{}, &game, drawGame));
    try std.testing.expectError(error.DuplicateWindow, dev.window("tunables", .{}, &game, drawGame));
    try std.testing.expectError(error.InvalidWindowName, dev.window("bad name", .{}, &game, drawGame));
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    try std.testing.expectError(error.TooLate, dev.window("late", .{}, &game, drawGame));
    const game_at = windows.count;
    const crowded_at = windows.count + 1;
    // Game windows start closed, and a callback never runs while its window is closed.
    try std.testing.expect(!panel.set.open(game_at));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 0), game.runs);

    panel.set.show(game_at);
    panel.set.show(crowded_at);
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 1), game.runs);
    try std.testing.expectEqual(@as(u32, 1), crowded.runs);
    const g = &dev.game_windows[0];
    try std.testing.expectEqual(@as(usize, 5), g.rows.len);
    const view = &panel.game_views[0];
    try std.testing.expectEqual(@as(usize, 5), view.shown);
    try std.testing.expectEqualStrings("runs 1", view.props[0].value.string);

    // Warm: from here on every allocation fails, so a second of boundaries and everything below allocate nothing.
    counter.fail_index = counter.alloc_index;
    for (0..60) |_| try dev.boundary(&ctx, dt);
    // A second at 60 Hz is about ten runs on the 0.1 s interval, a few more than the frames the window was shown for.
    try std.testing.expect(game.runs >= 9 and game.runs <= 12);
    try std.testing.expectEqual(@as(usize, 5), view.shown);

    // The Crowded window is open too, offset from this one: this one comes to the front for its rows' presses.
    panel.set.raise(game_at);
    try dev.boundary(&ctx, dt);
    // A bool row: a press on its check box writes the game's value at the next boundary.
    const god_row = panel.controls.propRowNode(view.grid, 3).?;
    try press(&dev, &ctx, panel, panel.screen.runtime.findFrom(god_row, "Check").?);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(game.god);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(view.props[3].value.bool);

    // A button row: the click reaches the callback once, on the run after it.
    const spawn_row = panel.controls.propRowNode(view.grid, 4).?;
    try press(&dev, &ctx, panel, panel.screen.runtime.findFrom(spawn_row, "Pick").?);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 1), game.clicks);
    for (0..30) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 1), game.clicks);

    // A change of the game's own value shows without a rebuild of the grid.
    game.lives = 7;
    for (0..8) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i64, 7), view.props[2].value.int);

    // An edit and a click in the same frame: the edit is written first, so the click sees the new value.
    const lives_node = panel.screen.runtime.findFrom(panel.controls.propRowNode(view.grid, 2).?, "Num1").?;
    const lives_rect = (try panel.screen.read(lives_node)).rect;
    const lives_from: host.input.Vec2 = .{ .x = lives_rect.x + lives_rect.w / 2, .y = lives_rect.y + lives_rect.h / 2 };
    const lives_to: host.input.Vec2 = .{ .x = lives_from.x + 80, .y = lives_from.y };
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = lives_from }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_move = .{ .position = lives_to } }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = lives_to } }));
    const clicks_before = game.clicks;
    try press(&dev, &ctx, panel, panel.screen.runtime.findFrom(panel.controls.propRowNode(view.grid, 4).?, "Pick").?);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 17), game.lives);
    try std.testing.expectEqual(clicks_before + 1, game.clicks);
    try std.testing.expectEqual(@as(u32, 17), game.lives_at_click);
    game.lives = 3;
    for (0..8) |_| try dev.boundary(&ctx, dt);

    // A window with more rows than its capacity ends in a note, and the panel shows exactly the capacity.
    const crowded_view = &panel.game_views[1];
    try std.testing.expectEqual(@as(usize, 3), crowded_view.shown);
    try std.testing.expectEqualStrings("line 0", crowded_view.props[0].value.string);
    try std.testing.expectEqualStrings("8 more rows not shown", crowded_view.props[2].value.string);

    // A row reshape (a row appears, then goes) rebuilds the grid without allocating.
    game.extra = 1;
    for (0..4) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 6), view.shown);
    try std.testing.expectEqualStrings("extra 0", view.props[5].value.string);
    game.extra = 0;
    for (0..8) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 5), view.shown);

    // The first tab group: the Crowded window dropped on the title bar of the game window.
    const set = &panel.set;
    const gr = set.items[game_at].state.rect;
    const cr = set.items[crowded_at].state.rect;
    set.raise(crowded_at);
    try dragVia(&dev, &ctx, .{ .x = cr.x + 24, .y = cr.y + 10 }, .{ .x = gr.x + 24, .y = gr.y + 10 }, true);
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(usize, 2), set.tabCount(game_at));
    try std.testing.expect(set.items[crowded_at].state.active and !set.open(game_at));
    try std.testing.expect((try panel.screen.read(panel.tabs_root[crowded_at])).visible);
    try std.testing.expect(!(try panel.screen.read(panel.ids.win[game_at])).visible);
    // A press on the other tab shows it, through the dev tools' event path, and the game never sees it.
    const tab = set.tabRect(game_at, 0);
    const tab_point: host.input.Vec2 = .{ .x = tab.x + 10, .y = tab.y + 8 };
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = tab_point }));
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = tab_point } }));
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expect(set.items[game_at].state.active and set.open(game_at) and !set.open(crowded_at));

    // The first drop highlight, held over the left edge, then the first dock.
    // (A tab dragged out of its group docks alone, so the group dissolves.)
    const first = set.tabRect(game_at, 0);
    try dragVia(&dev, &ctx, .{ .x = first.x + first.w / 2, .y = first.y + 8 }, .{ .x = 5, .y = 330 }, false);
    for (0..2) |_| try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.drop_shown != null);
    try std.testing.expect((try panel.screen.read(panel.ids.drop_preview)).visible);
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = 5, .y = 330 } } }));
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.drop_shown == null);
    try std.testing.expectEqual(kit_window.Dock.left, set.items[game_at].state.dock);
    try std.testing.expectEqual(kit_window.Dock.float, set.items[crowded_at].state.dock);
    try std.testing.expectEqual(@as(usize, 1), set.tabCount(game_at));
    // A press in the free middle reaches the game; one on the docked windows does not.
    try std.testing.expect(!try dev.consume(&ctx, .{ .pointer_down = .{ .x = 600, .y = 200 } }));
    _ = try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = 600, .y = 200 } } });
    const docked = set.items[game_at].state.rect;
    try std.testing.expect(try dev.consume(&ctx, .{ .pointer_down = .{ .x = docked.x + 40, .y = docked.y + docked.h / 2 } }));
    _ = try dev.consume(&ctx, .{ .pointer_up = .{ .position = .{ .x = docked.x + 40, .y = docked.y + docked.h / 2 } } });

    // Closing both stops their callbacks.
    set.hide(game_at);
    set.hide(crowded_at);
    for (0..3) |_| try dev.boundary(&ctx, dt);
    const runs = game.runs;
    const crowded_runs = crowded.runs;
    for (0..30) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(runs, game.runs);
    try std.testing.expectEqual(crowded_runs, crowded.runs);
}

const Numbers = struct {
    const Mode = enum { calm, busy, rush };
    count: i32 = 5,
    ratio: f32 = 0.5,
    big: u32 = 100,
    score: i64 = 1,
    mode: Mode = .calm,
    drift: f32 = 3,
    level: i32 = -7,
};

fn drawNumbers(n: *Numbers, rows: *host.devtools.Rows) void {
    rows.valueIn("Count", &n.count, .{ .min = 0, .max = 10 });
    rows.valueIn("Ratio", &n.ratio, .{ .min = -1, .max = 1 });
    rows.value("Big", &n.big);
    rows.value("Score", &n.score);
    rows.value("Mode", &n.mode);
    rows.value("Drift", &n.drift);
    rows.value("Level", &n.level);
}

/// Presses the field, drags it `dx` pixels and lets go: a scrub through the grid's own number field.
fn scrub(dev: *Dev, ctx: *host.app.Context, panel: *@import("panel.zig").Panel, row: u32, dx: f32) !void {
    const node = panel.screen.runtime.findFrom(panel.controls.propRowNode(panel.game_views[0].grid, row).?, "Num1").?;
    const rect = (try panel.screen.read(node)).rect;
    const from: host.input.Vec2 = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    const to: host.input.Vec2 = .{ .x = from.x + dx, .y = from.y };
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_down = from }));
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_move = .{ .position = .{ .x = from.x + dx / 2, .y = from.y } } }));
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_move = .{ .position = to } }));
    try std.testing.expect(try dev.consume(ctx, .{ .pointer_up = .{ .position = to } }));
}

test "devtools panel game window numbers: scrubbing stops at the range, typing is exact up to 64 bits, enums pick first and last" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev game numbers", 960, 640, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev game numbers" }).input_policy),
        .origin = 0,
        .gpa = std.testing.allocator,
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();
    var numbers: Numbers = .{};
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try std.testing.expectError(error.NoToggleKey, dev.setToggleKeys(&.{}));
    try dev.window("numbers", .{ .title = "Numbers", .rows = 7 }, &numbers, drawNumbers);
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    panel.set.show(windows.count);
    for (0..4) |_| try dev.boundary(&ctx, dt);

    // Integer with a range: a scrub far either way stops at the ends, written exactly.
    try scrub(&dev, &ctx, panel, 0, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i32, 10), numbers.count);
    try scrub(&dev, &ctx, panel, 0, -4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i32, 0), numbers.count);
    // Float with a range.
    try scrub(&dev, &ctx, panel, 1, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(f32, 1), numbers.ratio);
    try scrub(&dev, &ctx, panel, 1, -4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(f32, -1), numbers.ratio);
    // Integers with no range are not held to 100000: a scrub goes past it.
    try scrub(&dev, &ctx, panel, 2, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(u32, 600), numbers.big);
    // A signed integer and a float with no range scrub by their step from where they are, not to the ends of the type.
    try scrub(&dev, &ctx, panel, 3, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i64, 501), numbers.score);
    try scrub(&dev, &ctx, panel, 6, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i32, 493), numbers.level);
    try scrub(&dev, &ctx, panel, 6, -8000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i32, -507), numbers.level);
    try scrub(&dev, &ctx, panel, 5, 4000);
    try dev.boundary(&ctx, dt);
    try std.testing.expectApproxEqAbs(@as(f32, 53), numbers.drift, 0.01);

    // Typed values: past the old default range, and an integer no 32-bit float holds.
    const enter: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_RETURN, .key = sdl.SDLK_RETURN, .repeat = false } };
    const typed = [_]struct { row: u32, text: []const u8 }{ .{ .row = 2, .text = "250000" }, .{ .row = 2, .text = "1073741824" }, .{ .row = 3, .text = "4611686018427387905" } };
    for (typed) |t| {
        const node = panel.screen.runtime.findFrom(panel.controls.propRowNode(panel.game_views[0].grid, t.row).?, "Num1").?;
        try press(&dev, &ctx, panel, node);
        try std.testing.expect(panel.editing_game != null);
        panel.game_edit.setValue(t.text);
        try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &enter }));
        for (0..3) |_| try dev.boundary(&ctx, dt);
    }
    try std.testing.expectEqual(@as(u32, 1073741824), numbers.big);
    try std.testing.expectEqual(@as(i64, 4611686018427387905), numbers.score);
    // A value the range does not allow is clamped when typed, too.
    const node = panel.screen.runtime.findFrom(panel.controls.propRowNode(panel.game_views[0].grid, 0).?, "Num1").?;
    try press(&dev, &ctx, panel, node);
    panel.game_edit.setValue("99");
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &enter }));
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(i32, 10), numbers.count);

    // An enum: Down opens the list and walks to the last name; opened again, Up walks back to the first.
    const down: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_DOWN, .key = sdl.SDLK_DOWN, .repeat = false } };
    const up: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_UP, .key = sdl.SDLK_UP, .repeat = false } };
    const drop = panel.screen.runtime.findFrom(panel.controls.propRowNode(panel.game_views[0].grid, 4).?, "Drop").?;
    try std.testing.expect(try panel.controls.focus(drop));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &enter }));
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(Numbers.Mode.rush, numbers.mode);
    try std.testing.expect(try panel.controls.focus(drop));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &down }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &up }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &up }));
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &enter }));
    for (0..3) |_| try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(Numbers.Mode.calm, numbers.mode);
}

const world_source = @import("world_source.zig");
const kit_window = @import("gk_ui_controls").window;
const windows = @import("windows.zig");

test "devtools panel console lists ranked hints while typing, Tab takes one and Enter runs it, with no warm allocation" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev hints", 1280, 900, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 1280, 900 }, .window = .{ 1280, 900 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev hints" }).input_policy),
        .origin = 0,
        .gpa = counter.allocator(),
        .tune_file = path[0..path_len],
    };
    defer ctx.agent.deinit();

    const Game = struct {
        const Mode = enum { warm, cold };
        picked: ?Mode = null,
        fn spawnFoe(g: *@This(), mode: Mode) void {
            g.picked = mode;
        }
        fn noop(_: *@This()) void {}
    };
    var game: Game = .{};
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try dev.command("spawn_foe", Game.spawnFoe, &game, .{ .doc = "Spawn a foe.", .args = &.{"mode"} });
    // A usage line as long as the console keeps (160 bytes): its row must have been reserved at the start.
    try dev.command("long_doc", Game.noop, &game, .{ .doc = "A command whose one-line description is as long as the console's usage line allows, so the hint row that shows it has to be reserved for the longest text and never grow while the player types" });
    try dev.attach(&ctx);
    defer dev.detach(&ctx);
    dev.panel_open = true;
    const dt = 1.0 / 60.0;
    try dev.boundary(&ctx, dt);
    const panel = dev.panel.?;
    const console_at: usize = @intFromEnum(windows.Win.console);
    panel.set.show(console_at);
    panel.focus_request = .prompt;
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.prompt.isFocused());

    try std.testing.expect(try dev.consume(&ctx, .{ .text = "spawn_foe " }));
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.hint_view.shown);
    try std.testing.expectEqual(@as(usize, 2), panel.hints.count);
    try std.testing.expect(std.mem.startsWith(u8, panel.hints.usage(), "spawn_foe mode:"));
    try std.testing.expect(try dev.consume(&ctx, .{ .text = "C" }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("cold", panel.hints.items[0]);

    // Frames with the list showing and unchanged allocate nothing, and neither do keystrokes that change it, the longest
    // usage line included.
    const warm = counter.alloc_index;
    for (0..4) |_| try dev.boundary(&ctx, dt);
    try std.testing.expect(try dev.consume(&ctx, .{ .text = "o" }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("cold", panel.hints.items[0]);
    panel.prompt.setValue("long_doc ");
    try dev.boundary(&ctx, dt);
    try std.testing.expect(panel.hints.usage().len >= 150);
    panel.prompt.setValue("spawn_foe Co");
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("cold", panel.hints.items[0]);
    try std.testing.expectEqual(warm, counter.alloc_index);

    const tab: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_TAB, .key = sdl.SDLK_TAB, .repeat = false } };
    try std.testing.expect(try dev.consume(&ctx, .{ .sdl = &tab }));
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqualStrings("spawn_foe cold ", panel.prompt.value());

    // Enter runs the line and clears the list.
    try std.testing.expect(try dev.consume(&ctx, .{ .key = .{ .key = .enter, .shift = false, .ctrl = false, .alt = false, .repeat = false } }));
    try dev.boundary(&ctx, dt);
    try dev.boundary(&ctx, dt);
    try std.testing.expectEqual(@as(?Game.Mode, .cold), game.picked);
    try std.testing.expect(!panel.hint_view.shown);
}

test "devtools panel the mark key is consumed while the tools are hidden and the next boundary saves a mark" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "overrides.json", &path);
    host.agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Dev mark", 640, 480, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try host.gpu.Device.init();
    defer device.deinit();
    var out_dir: [128]u8 = undefined;
    var ctx: host.app.Context = .{
        .window = window,
        .device = device,
        .metrics = .{ .pixels = .{ 640, 480 }, .window = .{ 640, 480 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
        .pointer = .init((host.app.Config{ .title = "Dev mark" }).input_policy),
        .origin = 0,
        .gpa = std.testing.allocator,
        .tune_file = path[0..path_len],
    };
    ctx.agent.out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path});
    ctx.agent.out_explicit = true;
    defer ctx.agent.deinit();
    var dev: Dev = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try dev.attach(&ctx);
    defer dev.detach(&ctx);

    const down: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_F8, .key = sdl.SDLK_F8, .repeat = false } };
    const up: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_UP, .scancode = sdl.SDL_SCANCODE_F8, .key = sdl.SDLK_F8, .repeat = false } };
    try std.testing.expect(!dev.visible());
    try std.testing.expect(try dev.consumeKey(&ctx, &down, .{ .sdl = &down }));
    try std.testing.expect(dev.mark_pending);
    try std.testing.expect(try dev.consumeKey(&ctx, &up, .{ .sdl = &up }));
    try dev.boundary(&ctx, 1.0 / 60.0);
    try std.testing.expect(!dev.mark_pending);
    try std.testing.expect(std.mem.startsWith(u8, dev.commands.recent(0), "mark saved: "));
    try std.testing.expect(ctx.agent.shot_pending);
    // `Options.mark_key = null` turns the key off: F8 goes to the game.
    dev.mark_key = null;
    try std.testing.expect(!try dev.consumeKey(&ctx, &down, .{ .sdl = &down }));
    try std.testing.expect(!dev.mark_pending);
}

/// A dev tools panel in the touch layout on a 960x640 surface, a finger as the pointer, and a tiny World to tap.
const TouchBed = struct {
    const Crate = struct { hp: u16 = 10 };
    const World = struct { wave: u32 = 3, crates: @import("gk_world").Table(Crate, 8) = .{} };

    temp: std.testing.TmpDir,
    path: [std.fs.max_path_bytes]u8 = undefined,
    window: *sdl.SDL_Window = undefined,
    device: host.gpu.Device = undefined,
    ctx: host.app.Context = undefined,
    dev: Dev = .{},
    world: World = .{},

    fn init(bed: *TouchBed, scale: f32) !void {
        const io = std.testing.io;
        bed.* = .{ .temp = std.testing.tmpDir(.{}) };
        errdefer bed.temp.cleanup();
        try bed.temp.dir.writeFile(io, .{ .sub_path = "overrides.json", .data = "{}" });
        const path_len = try bed.temp.dir.realPathFile(io, "overrides.json", &bed.path);
        host.agent.applyHeadless();
        try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
        errdefer sdl.SDL_Quit();
        bed.window = sdl.SDL_CreateWindow("Dev panel touch", 960, 640, 0) orelse return error.TestWindow;
        errdefer sdl.SDL_DestroyWindow(bed.window);
        bed.device = try host.gpu.Device.init();
        errdefer bed.device.deinit();
        bed.ctx = .{
            .window = bed.window,
            .device = bed.device,
            .metrics = .{ .pixels = .{ 960, 640 }, .window = .{ 960, 640 }, .safe = @splat(0), .pixel_density = 1, .display_scale = 1 },
            .pointer = .init((host.app.Config{ .title = "Dev panel touch" }).input_policy),
            .origin = 0,
            .gpa = std.testing.allocator,
            .tune_file = bed.path[0..path_len],
            .pointer_device = .touch,
        };
        try bed.dev.init(bed.ctx.gpa, .{});
        errdefer bed.dev.deinit();
        _ = try bed.world.crates.add(.{});
        bed.dev.commands.world = world_source.of(World, &bed.world);
        try bed.dev.attach(&bed.ctx);
        bed.dev.touch_ui = .always;
        bed.dev.touch_scale = scale;
        bed.dev.panel_open = true;
        try bed.dev.boundary(&bed.ctx, dt);
    }

    fn deinit(bed: *TouchBed) void {
        bed.dev.detach(&bed.ctx);
        bed.dev.deinit();
        bed.ctx.agent.deinit();
        bed.device.deinit();
        sdl.SDL_DestroyWindow(bed.window);
        sdl.SDL_Quit();
        bed.temp.cleanup();
    }

    const dt = 1.0 / 60.0;

    /// A tap at the middle of a node, in device pixels.
    fn tap(bed: *TouchBed, node: anytype) !void {
        const panel = bed.dev.panel.?;
        const rect = (try panel.screen.read(node)).rect;
        const at: host.input.Vec2 = .{ .x = (rect.x + rect.w / 2) * panel.zoom, .y = (rect.y + rect.h / 2) * panel.zoom };
        try std.testing.expect(try bed.dev.consume(&bed.ctx, .{ .pointer_down = at }));
        try std.testing.expect(try bed.dev.consume(&bed.ctx, .{ .pointer_up = .{ .position = at } }));
        try bed.dev.boundary(&bed.ctx, dt);
    }
};

test "devtools panel touch: the keyboard squeezes what is drawn and hit-tested, never the layout the user arranged" {
    var bed: TouchBed = undefined;
    try bed.init(1);
    defer bed.deinit();
    const ctx = &bed.ctx;
    const dev = &bed.dev;
    const panel = dev.panel.?;
    const Pointer = host.input.Vec2;

    // The user arranged the Tunables window low on the screen.
    panel.set.customized = true;
    const tunables = &panel.set.items[@intFromEnum(windows.Win.tunables)];
    tunables.state.rect = .{ .x = 300, .y = 260, .w = 320, .h = 300 };
    const arranged = tunables.state.rect;
    var calm: [windows.max_write_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&calm);
    try panel.writeLayout(&w);
    const saved = try std.testing.allocator.dupe(u8, w.buffered());
    defer std.testing.allocator.free(saved);

    // The keyboard takes 300 of the 640 pixels: the canvas is the 340 above it, and the window is pulled inside.
    ctx.keyboard_inset = 300;
    try dev.boundary(ctx, TouchBed.dt);
    try std.testing.expectEqual(@as(f32, 340), panel.canvas[1]);
    const squeezed = tunables.state.rect;
    try std.testing.expect(squeezed.y + squeezed.h <= 340.01);
    try std.testing.expect(!std.meta.eql(arranged, squeezed));
    // A press on the clamped window, and one on the status bar that now sits just above the keyboard, are the dev tools'.
    const on_window: Pointer = .{ .x = squeezed.x + squeezed.w / 2, .y = squeezed.y + 20 };
    try std.testing.expect(dev.overUi(on_window));
    try std.testing.expect(dev.overUi(.{ .x = 5, .y = 335 }));
    // Saving while the keyboard is up writes the layout from before, not the squeezed one.
    var squeezed_bytes: [windows.max_write_bytes]u8 = undefined;
    w = .fixed(&squeezed_bytes);
    try panel.writeLayout(&w);
    try std.testing.expectEqualStrings(saved, w.buffered());

    // The keyboard goes: the rectangle is back where the user put it, and the saved layout never changed.
    ctx.keyboard_inset = 0;
    try dev.boundary(ctx, TouchBed.dt);
    try std.testing.expectEqual(@as(f32, 640), panel.canvas[1]);
    try std.testing.expect(std.meta.eql(arranged, tunables.state.rect));
    w = .fixed(&squeezed_bytes);
    try panel.writeLayout(&w);
    try std.testing.expectEqualStrings(saved, w.buffered());

    // A window the user moves while the keyboard is up stays where it was put.
    ctx.keyboard_inset = 300;
    try dev.boundary(ctx, TouchBed.dt);
    tunables.state.rect.x = 10;
    const moved = tunables.state.rect;
    ctx.keyboard_inset = 0;
    try dev.boundary(ctx, TouchBed.dt);
    try std.testing.expect(std.meta.eql(moved, tunables.state.rect));
}

test "devtools panel touch: a finger tap on a Console chip and on a World row acts as a click" {
    var bed: TouchBed = undefined;
    try bed.init(2);
    defer bed.deinit();
    const dev = &bed.dev;
    const panel = dev.panel.?;
    const console_at: usize = @intFromEnum(windows.Win.console);
    const world_at: usize = @intFromEnum(windows.Win.world);

    // The Console: a tap on a severity chip toggles it, as a click does.
    panel.set.show(console_at);
    try dev.boundary(&bed.ctx, TouchBed.dt);
    try dev.boundary(&bed.ctx, TouchBed.dt);
    const before = panel.log_view.severities;
    try bed.tap(panel.log_view.chips[0]);
    try std.testing.expect(panel.log_view.severities != before);

    // The World: a tap on a branch row goes into it.
    panel.set.show(world_at);
    try dev.boundary(&bed.ctx, TouchBed.dt);
    try dev.boundary(&bed.ctx, TouchBed.dt);
    const view = &panel.world_view;
    try std.testing.expectEqualStrings("", view.current());
    var branch: ?usize = null;
    for (0..view.visible_rows) |i| if (view.shown(i).visible and view.shown(i).entry.kind != .leaf) {
        branch = i;
    };
    try std.testing.expect(branch != null);
    try bed.tap(view.rows[branch.?].root);
    try std.testing.expect(view.current().len != 0);
}
