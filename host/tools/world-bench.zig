const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;

pub fn run(allocator: std.mem.Allocator) !void {
    const width = 100;
    const height = 50;
    const count = width * height;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(allocator, .{});
    const a = counter.allocator();
    var drawer = try gpu.Drawer.init(a, device, .{ .upload_bytes = 0 });
    defer drawer.deinit();
    const target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    const texture = try drawer.loadRgba(&.{ 64, 48, 32, 128 }, 1, 1, 4);
    defer drawer.releaseTexture(texture);

    const commands = try a.alloc(gpu.World, count);
    defer a.free(commands);
    for (commands, 0..) |*command, i| {
        command.* = .{ .sprite = .{
            .texture = texture,
            .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
            .dst = .{ .x = @floatFromInt(i % width), .y = @floatFromInt(i / width), .w = 1, .h = 1 },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        } };
    }
    const modes = [_]gpu.Blend{ .straight_alpha, .premultiplied_alpha, .additive };
    const Pattern = enum { alternating, additive_2_percent, sorted, single };
    std.debug.print("{s}: {d} sprites\n", .{ device.name(), count });
    for (std.enums.values(Pattern)) |pattern| {
        for (commands, 0..) |*command, i| {
            command.sprite.blend = switch (pattern) {
                .alternating => modes[i % modes.len],
                .additive_2_percent => if (i % 50 == 0) .additive else .straight_alpha,
                .sorted => modes[i * modes.len / count],
                .single => .straight_alpha,
            };
        }
        const frame: gpu.Frame = .{ .layers = &.{.{ .world = commands }} };
        for (0..12) |_| {
            _ = try drawer.render(target, frame);
            try drawer.wait();
        }
        const start = counter.allocated_bytes;
        var samples: [240]u64 = undefined;
        var stats: gpu.Stats = undefined;
        for (&samples) |*sample| {
            const now = sdl.SDL_GetTicksNS();
            stats = try drawer.render(target, frame);
            sample.* = sdl.SDL_GetTicksNS() - now;
            try drawer.wait();
        }
        const bytes = counter.allocated_bytes - start;
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        const median = samples[(samples.len - 1) / 2];
        const p95 = samples[(samples.len * 95 + 99) / 100 - 1];
        std.debug.print("{s}: {d} draws, median {d:.1} us, p95 {d:.1} us, {d} host allocation bytes over {d} frames\n", .{
            @tagName(pattern),                     stats.draws,
            @as(f64, @floatFromInt(median)) / 1e3, @as(f64, @floatFromInt(p95)) / 1e3,
            bytes,                                 samples.len,
        });
        if (stats.quads != count or stats.draws != 1 or stats.passes != 1) return error.UnexpectedBatchCount;
        if (bytes != 0) return error.FrameAllocated;
    }
}
