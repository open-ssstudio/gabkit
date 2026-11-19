const std = @import("std");
const host = @import("gk_host");
const Scene = @import("scene").Scene;
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;

var io: std.Io = undefined;
var allocator: std.mem.Allocator = undefined;

pub fn main(init: std.process.Init) !void {
    io = init.io;
    allocator = init.gpa;
    const args = init.minimal.args.vector;
    if (args.len < 4 or args.len > 5) {
        std.debug.print("usage: host-example <resss02.uib> <asset base> <Gum project directory> [screenshot.png]\n", .{});
        return error.InvalidArguments;
    }
    const result = host.app.Callbacks(Game).run(@intCast(args.len), @ptrCast(@constCast(args.ptr)));
    if (result != 0) std.process.exit(@intCast(result));
}

const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Forge", .width = 450, .height = 900 };

    drawer: gpu.Drawer,
    scene: Scene,
    target: gpu.Offscreen,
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

    pub fn init(self: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        self.drawer = try gpu.Drawer.init(allocator, ctx.device, @import("scene").drawer_options);
        errdefer self.drawer.deinit();
        try self.scene.init(allocator, io, std.mem.span(args[1]), "Forge", std.mem.span(args[3]), std.mem.span(args[2]));
        errdefer self.scene.deinit(&self.drawer);
        self.page = self.scene.tree.find("Page") orelse return error.MissingForgePage;
        self.home = self.scene.tree.nodes[self.page].p.offset[1];
        self.scroll = 0;
        self.drag_start = 0;
        self.pressed = null;
        self.selected = null;
        self.capture = if (args.len == 5) std.mem.span(args[4]) else null;
        self.last_frame = null;
        self.frame_ns = 0;
        self.presented = 0;
        self.target = try gpu.Offscreen.init(ctx.device, @intFromFloat(ctx.metrics.pixels[0]), @intFromFloat(ctx.metrics.pixels[1]));
    }

    pub fn event(self: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .resized => |m| try self.resize(ctx.device, @intFromFloat(m.pixels[0]), @intFromFloat(m.pixels[1])),
            .background => self.last_frame = null,
            .pointer_down => |p| {
                self.drag_start = self.scroll;
                self.pressed = self.hit(ctx, p);
                ctx.pointer.handled = self.pressed != null;
            },
            .pointer_move => |p| if (ctx.pointer.isMoved()) {
                try self.setScroll(self.drag_start + p.direction.y / self.scene.tree.scale);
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
        _ = ui.layout.ensure(&self.scene.tree, ctx.metrics.apply(&self.scene.tree)) catch return null;
        return ui.hit.hitTest(&self.scene.tree, p.x, p.y, null);
    }

    fn setScroll(self: *Game, y: f32) !void {
        self.scroll = std.math.clamp(y, -420, 0);
        try self.scene.tree.set(self.page, .y, self.home + self.scroll);
    }

    fn resize(self: *Game, device: gpu.Device, width: u32, height: u32) !void {
        if (width == self.target.width and height == self.target.height) return;
        const next = try gpu.Offscreen.init(device, width, height);
        self.target.deinit();
        self.target = next;
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(self: *Game, ctx: *host.app.Context, _: f32) !void {
        const now = sdl.SDL_GetTicksNS();
        if (self.last_frame) |last| {
            const elapsed = now - last;
            self.frame_ns = if (self.frame_ns == 0) elapsed else (7 * self.frame_ns + elapsed) / 8;
        }
        self.last_frame = now;
        var display = try self.scene.frame(&self.drawer, ctx.metrics.apply(&self.scene.tree));
        var overlay: [47]gpu.World = undefined;
        var n: usize = 0;
        if (self.selected) |id| {
            const t = &self.scene.tree;
            const r = t.nodes[id].rect;
            const origin = ui.layout.origin(t);
            overlay[n] = solid(r.x * t.scale + origin[0], r.y * t.scale + origin[1], r.w * t.scale, r.h * t.scale, .{ .r = 255, .g = 222, .b = 137, .a = 45 });
            n += 1;
        }
        n += timer(overlay[n..], self.frame_ns, ctx.metrics.safe);
        display.above_ui = overlay[0..n];
        _ = try self.drawer.render(self.target, display);
        self.target.present(ctx.window) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        self.presented += 1;
        if (self.capture) |path| {
            if (self.presented == 12) {
                try self.target.writePng(allocator, path);
                ctx.stop = true;
            }
        }
    }

    pub fn quit(self: *Game, _: *host.app.Context) void {
        self.target.deinit();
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
