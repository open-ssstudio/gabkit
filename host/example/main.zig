const std = @import("std");
const host = @import("gk_host");
const Scene = @import("scene").Scene;
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;

var process: std.process.Init = undefined;
var allocator: std.mem.Allocator = undefined;
var benchmark_frames: u16 = 0;
var uncached = false;

pub fn main(init: std.process.Init) !void {
    process = init;
    allocator = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if ((args.len == 6 or args.len == 7) and std.mem.eql(u8, args[4], "--benchmark")) {
        uncached = args.len == 7;
        if (uncached and !std.mem.eql(u8, args[6], "--uncached")) return error.InvalidArguments;
        benchmark_frames = try std.fmt.parseInt(u16, args[5], 10);
        if (benchmark_frames == 0) return error.InvalidArguments;
        Game.config.width = 1080;
        Game.config.height = 2160;
    } else if (args.len < 4 or args.len > 5) {
        std.debug.print("usage: host-example <resss02.uib> <asset base> <font asset root> [screenshot.png | --benchmark FRAMES [--uncached]]\n", .{});
        if (args.len == 1) return;
        return error.InvalidArguments;
    }
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

const Game = struct {
    pub var config: host.app.Config = .{ .title = "GabKit Forge", .width = 450, .height = 900 };

    drawer: gpu.Drawer,
    scene: Scene,
    page: ui.tree.Id,
    home: f32,
    scroll: f32 = 0,
    drag_start: f32 = 0,
    pressed: ?ui.tree.Id = null,
    selected: ?ui.tree.Id = null,
    capture: ?[:0]const u8 = null,
    last_frame: ?u64 = null,
    frame_ns: u64 = 0,
    presented: u32 = 0,
    timings: []u64,
    immediate: bool = false,

    const warm_frames = 24;

    pub fn init(self: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        self.drawer = try gpu.Drawer.init(allocator, ctx.device, .{});
        errdefer self.drawer.deinit();
        try self.scene.init(process, allocator, std.mem.span(args[1]), "Forge", std.mem.span(args[3]), std.mem.span(args[2]), ctx.metrics.pixels, null);
        errdefer self.scene.deinit(&self.drawer);
        self.scene.uncached = uncached;
        const tree = &self.scene.screen.runtime;
        self.page = tree.find("Page") orelse return error.MissingForgePage;
        self.home = tree.readNode(self.page).?.p.offset[1];
        self.scroll = 0;
        self.drag_start = 0;
        self.pressed = null;
        self.selected = null;
        self.capture = if (args.len == 5) std.mem.span(args[4]) else null;
        self.last_frame = null;
        self.frame_ns = 0;
        self.presented = 0;
        if (benchmark_frames != 0 and
            (!sdl.SDL_SetWindowResizable(ctx.window, false) or
                !sdl.SDL_SetWindowSize(ctx.window, config.width, config.height))) return error.WindowMetrics;
        self.timings = try allocator.alloc(u64, benchmark_frames);
        self.immediate = self.timings.len != 0 and
            sdl.SDL_WindowSupportsGPUPresentMode(ctx.device.handle, ctx.window, sdl.SDL_GPU_PRESENTMODE_IMMEDIATE) and
            sdl.SDL_SetGPUSwapchainParameters(ctx.device.handle, ctx.window, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR, sdl.SDL_GPU_PRESENTMODE_IMMEDIATE);
    }

    pub fn event(self: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .background => self.last_frame = null,
            .pointer_down => |p| {
                self.drag_start = self.scroll;
                self.pressed = self.hit(ctx, p);
                ctx.pointer.handled = self.pressed != null;
            },
            .pointer_move => |p| if (ctx.pointer.isMoved()) {
                try self.setScroll(self.drag_start + p.direction.y / self.scene.screen.runtime.scale);
            },
            .pointer_up => |p| {
                const released = self.hit(ctx, p.position);
                if (p.type == .tap and self.pressed == released) self.selected = released;
                self.pressed = null;
            },
            .pointer_cancel => self.pressed = null,
            .back => ctx.stop = true,
            .sdl => |ev| {
                if (ev.type == sdl.SDL_EVENT_MOUSE_WHEEL) try self.setScroll(self.scroll + ev.wheel.y * 60);
                if (ev.type == sdl.SDL_EVENT_KEY_DOWN and ev.key.key == sdl.SDLK_ESCAPE) ctx.stop = true;
            },
            else => {},
        }
    }

    fn hit(self: *Game, ctx: *host.app.Context, p: host.input.Vec2) ?ui.tree.Id {
        const screen = &self.scene.screen;
        screen.view = ctx.metrics.apply(&screen.runtime);
        return screen.hitTest(p.x, p.y, null) catch null;
    }

    fn setScroll(self: *Game, y: f32) !void {
        self.scroll = std.math.clamp(y, -420, 0);
        try self.scene.screen.node(self.page).set(.y, self.home + self.scroll);
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(self: *Game, ctx: *host.app.Context, _: f32) !void {
        const now = sdl.SDL_GetTicksNS();
        if (self.last_frame) |last| {
            const elapsed = now - last;
            self.frame_ns = if (self.frame_ns == 0) elapsed else (7 * self.frame_ns + elapsed) / 8;
        }
        self.last_frame = now;
        const tree = &self.scene.screen.runtime;
        self.scene.screen.view = ctx.metrics.apply(tree);
        var display = try self.scene.frame(&self.drawer);
        var overlay: [47]gpu.World = undefined;
        var n: usize = 0;
        if (self.selected) |id| {
            const r = tree.readNode(id).?.rect;
            const origin = ui.layout.origin(tree);
            overlay[n] = solid(r.x * tree.scale + origin[0], r.y * tree.scale + origin[1], r.w * tree.scale, r.h * tree.scale, .{ .r = 255, .g = 222, .b = 137, .a = 45 });
            n += 1;
        }
        n += timer(overlay[n..], self.frame_ns, ctx.metrics.safe);
        const layers = [_]gpu.Layer{ display.layers[0], .{ .world = overlay[0..n] } };
        display.layers = &layers;
        _ = self.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            error.AtlasCapacity => {
                sdl.SDL_Log("%s", sdl.SDL_GetError());
                ctx.stop = true;
                return;
            },
            else => return failure,
        };
        self.presented += 1;
        if (self.timings.len != 0) {
            try self.drawer.wait();
            if (self.presented <= warm_frames) return;
            const index = self.presented - warm_frames - 1;
            self.timings[index] = sdl.SDL_GetTicksNS() - now;
            if (index + 1 == self.timings.len) {
                std.sort.pdq(u64, self.timings, {}, std.sort.asc(u64));
                const median = self.timings[self.timings.len / 2];
                const p95 = self.timings[(self.timings.len * 95 + 99) / 100 - 1];
                std.debug.print("Forge {d}x{d} on {s}, {s}, {s}, {d} frames: median {d:.3} ms, p95 {d:.3} ms\n", .{
                    @as(u32, @intFromFloat(ctx.metrics.pixels[0])), @as(u32, @intFromFloat(ctx.metrics.pixels[1])),
                    ctx.device.name(),                              if (self.immediate) "immediate" else "vsync",
                    if (uncached) "uncached" else "cached",         self.timings.len,
                    @as(f64, @floatFromInt(median)) / 1_000_000,    @as(f64, @floatFromInt(p95)) / 1_000_000,
                });
                ctx.stop = true;
            }
        }
        if (self.capture) |path| {
            if (self.presented == 12) {
                var target = try gpu.Offscreen.init(ctx.device, @intFromFloat(ctx.metrics.pixels[0]), @intFromFloat(ctx.metrics.pixels[1]));
                defer target.deinit();
                if (display.text) |*text| text.uploads = &.{};
                _ = try self.drawer.render(target, display);
                try target.writePng(allocator, path);
                ctx.stop = true;
            }
        }
    }

    pub fn quit(self: *Game, _: *host.app.Context) void {
        allocator.free(self.timings);
        self.scene.deinit(&self.drawer);
        self.drawer.deinit();
    }
};

fn solid(x: f32, y: f32, w: f32, h: f32, c: ui.draw.Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

fn timer(out: []gpu.World, ns: u64, safe: [4]f32) usize {
    const digits = [_]u7{ 0x3F, 0x06, 0x5B, 0x4F, 0x66, 0x6D, 0x7D, 0x07, 0x7F, 0x6F };
    const segments = [_][4]f32{
        .{ 1, 0, 6, 1 }, .{ 7, 1, 1, 4 }, .{ 7, 6, 1, 4 }, .{ 1, 10, 6, 1 },
        .{ 0, 6, 1, 4 }, .{ 0, 1, 1, 4 }, .{ 1, 5, 6, 1 },
    };
    const ink: ui.draw.Color = .{ .r = 240, .g = 249, .b = 241, .a = 255 };
    const x = safe[0] + 10;
    const y = safe[1] + 10;
    out[0] = solid(x, y, 54, 23, .{ .r = 17, .g = 25, .b = 27, .a = 225 });
    out[1] = solid(x + 36, y + 15, 2, 2, ink);
    const tenths = @min(ns / 100_000, 9999);
    var count: usize = 2;
    for ([_]u64{ 1000, 100, 10, 1 }, [_]f32{ 6, 16, 26, 40 }) |divisor, dx| {
        if (tenths < divisor and divisor > 10) continue;
        const pattern = digits[tenths / divisor % 10];
        for (segments, 0..) |r, i| {
            if (pattern & (@as(u7, 1) << @intCast(i)) == 0) continue;
            out[count] = solid(x + dx + r[0], y + 6 + r[1], r[2], r[3], ink);
            count += 1;
        }
    }
    return count;
}
