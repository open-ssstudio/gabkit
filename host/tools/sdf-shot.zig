const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const api = host.ui.text_api;

const Fixture = struct {
    fn style(_: *anyopaque, _: []const u8) api.Error!api.StyleId {
        return error.UnknownStyle;
    }

    fn layout(_: *anyopaque, _: *const api.Request) api.Error!api.Layout {
        unreachable;
    }

    fn glyphs(_: *anyopaque, _: api.LayoutId) []const api.Glyph {
        unreachable;
    }

    fn release(_: *anyopaque, _: api.LayoutId) void {
        unreachable;
    }

    fn atlasInfo(_: *anyopaque, _: u16) api.AtlasInfo {
        return .{ .w = 64, .h = 64, .mode = .sdf };
    }

    fn takeUploads(_: *anyopaque) []const api.Upload {
        unreachable;
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    run(init.gpa, args[1]) catch |failure| {
        std.debug.print("SDF sample: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(a: std.mem.Allocator, path: [:0]const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .sdf = .{ .width = 64, .height = 64, .layers = 2 } });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 240, 224);
    defer target.deinit();

    var atlas: [64 * 64]u8 = undefined;
    for (&atlas, 0..) |*pixel, i| {
        const x = @as(f32, @floatFromInt(i % 64)) - 31.5;
        const y = @as(f32, @floatFromInt(i / 64)) - 31.5;
        const distance = 4 - @abs(@sqrt(x * x + y * y) - 15);
        pixel.* = @intFromFloat(@round(std.math.clamp(128 + 255 * distance / 12, 0, 255)));
    }
    var fixture: u8 = 0;
    const engine: api.Engine = .{ .ptr = &fixture, .vtable = &.{
        .style = Fixture.style,
        .layout = Fixture.layout,
        .glyphs = Fixture.glyphs,
        .release = Fixture.release,
        .atlasInfo = Fixture.atlasInfo,
        .takeUploads = Fixture.takeUploads,
    } };
    const upload: api.Upload = .{ .atlas = 27, .x = 0, .y = 0, .w = 64, .h = 64, .pixels = &atlas };
    const command: host.ui.draw.Command = .{ .glyph = .{
        .atlas = 27,
        .mode = .sdf,
        .src = .{ .x = 0, .y = 0, .w = 64, .h = 64 },
        .dst = .{ .x = 24, .y = 16, .w = 192, .h = 192 },
        .sdf_texels_per_canvas = 1.0 / 3.0,
        .sdf_texels_per_device_pixel = 1.0 / 3.0,
        .tint = .{ .r = 237, .g = 251, .b = 255, .a = 255 },
        .outline = .{ .width = 6, .color = .{ .r = 36, .g = 164, .b = 213, .a = 255 } },
        .shadow = .{ .offset = .{ 12, 9 }, .color = .{ .r = 90, .g = 40, .b = 160, .a = 210 } },
    } };
    _ = try drawer.render(target, .{
        .layers = &.{.{ .ui = .{ .commands = &.{command} } }},
        .clear = .{ .r = 14, .g = 22, .b = 38, .a = 255 },
        .text = .{ .engine = engine, .uploads = &.{upload} },
    });
    try target.writePng(a, path);
    std.debug.print("SDF sample rendered on {s}\n", .{device.name()});
}
