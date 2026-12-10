const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const api = ui.text_api;
const devmod = @import("../src/gpu/device.zig");
const pipeline = @import("../src/gpu/pipeline.zig");

const Memory = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var bytes: std.atomic.Value(usize) = .init(0);
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    fn count(size: usize) void {
        _ = calls.fetchAdd(1, .monotonic);
        _ = bytes.fetchAdd(size, .monotonic);
    }

    fn malloc(size: usize) callconv(.c) ?*anyopaque {
        count(size);
        return original_malloc.?(size);
    }

    fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
        count(n *| size);
        return original_calloc.?(n, size);
    }

    fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        // SDL's Metal backend grows each pooled command buffer's resource list by one element the first time that buffer
        // tracks one more resource than before, and which pooled buffer records a frame is a race: a one-off, SDL-owned
        // realloc that can land in any warm window. The drawer's own allocations go through Zig allocators and never reach
        // this hook; GabKit's stb image decoding does (SDL_realloc), so on macOS a warm-frame decode's growth goes uncounted
        // here (its first SDL_malloc still counts, and Linux counts everything).
        if (@import("builtin").os.tag != .macos) count(size);
        return original_realloc.?(ptr, size);
    }
};

const Font = struct {
    const atlas_id = 7;
    const glyph_size = api.Rect{ .x = 0, .y = 0, .w = 8, .h = 8 };
    glyph: [1]api.Glyph = .{.{ .atlas = atlas_id, .mode = .bitmap, .src = glyph_size, .dst = glyph_size }},
    coverage: [64]u8 = @splat(255),
    first: [1]api.Upload = undefined,
    pending: bool = false,
    sdf_from: ?u16 = null,
    atlas_width: u32 = 8,

    fn style(_: *anyopaque, _: []const u8) api.Error!api.StyleId {
        return 0;
    }

    fn layout(ptr: *anyopaque, req: *const api.Request) api.Error!api.Layout {
        const f: *Font = @ptrCast(@alignCast(ptr));
        @memset(&f.coverage, if (req.text[0] == 'A') 255 else 128);
        f.first = .{.{ .atlas = atlas_id, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &f.coverage }};
        f.pending = true;
        return .{ .id = @fromBackingInt(@intCast(0)), .metrics = .{ .w = 8, .h = 8, .baseline = 8, .lines = 1 } };
    }

    fn glyphs(ptr: *anyopaque, _: api.LayoutId) []const api.Glyph {
        const f: *Font = @ptrCast(@alignCast(ptr));
        return &f.glyph;
    }

    fn release(_: *anyopaque, _: api.LayoutId) void {}

    fn atlasInfo(ptr: *anyopaque, id: u16) api.AtlasInfo {
        const f: *Font = @ptrCast(@alignCast(ptr));
        const sdf = if (f.sdf_from) |first| id >= first else false;
        return .{ .w = f.atlas_width, .h = 8, .mode = if (sdf) .sdf else .bitmap };
    }

    fn takeUploads(ptr: *anyopaque) []const api.Upload {
        const f: *Font = @ptrCast(@alignCast(ptr));
        if (!f.pending) return &.{};
        f.pending = false;
        return &f.first;
    }

    fn engine(font: *Font) api.Engine {
        return .{ .ptr = font, .vtable = &.{
            .style = style,
            .layout = layout,
            .glyphs = glyphs,
            .release = release,
            .atlasInfo = atlasInfo,
            .takeUploads = takeUploads,
        } };
    }
};

const scroll_model: ui.uib.Model = .{
    .documents = &.{.{ .name = "Screen", .kind = .screen, .canvas = .{ 32, 32 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
    .nodes = &.{
        .{ .end = 3, .component = null, .local = .{ .name = "Root", .clip = true } },
        .{ .end = 3, .component = null, .local = .{ .name = "Scroll" } },
        .{ .end = 3, .component = null, .local = .{ .name = "Label", .text = .{ .style = "fixture", .str = .{ .literal = "A" } } } },
    },
    .textures = &.{},
};

test "renderer retries owned uploads and redraws changing UI without warm allocator traffic" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("GPU test skipped: {s}\n", .{sdl.SDL_GetError()});
        return error.SkipZigTest;
    };
    defer device.deinit();

    var ui_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(drawer_counts.allocator(), device, .{
        .max_quads = 1,
        .max_uploads = 8,
        .upload_bytes = 64,
        .bitmap = .{ .width = 8, .height = 8, .layers = 1 },
    });
    defer drawer.deinit();
    try std.testing.expectError(error.InvalidDrawerOptions, gpu.Drawer.init(std.testing.allocator, device, .{
        .bitmap = .{ .layers = 3 },
        .max_atlas_layers = 2,
    }));
    var target = try gpu.Offscreen.init(device, 32, 32);
    defer target.deinit();
    try drawer.warm(.{});
    const after_warm = Memory.bytes.load(.monotonic);
    _ = try drawer.render(target, .{
        .ui_commands = &.{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .tint = .white } }},
    });
    try drawer.wait();
    try std.testing.expectEqual(after_warm, Memory.bytes.load(.monotonic));

    var font: Font = .{};
    const view: ui.tree.Tree.View = .{ .reference = .{ 32, 32 }, .pixels = .{ 32, 32 } };
    var tree = try ui.tree.Tree.init(ui_counts.allocator(), scroll_model, "Screen", font.engine());
    defer tree.deinit();
    var cache = ui.emit.Cache.init(ui_counts.allocator());
    defer cache.deinit();
    const engine = font.engine();

    _ = try ui.layout.ensure(&tree, view);
    const original = (try cache.get(&tree)).list.commands;
    const uploads = engine.takeUploads();
    try std.testing.expectEqual(1, uploads.len);
    drawer_counts.fail_index = drawer_counts.alloc_index;
    try std.testing.expectError(error.UploadQueueAllocation, drawer.render(target, .{
        .text = .{ .engine = engine, .uploads = uploads },
    }));
    drawer_counts.fail_index = std.math.maxInt(usize);
    try std.testing.expectError(error.BadScissor, drawer.render(target, .{
        .ui_commands = &.{.scissor_pop},
        .text = .{ .engine = engine, .uploads = uploads },
    }));
    @memset(&font.coverage, 0);
    try std.testing.expectEqual(0, engine.takeUploads().len);
    const head: gpu.Layer = .{ .ui = .{ .commands = original, .revision = tree.revision } };
    _ = try drawer.render(target, .{ .layers = &.{head} });
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    try std.testing.expectEqual(255, pixels[0]);
    const full_page: [64]u8 = @splat(192);
    const brighter: [4]u8 = @splat(64);
    const existing_update: api.Upload = .{ .atlas = Font.atlas_id, .x = 4, .y = 0, .w = 4, .h = 1, .pixels = &brighter };
    const new_pages = [_]api.Upload{
        .{ .atlas = 8, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full_page },
        .{ .atlas = 9, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full_page },
        .{ .atlas = 10, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full_page },
    };
    const left = for (original) |command| {
        if (command == .glyph) break command.glyph;
    } else return error.MissingTestGlyph;
    var right = left;
    right.atlas = 10;
    right.dst.x += 8;
    const growth_commands = [_]ui.draw.Command{ .{ .glyph = left }, .{ .glyph = right } };
    _ = try drawer.render(target, .{
        .layers = &.{ head, .{ .ui = .{ .commands = growth_commands[1..] } } },
        .text = .{ .engine = engine, .uploads = &(.{existing_update} ++ new_pages) },
    });
    try target.readRgba(&pixels);
    try std.testing.expectEqual(255, pixels[0]); // The existing layer survived the GPU copy.
    try std.testing.expectEqual(64, pixels[4 * 4]); // Update to the existing layer.
    try std.testing.expectEqual(192, pixels[8 * 4]); // A newly added layer.
    try std.testing.expectEqual(192, pixels[(7 * 32 + 15) * 4]); // Last row of the upload.
    drawer.options.max_atlas_layers = 4; // The growth cap, below the device limit.
    const overflow: api.Upload = .{ .atlas = 11, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full_page };
    try std.testing.expectError(error.AtlasCapacity, drawer.render(target, .{
        .text = .{ .engine = engine, .uploads = &.{ overflow, existing_update } },
    }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(sdl.SDL_GetError()), "no layer for page 11") != null);
    _ = try drawer.render(target, .{ .ui_commands = &growth_commands });
    try target.readRgba(&pixels);
    try std.testing.expectEqual(64, pixels[4 * 4]);

    try checkWarmShapedFrames(device, &target);
    try checkWarmTracking(device, target);
    try checkRuntimeTexture(&drawer, &target);
    try checkMipmaps(&drawer, device);
    try checkOffscreenTexture(device, &target);
    try checkOffscreenAlpha(&drawer, &target);
    try checkManyWorldSprites(device, &target);
    try checkSpriteArray(device);
    try checkPaintLayers(&drawer, &target, &drawer_counts);
    try checkMovingScissor(&drawer, &target);
    try checkMirroredSprite(&drawer, &target);
    try checkMirroredGlyph(&drawer, &target);
    try checkScreenPatches(&drawer, &target);
}

fn checkSpriteFlash(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const texture = try drawer.loadRgba(&.{ 128, 64, 32, 128, 64, 32, 16, 128, 0, 0, 0, 0 }, 3, 1, 12);
    defer drawer.releaseTexture(texture);
    const clear: ui.draw.Color = .{ .r = 180, .g = 160, .b = 140, .a = 192 };
    const cases = [_]struct { blend: gpu.Blend, want: [4]u8, premultiplied_input: bool = false }{
        .{ .blend = .straight_alpha, .want = .{ 155, 144, 137, 208 } },
        .{ .blend = .replace, .want = .{ 80, 96, 128, 64 } },
        .{ .blend = .reverse_subtract, .want = .{ 100, 64, 12, 192 } },
        .{ .blend = .red_only, .want = .{ 80, 160, 140, 192 } },
        .{ .blend = .green_only, .want = .{ 180, 96, 140, 192 } },
        .{ .blend = .blue_only, .want = .{ 180, 160, 128, 192 } },
        .{ .blend = .straight_alpha, .want = .{ 155, 144, 137, 208 } },
        .{ .blend = .premultiplied_alpha, .want = .{ 155, 144, 137, 208 } },
        .{ .blend = .additive, .want = .{ 200, 184, 172, 192 } },
        .{ .blend = .additive_premultiplied, .want = .{ 200, 184, 172, 192 } },
        .{ .blend = .reverse_subtract, .want = .{ 160, 136, 108, 192 }, .premultiplied_input = true },
        .{ .blend = .red_only, .want = .{ 20, 160, 140, 192 }, .premultiplied_input = true },
        .{ .blend = .green_only, .want = .{ 180, 24, 140, 192 }, .premultiplied_input = true },
        .{ .blend = .blue_only, .want = .{ 180, 160, 32, 192 }, .premultiplied_input = true },
        .{ .blend = .replace, .want = .{ 20, 24, 32, 64 }, .premultiplied_input = true },
    };
    var world: [cases.len + 1]gpu.World = undefined;
    for (cases, 0..) |item, i| {
        const premultiplied = item.premultiplied_input or item.blend == .premultiplied_alpha or item.blend == .additive_premultiplied;
        world[i] = .{ .sprite = .{
            .texture = texture,
            .src = .{ .x = if (premultiplied) 1 else 0, .y = 0, .w = 1, .h = 1 },
            .dst = .{ .x = @floatFromInt(i), .y = 0, .w = 1, .h = 1 },
            .tint = if (premultiplied)
                .{ .r = 128, .g = 64, .b = 128, .a = 128 }
            else
                .{ .r = 255, .g = 128, .b = 255, .a = 128 },
            .flash = .{ .r = 32, .g = 160, .b = 224, .a = 128 },
            .blend = item.blend,
            .premultiplied_input = item.premultiplied_input,
            .filter = .point,
        } };
    }
    world[cases.len] = world[cases.len - 1];
    world[cases.len].sprite.src.x = 2;
    world[cases.len].sprite.dst.x = @floatFromInt(cases.len);
    world[cases.len].sprite.flash = .white;
    const stats = try drawer.render(target.*, .{ .clear = clear, .layers = &.{.{ .world = &world }} });
    try std.testing.expectEqual(12, stats.draws);
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (cases, 0..) |item, i| {
        for (item.want, pixels[i * 4 ..][0..4]) |want, got| {
            try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got)), 1);
        }
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pixels[cases.len * 4 ..][0..4]);
}

fn checkSpriteArray(device: gpu.Device) !void {
    const red = [4]u8{ 255, 0, 0, 255 };
    const green = [4]u8{ 0, 255, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    const clear = [4]u8{ 0, 0, 0, 0 };
    const width = 4;
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, width, 1);
    defer target.deinit();
    const red_pixels: [16][4]u8 = @splat(red);
    var green_pixels: [17][4]u8 = @splat(green);
    green_pixels[8] = clear;
    const blue_pixels: [4][4]u8 = @splat(blue);
    const pages: []const gpu.RgbaPage = &.{
        .{ .pixels = std.mem.asBytes(&red_pixels), .width = 8, .height = 2, .pitch = 32 },
        .{ .pixels = std.mem.asBytes(&green_pixels), .width = 8, .height = 2, .pitch = 36 },
        .{ .pixels = std.mem.asBytes(&blue_pixels), .width = 4, .height = 1, .pitch = 16 },
    };
    drawer.device.max_array_layers = 2;
    try std.testing.expectError(error.TextureArrayCapacity, drawer.loadRgbaArray(pages, .{}));
    drawer.device.max_array_layers = device.max_array_layers;
    try std.testing.expectError(error.InvalidTextureSize, drawer.loadRgbaArray(&.{}, .{}));
    for ([_][2]u32{ .{ 4, 0 }, .{ 0, 4 } }) |size| {
        const empty: gpu.RgbaPage = .{ .pixels = &.{}, .width = size[0], .height = size[1], .pitch = size[0] * 4 };
        try std.testing.expectError(error.InvalidTextureSize, drawer.loadRgbaArray(&.{empty}, .{}));
    }
    const texture = try drawer.loadRgbaArray(pages, .{ .mips = true });
    defer drawer.releaseTexture(texture);
    try std.testing.expectEqual(@as(u32, 3), texture.layers);
    try std.testing.expect(texture.mips);

    var world: [width]gpu.World = undefined;
    const layers = [_]u16{ 2, 0, 1, 2 };
    for (&world, layers, 0..) |*command, layer, i| {
        command.* = .{ .sprite = .{
            .texture = texture,
            .layer = layer,
            .src = switch (i) {
                0 => .{ .x = 0, .y = 0, .w = 1, .h = 1 },
                3 => .{ .x = 7, .y = 1, .w = 1, .h = 1 },
                else => .{ .x = 0, .y = 0, .w = 8, .h = 2 },
            },
            .dst = .{ .x = @floatFromInt(i), .y = 0, .w = 1, .h = 1 },
            .tint = .white,
            .blend = .premultiplied_alpha,
            .filter = .point,
        } };
    }
    const frame: gpu.Frame = .{ .layers = &.{.{ .world = &world }}, .clear = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
    try drawer.warm(.{ .target = target, .frame = frame });
    const bytes = counter.allocated_bytes;
    const sdl_calls = Memory.calls.load(.monotonic);
    for (0..8) |_| {
        const stats = try drawer.render(target, frame);
        try std.testing.expectEqual(@as(usize, 1), stats.draws);
        try drawer.wait();
    }
    try std.testing.expectEqual(bytes, counter.allocated_bytes);
    try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));

    var pixels: [width * 4]u8 = undefined;
    const expected = blue ++ red ++ green ++ clear;
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &expected, &pixels);
    for (&world) |*command| {
        command.sprite.blend = .straight_alpha;
        command.sprite.filter = .linear;
    }
    try std.testing.expectEqual(@as(usize, 1), (try drawer.render(target, frame)).draws);
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &expected, &pixels);
    world[0].sprite.layer = 3;
    try std.testing.expectError(error.InvalidTextureLayer, drawer.render(target, frame));

    try checkSquareArrayMips(&drawer, &target);
    try checkEncodedArray(&drawer);
    try checkAstcArray(&drawer, &counter);
}

fn checkSquareArrayMips(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const side = 4;
    var texels: [3][side * side][4]u8 = undefined;
    var pages: [texels.len]gpu.RgbaPage = undefined;
    for (&texels, &pages, 0..) |*layer, *page, channel| {
        for (layer, 0..) |*pixel, i| {
            const x = i % side;
            const y = i / side;
            pixel.* = .{ 0, 0, 0, 255 };
            if (x == 0 or x == side - 1 or y == 0 or y == side - 1) pixel[channel] = 128;
        }
        page.* = .{ .pixels = std.mem.asBytes(layer), .width = side, .height = side, .pitch = side * 4 };
    }
    const texture = try drawer.loadRgbaArray(&pages, .{ .mips = true });
    defer drawer.releaseTexture(texture);
    var world: [texels.len]gpu.World = undefined;
    for (&world, 0..) |*command, i| {
        command.* = .{ .sprite = .{
            .texture = texture,
            .layer = @intCast(i),
            .src = .{ .x = 0, .y = 0, .w = side, .h = side },
            .dst = .{ .x = @floatFromInt(i), .y = 0, .w = 1, .h = 1 },
            .tint = .white,
            .filter = .point,
        } };
    }
    try std.testing.expectEqual(1, (try drawer.render(target.*, .{ .below_ui = &world })).draws);
    var pixels: [4 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    // The center of level zero is black. Level two averages the 12 colored border texels.
    try std.testing.expectEqualSlices(u8, &.{ 96, 0, 0, 255, 0, 96, 0, 255, 0, 0, 96, 255 }, pixels[0..12]);
}

fn checkEncodedArray(drawer: *gpu.Drawer) !void {
    const jpeg = @embedFile("../src/gpu/testdata/baseline.jpg");
    const png = @embedFile("../src/gpu/testdata/rgba16.png");
    var bad_crc = png[0..png.len].*;
    bad_crc[32] ^= 1;
    try std.testing.expectError(error.ImageDecode, drawer.loadImageArray(&.{ jpeg, &bad_crc }, .{}));
    const inflate_overrun = @embedFile("../src/gpu/testdata/inflate-overrun.png");
    try std.testing.expectError(error.ImageDecode, drawer.loadImageArray(&.{ jpeg, inflate_overrun }, .{}));

    const Page = struct { width: u32, height: u32 };
    const set = .{ .pages = [_]Page{ .{ .width = 48, .height = 64 }, .{ .width = 2, .height = 1 } } };
    try std.testing.expectError(error.SpritePageMismatch, drawer.loadSpriteSet(set, &.{jpeg}, .{}));
    try std.testing.expectError(error.SpritePageMismatch, drawer.loadSpriteSet(set, &.{ png, jpeg }, .{}));
    const texture = try drawer.loadSpriteSet(set, &.{ jpeg, png }, .{});
    defer drawer.releaseTexture(texture);
    try std.testing.expectEqual(@as(u32, 2), texture.layers);
    try std.testing.expectEqual(@as(u32, 48), texture.width);
    try std.testing.expectEqual(@as(u32, 64), texture.height);
}

/// A synthetic ARM `.astc` file: 16-byte header, then one 16-byte block per footprint.
fn astcFile(allocator: std.mem.Allocator, block: [2]u8, width: u24, height: u24) ![]u8 {
    const blocks = (width + block[0] - 1) / block[0] * ((height + block[1] - 1) / block[1]);
    const file = try allocator.alloc(u8, 16 + @as(usize, blocks) * 16);
    @memset(file, 0x5a);
    file[0..7].* = .{ 0x13, 0xab, 0xa1, 0x5c, block[0], block[1], 1 };
    std.mem.writeInt(u24, file[7..10], width, .little);
    std.mem.writeInt(u24, file[10..13], height, .little);
    std.mem.writeInt(u24, file[13..16], 1, .little);
    return file;
}

fn checkAstcArray(drawer: *gpu.Drawer, counter: *const std.testing.FailingAllocator) !void {
    const allocator = std.testing.allocator;
    try std.testing.expect(!drawer.supportsAstc(.{ 7, 7 }));
    try std.testing.expect(!drawer.supportsAstc(.{ 4, 5 }));
    try std.testing.expect(!drawer.supportsAstc(.{ 0, 0 }));

    const big = try astcFile(allocator, .{ 4, 4 }, 16, 8);
    defer allocator.free(big);
    const small = try astcFile(allocator, .{ 4, 4 }, 8, 8);
    defer allocator.free(small);
    const eight = try astcFile(allocator, .{ 8, 8 }, 8, 8);
    defer allocator.free(eight);
    const ragged = try astcFile(allocator, .{ 4, 4 }, 6, 8);
    defer allocator.free(ragged);
    const png = @embedFile("../src/gpu/testdata/rgba16.png");

    try std.testing.expectError(error.UnsupportedImage, drawer.loadImage(big, .{}));
    try std.testing.expectError(error.ImageDecode, drawer.loadImageArray(&.{big[0 .. big.len - 1]}, .{}));
    try std.testing.expectError(error.ImageDecode, drawer.loadImageArray(&.{big[0..15]}, .{}));
    const long = try allocator.alloc(u8, small.len + 1);
    defer allocator.free(long);
    @memcpy(long[0..small.len], small);
    try std.testing.expectError(error.ImageDecode, drawer.loadImageArray(&.{long}, .{}));
    // Header byte index and value: block z, image z, width 0, block 7x4.
    for ([_][2]u8{ .{ 6, 2 }, .{ 13, 2 }, .{ 7, 0 }, .{ 4, 7 } }) |edit| {
        const broken = try allocator.dupe(u8, small);
        defer allocator.free(broken);
        broken[edit[0]] = edit[1];
        try std.testing.expectError(error.UnsupportedImage, drawer.loadImageArray(&.{broken}, .{}));
    }

    try std.testing.expectError(error.MixedTextureFormats, drawer.loadImageArray(&.{ big, png }, .{}));
    try std.testing.expectError(error.MixedTextureFormats, drawer.loadImageArray(&.{ png, big }, .{}));
    try std.testing.expectError(error.MixedTextureFormats, drawer.loadImageArray(&.{ small, eight }, .{}));
    try std.testing.expectError(error.InvalidTextureSize, drawer.loadImageArray(&.{ragged}, .{}));
    try std.testing.expectError(error.AstcMips, drawer.loadImageArray(&.{big}, .{ .mips = true }));

    const Page = struct { width: u32, height: u32 };
    const set = .{ .pages = [_]Page{ .{ .width = 16, .height = 8 }, .{ .width = 8, .height = 8 } } };
    try std.testing.expectError(error.SpritePageMismatch, drawer.loadSpriteSet(set, &.{ small, big }, .{}));
    try std.testing.expectError(error.SpritePageMismatch, drawer.loadSpriteSet(set, &.{big}, .{}));
    if (!drawer.supportsAstc(.{ 4, 4 })) {
        const bytes = counter.allocated_bytes;
        const allocs = counter.alloc_index;
        const sdl_calls = Memory.calls.load(.monotonic);
        try std.testing.expectError(error.UnsupportedTextureFormat, drawer.loadImageArray(&.{ big, small }, .{}));
        try std.testing.expectError(error.UnsupportedTextureFormat, drawer.loadSpriteSet(set, &.{ big, small }, .{}));
        try std.testing.expectEqual(bytes, counter.allocated_bytes);
        try std.testing.expectEqual(allocs, counter.alloc_index);
        try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));
    } else {
        const texture = try drawer.loadSpriteSet(set, &.{ big, small }, .{});
        defer drawer.releaseTexture(texture);
        try std.testing.expectEqual(@as(u32, 2), texture.layers);
        try std.testing.expectEqual(@as(u32, 16), texture.width);
        try std.testing.expectEqual(@as(u32, 8), texture.height);
    }
}

fn checkManyWorldSprites(device: gpu.Device, small_target: *gpu.Offscreen) !void {
    const columns = 40;
    const rows = 25;
    const cell = 8;
    const width = columns * cell;
    const height = rows * cell;
    const red = [4]u8{ 255, 0, 0, 255 };
    const green = [4]u8{ 0, 255, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    const yellow = [4]u8{ 255, 255, 0, 255 };
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = columns * rows });
    defer drawer.deinit();
    try checkSpriteFlash(&drawer, small_target);
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    const atlas = try drawer.loadRgba(&(red ++ green ++ blue ++ yellow), 2, 2, 8);
    defer drawer.releaseTexture(atlas);

    var world: [columns * rows]gpu.World = undefined;
    for (&world, 0..) |*item, i| {
        item.* = .{ .sprite = .{
            .texture = atlas,
            .src = if (i < 4)
                .{ .x = 0, .y = 0, .w = 2, .h = 2 }
            else
                .{ .x = @floatFromInt(i % 2), .y = @floatFromInt(i / 2 % 2), .w = 1, .h = 1 },
            .dst = .{ .x = @floatFromInt(i % columns * cell + 1), .y = @floatFromInt(i / columns * cell + 1), .w = 6, .h = 6 },
            .tint = if (i < 4 or i % 2 == 0) .white else .{ .r = 192, .g = 128, .b = 224, .a = 192 },
            .flash = if (i == 0 or (i >= 4 and i % 3 == 0)) .white else .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .filter = .point,
            .rotation = if (i < 4) 0 else 0.125,
            .scale = .{ if (i % 2 == 1) -1 else 1, if (i % 4 >= 2) -1 else 1 },
        } };
    }
    world[0].sprite.dst.x -= 0.6;
    world[0].sprite.dst.w += 0.25;
    world[0].sprite.snap = true;
    var profile: gpu.Profile = .{ .clock = struct {
        fn now() u64 {
            return sdl.SDL_GetTicksNS();
        }
    }.now };
    const frame: gpu.Frame = .{ .layers = &.{.{ .world = &world }}, .profile = &profile };
    try drawer.warm(.{ .target = target, .frame = frame });
    const bytes = counter.allocated_bytes;
    const sdl_calls = Memory.calls.load(.monotonic);
    const sdl_bytes = Memory.bytes.load(.monotonic);
    for (0..64) |_| {
        const stats = try drawer.render(target, frame);
        try std.testing.expectEqual(world.len, stats.quads);
        try std.testing.expectEqual(1, stats.draws);
        try drawer.wait();
    }
    try std.testing.expectEqual(bytes, counter.allocated_bytes);
    try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));
    try std.testing.expectEqual(sdl_bytes, Memory.bytes.load(.monotonic));
    std.debug.print("1,000 world sprites, 1 draw (Debug): prepare {d} ns, encode {d} ns. 64 warm frames, 0 drawer bytes and SDL allocation calls\n", .{ profile.times.prepare, profile.times.encode });

    var pixels: [width * height * 4]u8 = undefined;
    try target.readRgba(&pixels);
    const corners = [_][4][4]u8{
        @splat(.{ 255, 255, 255, 255 }),
        .{ green, red, yellow, blue },
        .{ blue, yellow, red, green },
        .{ yellow, blue, green, red },
    };
    for (corners, 0..) |want, i| {
        for (want, 0..) |rgba, corner| {
            const x = i * cell + @as(usize, if (i == 0) 0 else 1) + corner % 2 * 5;
            const y = 1 + corner / 2 * 5;
            try std.testing.expectEqualSlices(u8, &rgba, pixels[(y * width + x) * 4 ..][0..4]);
        }
    }
    // Without snapping, the fractional right edge would cover the center of pixel 6.
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[(width + 6) * 4 ..][0..4]);

    const scaled: gpu.World = .{ .sprite = .{
        .texture = atlas,
        .src = .{ .x = 0, .y = 0, .w = 2, .h = 1 },
        .dst = .{ .x = 10.3, .y = 2, .w = 5, .h = 1 },
        .tint = .white,
        .filter = .linear,
        .scale = .{ 2, 1 },
        .snap = true,
    } };
    _ = try drawer.render(target, .{ .layers = &.{.{ .world = &.{scaled} }} });
    try target.readRgba(&pixels);
    const row = pixels[2 * width * 4 ..][0 .. width * 4];
    for (7..19) |x| {
        const rgba = row[x * 4 ..][0..4];
        try std.testing.expectEqual(x >= 8 and x < 18, rgba[0] != 0 or rgba[1] != 0);
    }
    // The red-green midpoint lies between pixel centers, even if coverage ties rasterize differently.
    try std.testing.expect(row[12 * 4] > 140);
    try std.testing.expect(row[13 * 4 + 1] > 140);
}

fn checkWarmTracking(device: gpu.Device, target: gpu.Offscreen) !void {
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 32 });
    defer drawer.deinit();
    const blends = [_]gpu.Blend{
        .straight_alpha, .premultiplied_alpha, .replace,   .reverse_subtract,
        .red_only,       .green_only,          .blue_only,
    };
    var sprites: [16]gpu.World = undefined;
    var loaded: usize = 0;
    defer for (sprites[0..loaded]) |sprite| drawer.releaseTexture(sprite.sprite.texture);
    for (&sprites, 0..) |*sprite, i| {
        sprite.* = .{ .sprite = .{
            .texture = try drawer.loadRgbaWithOptions(&(@as([16]u8, @splat(255))), 2, 2, 8, .{ .mips = i % 4 >= 2 }),
            .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 },
            .dst = .{ .x = @floatFromInt(i), .y = 8, .w = 1, .h = 1 },
            .tint = .white,
            .blend = blends[i % blends.len],
            .filter = if (i % 2 == 0) .point else .linear,
        } };
        loaded += 1;
    }

    var font: Font = .{ .sdf_from = Font.atlas_id + 1 };
    const bitmap: ui.draw.Glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = Font.glyph_size, .tint = .white };
    var sdf = bitmap;
    sdf.atlas += 1;
    sdf.mode = .sdf;
    const glyphs = [_]ui.draw.Command{ .{ .glyph = bitmap }, .{ .glyph = sdf } };
    const coverage: [64]u8 = @splat(255);
    const uploads = [_]api.Upload{
        .{ .atlas = bitmap.atlas, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &coverage },
        .{ .atlas = sdf.atlas, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &coverage },
    };
    try drawer.warm(.{
        .target = target,
        .frame = .{ .ui_commands = glyphs[0..1], .text = .{ .engine = font.engine(), .uploads = &uploads } },
        .textures = sprites.len + glyphs.len + 1,
    });

    const calls_before = Memory.calls.load(.monotonic);
    const bytes_before = Memory.bytes.load(.monotonic);
    for (0..64) |i| {
        // The alternating workloads visit each of the three drawer slots.
        const frame: gpu.Frame = if (i % 2 == 0)
            .{ .ui_commands = glyphs[0..1] }
        else
            .{ .ui_commands = &glyphs, .below_ui = &sprites };
        const stats = try drawer.render(target, frame);
        try std.testing.expectEqual(if (i % 2 == 0) @as(usize, 1) else sprites.len + glyphs.len, stats.draws);
    }
    try drawer.wait();
    const calls = Memory.calls.load(.monotonic) - calls_before;
    const bytes = Memory.bytes.load(.monotonic) - bytes_before;
    if (calls != 0) std.debug.print("Drawer tracking over 64 frames: {d} SDL calls, {d} B\n", .{ calls, bytes });
    try std.testing.expectEqual(0, calls);
    try std.testing.expectEqual(0, bytes);
    if (!device.metal) try checkWarmTrackingBindings(&drawer, target);
}

fn checkWarmTrackingBindings(drawer: *gpu.Drawer, target: gpu.Offscreen) !void {
    const format = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    const render_targets = 6;
    try drawer.warm(.{ .target = target, .swapchain_format = format, .render_targets = render_targets });
    const swapchain = drawer.swapchain_pipelines;
    try drawer.warm(.{ .target = target, .render_targets = render_targets });
    try std.testing.expectEqual(swapchain.glyph.?, drawer.swapchain_pipelines.glyph.?);

    const rgba_targets = drawer.warm_targets.items;
    try std.testing.expectEqual(render_targets - 2, rgba_targets.len);
    const calls = Memory.calls.load(.monotonic);
    // Hold the four buffers simultaneously to exercise the warmed Vulkan pool depth.
    var commands: [4]?*sdl.SDL_GPUCommandBuffer = @splat(null);
    defer for (commands) |cmd| if (cmd) |c| {
        _ = sdl.SDL_CancelGPUCommandBuffer(c);
    };
    for (&commands) |*out| {
        const cmd = try drawer.device.command();
        out.* = cmd;
        try bindTrackingTarget(cmd, target.texture, drawer.pipelines);
        for (rgba_targets) |attachment|
            try bindTrackingTarget(cmd, attachment, drawer.pipelines);
        try bindTrackingTarget(cmd, drawer.warm_swapchain_target.?, swapchain);
    }
    for (&commands) |*out| {
        const cmd = out.*.?;
        out.* = null;
        try std.testing.expect(sdl.SDL_CancelGPUCommandBuffer(cmd));
    }
    try std.testing.expectEqual(calls, Memory.calls.load(.monotonic));
}

fn bindTrackingTarget(cmd: *sdl.SDL_GPUCommandBuffer, texture: *sdl.SDL_GPUTexture, pipelines: @FieldType(gpu.Drawer, "pipelines")) !void {
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
        .texture = texture,
        .load_op = sdl.SDL_GPU_LOADOP_LOAD,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
    }, 1, null) orelse return error.GpuRenderPass;
    pipelines.bindAll(pass);
    sdl.SDL_EndGPURenderPass(pass);
}

test "Fight-shaped warm covers world and UI textures and offscreen passes with defaults" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch {
        std.debug.print("GPU test skipped: {s}\n", .{sdl.SDL_GetError()});
        return error.SkipZigTest;
    };
    defer device.deinit();

    const width = 64;
    const height = 128;
    var window: ?*sdl.SDL_Window = null;
    defer if (window) |w| {
        sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, w);
        sdl.SDL_DestroyWindow(w);
    };
    if (!device.metal) {
        const w = sdl.SDL_CreateWindow("Fight tracking test", width, height, sdl.SDL_WINDOW_RESIZABLE) orelse return error.WindowInit;
        if (sdl.SDL_ClaimWindowForGPUDevice(device.handle, w)) {
            window = w;
        } else {
            sdl.SDL_DestroyWindow(w);
        }
    }
    var main = try gpu.Offscreen.init(device, width, height);
    defer main.deinit();
    var scene = try gpu.Offscreen.init(device, width, height);
    defer scene.deinit();
    var chroma = try gpu.Offscreen.init(device, width, height);
    defer chroma.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 32 });
    defer drawer.deinit();

    const world_count = 8;
    var textures: [world_count + 3]gpu.Texture = undefined;
    var loaded: usize = 0;
    defer for (textures[0..loaded]) |texture| drawer.releaseTexture(texture);
    for (&textures) |*out| {
        out.* = try drawer.loadRgba(&(@as([16]u8, @splat(255))), 2, 2, 8);
        loaded += 1;
    }
    const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 2, .h = 2 };
    const blends = [_]gpu.Blend{ .premultiplied_alpha, .straight_alpha, .replace, .reverse_subtract };
    var world: [world_count]gpu.World = undefined;
    for (&world, 0..) |*out, i| out.* = .{ .sprite = .{
        .texture = textures[i],
        .src = src,
        .dst = .{ .x = @floatFromInt(i), .y = 4, .w = 1, .h = 1 },
        .tint = .white,
        .blend = blends[i % blends.len],
        .filter = if (i < blends.len) .point else .linear,
    } };

    var font: Font = .{ .sdf_from = Font.atlas_id + 1 };
    const bitmap: ui.draw.Glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = Font.glyph_size, .tint = .white };
    var sdf = bitmap;
    sdf.atlas += 1;
    sdf.mode = .sdf;
    const coverage: [64]u8 = @splat(255);
    const uploads = [_]api.Upload{
        .{ .atlas = bitmap.atlas, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &coverage },
        .{ .atlas = sdf.atlas, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &coverage },
    };
    var commands: [5]ui.draw.Command = .{ .{ .glyph = bitmap }, .{ .glyph = sdf }, undefined, undefined, undefined };
    var table: [3]?gpu.Texture = undefined;
    for (&table, 0..) |*out, i| {
        out.* = textures[world_count + i];
        commands[i + 2] = .{ .quad = .{
            .texture = @intCast(i),
            .src = src,
            .dst = .{ .x = @floatFromInt(i), .y = 20, .w = 1, .h = 1 },
            .tint = .white,
        } };
    }
    const ui_layer: gpu.Layer = .{ .ui = .{ .commands = &commands, .textures = &table } };
    const rect: ui.draw.Rect = .{ .x = 0, .y = 0, .w = width, .h = height };
    const scene_sprite: gpu.Sprite = .{ .texture = scene.asTexture(), .src = rect, .dst = rect, .tint = .white, .blend = .replace, .filter = .point };
    var post = [_]gpu.World{ .{ .sprite = scene_sprite }, .{ .sprite = scene_sprite }, .{ .sprite = scene_sprite } };
    post[1].sprite.blend = .red_only;
    post[2].sprite.blend = .blue_only;
    const composite = [_]gpu.World{.{ .sprite = .{
        .texture = chroma.asTexture(),
        .src = rect,
        .dst = rect,
        .tint = .white,
        .blend = .premultiplied_alpha,
        .filter = .linear,
    } }};
    const fight = [_]gpu.Layer{
        .{ .offscreen = .{ .target = scene } },
        .{ .world = &world },
        ui_layer,
        .{ .offscreen = .{ .target = chroma } },
        .{ .world = &post },
        .main,
        .{ .world = &composite },
        ui_layer,
    };

    try drawer.warm(.{
        .width = width,
        .height = height,
        .target = if (window == null) main else null,
        .window = window,
        .frame = .{ .layers = &fight, .text = .{ .engine = font.engine(), .uploads = &uploads } },
    });
    const swapchain = drawer.swapchain_pipelines;
    const hub: gpu.Frame = .{ .layers = &.{ui_layer} };
    // The swapchain still needs its per-image framebuffer cache.
    if (window) |w| {
        for (0..8) |_| _ = try drawer.present(w, hub);
        try drawer.wait();
        try std.testing.expectEqual(swapchain.glyph, drawer.swapchain_pipelines.glyph);
    }
    const calls = Memory.calls.load(.monotonic);
    const bytes = Memory.bytes.load(.monotonic);
    for (0..64) |i| {
        const frame: gpu.Frame = if (i % 2 == 0) hub else .{ .layers = &fight };
        const stats = if (window) |w| try drawer.present(w, frame) else try drawer.render(main, frame);
        try std.testing.expectEqual(if (i % 2 == 0) 1 else @as(usize, 3), stats.passes);
        try std.testing.expectEqual(if (i % 2 == 0) commands.len else world.len + post.len + composite.len + 2 * commands.len, stats.draws);
    }
    try drawer.wait();
    try std.testing.expectEqual(calls, Memory.calls.load(.monotonic));
    try std.testing.expectEqual(bytes, Memory.bytes.load(.monotonic));

    if (window) |w| {
        try checkPresentResize(&drawer, w, width, height);
        sdl.SDL_SetEventFilter(dropPixelSizeEvents, null);
        defer sdl.SDL_SetEventFilter(null, null);
        try checkPresentResize(&drawer, w, width + 16, height);
    }
}

fn dropPixelSizeEvents(_: ?*anyopaque, event: [*c]sdl.SDL_Event) callconv(.c) bool {
    return event.*.type != sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED;
}

fn checkPresentResize(drawer: *gpu.Drawer, window: *sdl.SDL_Window, width: c_int, height: c_int) !void {
    const rect: ui.draw.Rect = .{ .x = @floatFromInt(width + 4), .y = 4, .w = 1, .h = 1 };
    const frame: gpu.Frame = .{ .ui_commands = &.{
        .{ .scissor_push = rect },
        .{ .solid = .{ .dst = rect, .tint = .white } },
        .scissor_pop,
    } };
    try std.testing.expectEqual(0, (try drawer.present(window, frame)).draws);
    try std.testing.expect(sdl.SDL_SetWindowSize(window, width + 16, height));
    try std.testing.expect(sdl.SDL_SyncWindow(window));
    sdl.SDL_PumpEvents();
    try std.testing.expectEqual(1, (try drawer.present(window, frame)).draws);
    try drawer.wait();
}

fn checkCachedPrefix(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    var commands = [_]ui.draw.Command{
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } },
        .{ .solid = .{ .dst = .{ .x = 8, .y = 0, .w = 8, .h = 8 }, .tint = .{ .r = 0, .g = 255, .b = 0, .a = 255 } } },
    };
    var layers = [_]gpu.Layer{
        .{ .ui = .{ .commands = commands[0..1], .revision = 1 } },
        .{ .ui = .{ .commands = commands[1..] } },
    };
    var cached: [32 * 32 * 4]u8 = undefined;
    for (0..8) |i| {
        if (i == 7) {
            // A caller can patch commands in place while keeping the same slice.
            layers[0].ui.revision = 2;
            commands[0].solid.tint.r = 128;
        }
        commands[1].solid.tint.g = @intCast(128 + i);
        const stats = try drawer.render(target.*, .{ .layers = &layers });
        try std.testing.expectEqual(2, stats.quads);
        // The suffix extends the last run without changing the prefix stored for the next frame.
        try std.testing.expectEqual(1, stats.draws);
        try target.readRgba(&cached);
        try std.testing.expectEqual(commands[0].solid.tint.r, cached[0]);
        try std.testing.expectEqual(commands[1].solid.tint.g, cached[8 * 4 + 1]);
    }
    _ = try drawer.render(target.*, .{ .ui_commands = &commands });
    var uncached: [cached.len]u8 = undefined;
    try target.readRgba(&uncached);
    try std.testing.expectEqualSlices(u8, &uncached, &cached);
}

fn checkPaintLayers(drawer: *gpu.Drawer, target: *gpu.Offscreen, counter: *const std.testing.FailingAllocator) !void {
    const commands = [_]ui.draw.Command{.{ .solid = .{
        .dst = .{ .x = 0, .y = 0, .w = 4, .h = 4 },
        .tint = .white,
        .paint_slot = 1,
    } }};
    var head = [_]ui.draw.PaintEntry{ .{}, .{ .color = .{ 1, 0, 0, 1 } } };
    const suffix = [_]ui.draw.PaintEntry{ .{}, .{ .x = .{ 1, 0, 8, 1 }, .color = .{ 0, 1, 0, 1 } } };
    var layers = [_]gpu.Layer{
        .{ .ui = .{ .commands = &commands, .paint_table = &head, .revision = 1 } },
        .{ .ui = .{ .commands = &commands, .paint_table = &suffix } },
    };
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (0..6) |_| {
        _ = try drawer.render(target.*, .{ .layers = &layers });
        try target.readRgba(&pixels);
    }
    const drawer_bytes = counter.allocated_bytes;
    const sdl_calls = Memory.calls.load(.monotonic);
    for (0..64) |frame| {
        const x = frame % 4;
        head[1].x[2] = @floatFromInt(x);
        const stats = try drawer.render(target.*, .{ .layers = &layers });
        try std.testing.expectEqual(if (frame == 0) @as(usize, 0) else 3 * @sizeOf(ui.draw.PaintEntry), stats.paint_upload_bytes);
        try std.testing.expectEqual(@as(usize, 4 * 80), stats.vertex_upload_bytes);
        try target.readRgba(&pixels);
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[x * 4 ..][0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, pixels[8 * 4 ..][0..4]);
    }
    const table_only = try drawer.render(target.*, .{ .layers = layers[0..1] });
    try std.testing.expectEqual(@as(usize, 0), table_only.vertex_upload_bytes);
    try std.testing.expectEqual(2 * @sizeOf(ui.draw.PaintEntry), table_only.paint_upload_bytes);
    try std.testing.expectEqual(drawer_bytes, counter.allocated_bytes);
    try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));

    layers[0].ui.paint_table = &.{};
    try std.testing.expectError(error.BadPaintSlot, drawer.render(target.*, .{ .layers = &layers }));
}

fn checkMovingScissor(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    var commands = [_]ui.draw.Command{
        .{ .scissor_push = .{ .x = 0, .y = 0, .w = 8, .h = 8 } },
        .{ .paint_scissor_push = .{ .bounds = .{ .x = 9, .y = 0, .w = 4, .h = 4 }, .slot = 1 } },
        .{ .solid = .{ .dst = .{ .x = 9, .y = 0, .w = 8, .h = 4 }, .tint = .white, .paint_slot = 1 } },
        .scissor_pop,
        .scissor_pop,
        .{ .solid = .{ .dst = .{ .x = 0, .y = 9, .w = 4, .h = 4 }, .tint = .white } },
    };
    var table = [_]ui.draw.PaintEntry{ .{}, .{} };
    var layers = [_]gpu.Layer{.{ .ui = .{
        .commands = &commands,
        .paint_table = &table,
        .revision = 1,
    } }};
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (0..4) |_| {
        const stats = try drawer.render(target.*, .{ .layers = &layers });
        try std.testing.expectEqual(@as(usize, 1), stats.draws);
        try target.readRgba(&pixels);
    }
    table[1].x[2] = -5;
    commands[5].solid.tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    layers[0].ui.revision = 2;
    layers[0].ui.patched = .{ .begin = 5, .end = 6 };
    const stats = try drawer.render(target.*, .{ .layers = &layers });
    try std.testing.expectEqual(@as(usize, 2), stats.draws);
    try std.testing.expectEqual(@as(usize, 4 * 80), stats.vertex_upload_bytes);
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[3 * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, pixels[4 * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[8 * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[9 * 32 * 4 ..][0..4]);
}

fn checkScreenPatches(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const white = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(white);
    const blue = try drawer.loadRgba(&.{ 0, 0, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(blue);
    const size: ui.schema.Size = .{ .w = .{ .px = 4 }, .h = .{ .px = 4 } };
    const model: ui.uib.Model = .{
        .documents = scroll_model.documents,
        .textures = &.{.{ .path = "white.png", .width = 1, .height = 1 }},
        .nodes = &.{
            .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 5, .component = null, .local = .{ .name = "Viewport", .clip = true } },
            .{ .end = 5, .component = null, .local = .{ .name = "Scroll" } },
            .{ .end = 4, .component = null, .local = .{ .name = "Row", .size = size, .offset = .{ 0, 8 }, .sprite = .{ .tex = "white.png" } } },
            .{ .end = 5, .component = null, .local = .{ .name = "OtherRow", .size = size, .offset = .{ 0, 16 }, .sprite = .{ .tex = "white.png" } } },
            .{ .end = 6, .component = null, .local = .{ .name = "Timer", .offset = .{ 16, 0 }, .text = .{ .style = "fixture", .str = .{ .literal = "A" } } } },
        },
    };
    var font: Font = .{};
    var project: ui.Project = .{ .arena = .init(std.testing.allocator), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(std.testing.allocator, "Screen", .{ .pixels = .{ 32, 32 }, .engine = font.engine() });
    defer screen.deinit();
    const scroll = screen.node(2);
    const row = screen.node(3);
    const timer = screen.node(5);
    const id = try screen.registerTexture("runtime", 1, 1, null);
    const textures = [_]?gpu.Texture{ white, blue };
    var revision: u64 = 0;
    const upload_quads = [_]usize{ 3, 3, 3, 1, 2, 2, 2, 1, 1, 0, 3 };
    var pixels: [32 * 32 * 4]u8 = undefined;
    for (upload_quads, 0..) |quads, i| {
        const y: i32 = 1 + @as(i32, @intCast(i % 4));
        try scroll.setPositionOffset(.{ 0, @floatFromInt(-y) });
        switch (i) {
            3 => try timer.set(.text, .{ .literal = "B" }),
            4 => try row.set(.tint, "#FF00FF"),
            6 => try timer.set(.text, .{ .literal = "A" }),
            10 => try row.setTexture(id),
            else => {},
        }
        const display = try screen.collectPaint(true);
        try std.testing.expectEqual(@as(usize, 2), display.list.paint_table.len);
        const patched = i == 3 or i == 4 or i == 6 or i == 10;
        try std.testing.expectEqual(i == 0 or patched, display.changed);
        try std.testing.expectEqual(patched, display.patched != null);
        if (display.changed) revision += 1;
        const stats = try drawer.render(target.*, .{
            .layers = &.{.{ .ui = .{
                .commands = display.list.commands,
                .paint_table = display.list.paint_table,
                .textures = &textures,
                .canvas_scale = display.canvas_scale,
                .revision = revision,
                .patched = display.patched,
            } }},
            .text = .capture(font.engine()),
        });
        try std.testing.expectEqual(quads * 4 * 80, stats.vertex_upload_bytes);
        try target.readRgba(&pixels);
        const color: [4]u8 = if (i < 4) .{ 255, 255, 255, 255 } else if (i < 10) .{ 255, 0, 255, 255 } else .{ 0, 0, 255, 255 };
        const offset: usize = @intCast((8 - y) * 32 * 4);
        try std.testing.expectEqualSlices(u8, &color, pixels[offset..][0..4]);
        try std.testing.expectEqual(@as(u8, if (i >= 3 and i < 6) 128 else 255), pixels[16 * 4]);
    }
    try std.testing.expectEqual(@as(u64, 1), screen.cache.rebuilds);
    try std.testing.expectEqual(@as(u64, 4), screen.cache.patches);
}

fn checkMirroredSprite(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const texture = try drawer.loadRgba(&.{
        255, 0,  0,  255, 0,  255, 0,   255, 0,   0,   255, 255,
        32,  64, 96, 255, 16, 128, 8,   255, 0,   255, 255, 255,
        8,   64, 32, 255, 96, 8,   128, 255, 128, 32,  255, 255,
    }, 3, 3, 12);
    defer drawer.releaseTexture(texture);
    const model: ui.uib.Model = .{
        .documents = scroll_model.documents,
        .textures = &.{.{ .path = "mirror.png", .width = 3, .height = 3 }},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root", .clip = true } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Sprite",
                .anchor = .center,
                .pivot = .{ 0.5, 0.5 },
                .size = .{ .w = .{ .px = 12 }, .h = .{ .px = 12 } },
                .sprite = .{ .tex = "mirror.png" },
                .dynamic = .{ .transform = true },
            } },
        },
    };
    var project: ui.Project = .{ .arena = .init(std.testing.allocator), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(std.testing.allocator, "Screen", .{ .pixels = .{ 32, 32 } });
    defer screen.deinit();
    const sprite = screen.node(1);
    var reference: [32 * 32 * 4]u8 = undefined;
    var mirrored: [32 * 32 * 4]u8 = undefined;
    for ([_]f32{ 0, 180 }) |angle| {
        try sprite.set(.rotation, angle);
        try sprite.setPaintTransform(.{});
        const original = try screen.collectPaint(true);
        _ = try drawer.render(target.*, .{
            .ui_commands = original.list.commands,
            .ui_paint_table = original.list.paint_table,
            .ui_textures = &.{texture},
        });
        try target.readRgba(&reference);
        try std.testing.expect(reference[(12 * 32 + 12) * 4] != 0);

        try sprite.setPaintTransform(.{ .sx = -1 });
        for ([_]bool{ true, false }) |table| {
            const display = try screen.collectPaint(table);
            if (table and angle != 0) {
                try std.testing.expect(!display.changed);
                try std.testing.expectEqual(-1, display.list.paint_table[1].x[0]);
            }
            _ = try drawer.render(target.*, .{
                .ui_commands = display.list.commands,
                .ui_paint_table = display.list.paint_table,
                .ui_textures = &.{texture},
            });
            try target.readRgba(&mirrored);
            try expectHorizontalFlip(&reference, &mirrored);
        }
    }
}

fn checkMirroredGlyph(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    var font: Font = .{};
    const engine = font.engine();
    var project: ui.Project = .{ .arena = .init(std.testing.allocator), .model = scroll_model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(std.testing.allocator, "Screen", .{ .pixels = .{ 32, 32 }, .engine = engine });
    defer screen.deinit();
    const original = try screen.collect();
    for (0..8) |y| @memset(font.coverage[y * 8 ..][0..3], 64);
    _ = try drawer.render(target.*, .{ .ui_commands = original.list.commands, .text = .capture(engine) });
    var reference: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&reference);
    try std.testing.expectEqual(64, reference[0]);

    try screen.node(0).setPaintTransform(.{ .sx = -1 });
    const display = try screen.collect();
    _ = try drawer.render(target.*, .{ .ui_commands = display.list.commands, .text = .capture(engine) });
    var mirrored: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&mirrored);
    try expectHorizontalFlip(&reference, &mirrored);
}

fn expectHorizontalFlip(reference: *const [32 * 32 * 4]u8, mirrored: *const [32 * 32 * 4]u8) !void {
    for (0..32) |y| for (0..32) |x| {
        const dst = (y * 32 + x) * 4;
        const src = (y * 32 + (31 - x)) * 4;
        try std.testing.expectEqualSlices(u8, reference[src..][0..4], mirrored[dst..][0..4]);
    };
}

fn checkWarmShapedFrames(device: gpu.Device, target: *gpu.Offscreen) !void {
    var ui_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var engine_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(drawer_counts.allocator(), device, .{});
    defer drawer.deinit();
    var shaped = try host.text.Engine.init(engine_counts.allocator(), .failing, .{});
    defer shaped.deinit();
    _ = try shaped.addStyle(.{ .name = "fixture", .fonts = host.text.bundled_fonts[0..1], .size = 12, .mode = .bitmap });
    const engine = shaped.apiEngine();
    var project: ui.Project = .{ .arena = .init(std.testing.allocator), .model = scroll_model, .content_hash = 0 };
    defer project.deinit();
    var screens: [4]ui.Screen = undefined;
    var created: usize = 0;
    defer for (screens[0..created]) |*screen| screen.deinit();
    for (&screens) |*screen| {
        screen.* = try project.create(ui_counts.allocator(), "Screen", .{ .pixels = .{ 32, 32 }, .engine = engine });
        created += 1;
    }
    const scroll = screens[0].runtime.find("Scroll").?;
    const label = screens[0].runtime.find("Scroll/Label").?;
    // The second screen shares the page's first glyph. The HUD introduces a new glyph.
    for (&screens, 0..) |*screen, i| {
        try screen.node(scroll).set(.y, @floatFromInt(i * 6));
        try screen.node(label).set(.text, .{ .literal = if (i == 3) "C" else "B" });
    }
    var textures: [3]?gpu.Texture = @splat(null);
    defer for (textures) |tex| if (tex) |t| drawer.releaseTexture(t);
    var world: [4]gpu.World = undefined;
    world[0] = .{ .solid = .{ .dst = .{ .x = 30, .y = 30, .w = 2, .h = 2 }, .tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } };
    for (&textures, 0..) |*tex, i| {
        tex.* = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
        world[i + 1] = .{ .sprite = .{
            .texture = tex.*.?,
            .tint = .white,
            .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
            .dst = .{ .x = @floatFromInt(28 - i), .y = 30, .w = 1, .h = 1 },
        } };
    }
    try screens[0].node(scroll).setPositionOffset(.{ 0, 1 });
    try screens[0].node(label).setDynamicPaint(.{ .color = true });
    var layers: [5]gpu.Layer = undefined;
    layers[1] = .{ .world = &world };
    try collectWarmLayers(&screens, &layers);
    const boot_text: gpu.Text = .capture(engine);
    try std.testing.expect(boot_text.uploads.len > 0);
    const start = sdl.SDL_GetTicksNS();
    try drawer.warm(.{ .target = target.*, .frame = .{ .layers = &layers, .text = boot_text } });
    const elapsed_ms = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS() - start)) / 1_000_000;
    std.debug.print("Drawer.warm: {d:.3} ms\n", .{elapsed_ms});

    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for ([_]usize{ 1, 6, 18 }) |top| {
        var visible = false;
        for (top..top + 6) |y| for (0..8) |x| {
            visible = visible or pixels[(y * 32 + x) * 4] != 0;
        };
        try std.testing.expect(visible);
    }
    const frames: usize = 64;
    for ([_]bool{ false, true }) |rich| {
        for (0..2) |phase| {
            const ui_bytes = ui_counts.allocated_bytes;
            const engine_bytes = engine_counts.allocated_bytes;
            var uploads_seen: usize = 0;
            const drawer_bytes = drawer_counts.allocated_bytes;
            const sdl_bytes = Memory.bytes.load(.monotonic);
            const sdl_calls = Memory.calls.load(.monotonic);
            for (0..frames) |i| {
                try screens[0].node(scroll).setPositionOffset(.{ 0, if (i % 2 == 0) 1 else 2 });
                try screens[0].node(label).setPaintTransform(.{
                    .tint = .{ .r = if (i % 2 == 0) 255 else 192, .g = 255, .b = 255, .a = 255 },
                });
                if (rich) {
                    const styles: []const ui.text_api.RichStyle = if (i % 2 == 0)
                        &.{.{ .bold = true, .underline = true, .link = 1 }}
                    else
                        &.{.{ .italic = true, .underline = true, .link = 1, .tint = .{ 255, 192, 64, 255 } }};
                    try screens[0].node(label).setRich(.{
                        .text = if (i % 2 == 0) "B" else "A",
                        .attrs = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = styles },
                        .links = &.{"details"},
                        .slots = &.{},
                    });
                } else {
                    try screens[0].node(label).set(.text, .{ .literal = if (i % 2 == 0) "B" else "A" });
                }
                try collectWarmLayers(&screens, &layers);
                const snapshot: gpu.Text = .capture(engine);
                uploads_seen += snapshot.uploads.len;
                const stats = try drawer.render(target.*, .{ .layers = &layers, .text = snapshot });
                try std.testing.expectEqual(if (rich) @as(usize, 9) else 8, stats.quads);
                try std.testing.expectEqual(1, stats.passes);
                try std.testing.expectEqual(6, stats.draws);
                try std.testing.expect(stats.paint_upload_bytes > 0 or i >= 3);
            }
            try drawer.wait();
            const allocs = Memory.calls.load(.monotonic) - sdl_calls;
            const bytes = Memory.bytes.load(.monotonic) - sdl_bytes;
            if (phase == 0) {
                if (!rich) try std.testing.expect(uploads_seen > 0);
            } else {
                try std.testing.expectEqual(0, uploads_seen);
                const actual_engine_bytes = engine_counts.allocated_bytes - engine_bytes;
                const actual_ui_bytes = ui_counts.allocated_bytes - ui_bytes;
                const actual_drawer_bytes = drawer_counts.allocated_bytes - drawer_bytes;
                std.debug.print("Layered {s} text and scroll, {d} measured frames: UI {d} B, text engine {d} B, drawer {d} B, SDL {d} allocation calls and {d} requested bytes\n", .{ if (rich) "rich" else "plain", frames, actual_ui_bytes, actual_engine_bytes, actual_drawer_bytes, allocs, bytes });
                try std.testing.expectEqual(0, actual_ui_bytes);
                try std.testing.expectEqual(0, actual_engine_bytes);
                try std.testing.expectEqual(0, actual_drawer_bytes);
            }
            try std.testing.expectEqual(0, allocs);
            try std.testing.expectEqual(0, bytes);
        }
    }
    try checkLayerOrder(&drawer, target);
    try checkBlendAndFilter(&drawer, target);
    try checkCachedPrefix(&drawer, target);
}

fn collectWarmLayers(screens: *[4]ui.Screen, layers: *[5]gpu.Layer) !void {
    for (screens, [_]usize{ 0, 2, 3, 4 }) |*screen, slot| {
        const collected = try screen.collectPaint(true);
        try std.testing.expectEqual(0, collected.uploads.len);
        layers[slot] = .{ .ui = .{ .commands = collected.list.commands, .paint_table = collected.list.paint_table } };
    }
}

fn checkLayerOrder(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const colors = [_]ui.draw.Color{
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 255, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 255, .a = 255 },
        .{ .r = 0, .g = 255, .b = 255, .a = 255 },
        .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    const tex = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(tex);
    const source: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
    const textures: []const ?gpu.Texture = &.{tex};
    var quads: [colors.len]ui.draw.Command = undefined;
    for (&quads, colors, 0..) |*command, color, i| {
        const x: f32 = @floatFromInt(4 * i);
        command.* = .{ .quad = .{ .texture = 0, .src = source, .dst = .{ .x = x, .y = 0, .w = 32 - x, .h = 32 }, .tint = color } };
    }
    const layers: []const gpu.Layer = &.{
        .{ .ui = .{ .commands = quads[0..1], .textures = textures } }, // Page
        .{ .world = &.{.{ .sprite = .{
            .texture = tex,
            .src = source,
            .dst = quads[1].quad.dst,
            .tint = colors[1],
        } }} },
        .{ .ui = .{ .commands = quads[2..3], .textures = textures } }, // Popup
        .{ .ui = .{ .commands = quads[3..4], .textures = textures } }, // Overlay
        .{ .ui = .{ .commands = quads[4..5], .textures = textures } }, // HUD
    };
    const stats = try drawer.render(target.*, .{ .layers = layers });
    try std.testing.expectEqual(5, stats.quads);
    try std.testing.expectEqual(1, stats.passes);
    try std.testing.expectEqual(1, stats.draws);
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (0..32) |y| for (0..32) |x| {
        const want = colors[@min(x / 4, colors.len - 1)];
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b, want.a }, pixels[(y * 32 + x) * 4 ..][0..4]);
    };
}

fn checkBlendAndFilter(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const white = ui.draw.Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const tex = try drawer.loadRgba(&.{ 0, 0, 0, 255, 255, 255, 255, 255 }, 2, 1, 8);
    defer drawer.releaseTexture(tex);
    const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 2, .h = 1 };
    const strip: ui.draw.Rect = .{ .x = 0, .y = 1, .w = 4, .h = 1 };
    const commands: []const ui.draw.Command = &.{
        .{ .quad = .{ .texture = 0, .src = src, .dst = strip, .tint = white } },
        .{ .quad = .{ .texture = 0, .src = src, .dst = .{ .x = 0, .y = 2, .w = 4, .h = 1 }, .tint = white } },
    };
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = src,
        .dst = .{ .x = 4, .y = 1, .w = 4, .h = 1 },
        .tint = white,
        .filter = .point,
    };
    const cases = [_]struct { blend: gpu.Blend, want: [4]u8 }{
        .{ .blend = .straight_alpha, .want = .{ 96, 92, 88, 255 } },
        .{ .blend = .premultiplied_alpha, .want = .{ 160, 144, 128, 255 } },
        .{ .blend = .additive, .want = .{ 128, 132, 136, 255 } },
        .{ .blend = .additive_premultiplied, .want = .{ 192, 184, 176, 255 } },
        .{ .blend = .replace, .want = .{ 128, 104, 80, 128 } },
        .{ .blend = .reverse_subtract, .want = .{ 0, 0, 16, 255 } },
        .{ .blend = .red_only, .want = .{ 128, 80, 96, 255 } },
        .{ .blend = .green_only, .want = .{ 64, 104, 96, 255 } },
        .{ .blend = .blue_only, .want = .{ 64, 80, 80, 255 } },
    };
    var solids: [cases.len]gpu.World = undefined;
    for (&solids, cases, 0..) |*solid, item, i| solid.* = .{ .solid = .{
        .dst = .{ .x = @floatFromInt(i), .y = 0, .w = 1, .h = 1 },
        .tint = .{ .r = 128, .g = 104, .b = 80, .a = 128 },
        .blend = item.blend,
    } };
    var linear = sprite;
    linear.dst.y += 1;
    linear.filter = .linear;
    const layers: []const gpu.Layer = &.{
        .{ .world = &solids },
        .{ .world = &.{ .{ .sprite = sprite }, .{ .sprite = linear } } },
        .{ .ui = .{ .commands = commands, .textures = &.{tex}, .filters = &.{ .linear, .point } } },
    };
    const stats = try drawer.render(target.*, .{
        .layers = layers,
        .clear = .{ .r = 64, .g = 80, .b = 96, .a = 255 },
    });
    try std.testing.expectEqual(cases.len + 4, stats.quads);
    // The four common modes share one draw. Neighboring linear quads merge across layers.
    try std.testing.expectEqual(9, stats.draws);
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (cases, 0..) |item, i| {
        for (item.want, pixels[4 * i ..][0..4]) |want, got| {
            try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)), @as(f32, @floatFromInt(got)), 1);
        }
    }
    const point: [4]u8 = .{ 0, 0, 255, 255 };
    const interpolated: [4]u8 = .{ 0, 64, 191, 255 };
    for (0..4) |i| {
        try std.testing.expectEqual(point[i], pixels[(2 * 32 + i) * 4]);
        try std.testing.expectEqual(point[i], pixels[(32 + 4 + i) * 4]);
        try std.testing.expectEqual(interpolated[i], pixels[(32 + i) * 4]);
        try std.testing.expectEqual(interpolated[i], pixels[(2 * 32 + 4 + i) * 4]);
    }
    try std.testing.expectError(error.BadFilterCount, drawer.render(target.*, .{ .layers = &.{
        .{ .ui = .{ .commands = commands, .textures = &.{tex}, .filters = &.{.linear} } },
    } }));

    _ = try drawer.render(target.*, .{
        .layers = &.{.{ .world = solids[2..4] }},
        .clear = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    });
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 64, 52, 40, 0, 128, 104, 80, 0 }, pixels[8..16]);
}

fn checkOffscreenTexture(device: gpu.Device, target: *gpu.Offscreen) !void {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16, .upload_bytes = 0 });
    defer drawer.deinit();
    var low = try gpu.Offscreen.init(device, 2, 2);
    defer low.deinit();

    const left: ui.draw.Color = .{ .r = 20, .g = 80, .b = 140, .a = 255 };
    const right: ui.draw.Color = .{ .r = 200, .g = 40, .b = 60, .a = 255 };
    const background: ui.draw.Color = .{ .r = 7, .g = 11, .b = 13, .a = 255 };
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const under: gpu.World = .{ .solid = .{
        .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 },
        .tint = background,
    } };
    const stripe: gpu.World = .{ .solid = .{
        .dst = .{ .x = 1, .y = 0, .w = 1, .h = 2 },
        .tint = right,
    } };
    const zoom: gpu.Sprite = .{
        .texture = low.asTexture(),
        .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 },
        .dst = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .tint = white,
        .blend = .replace,
    };
    var offset = zoom;
    offset.dst.x += 4;
    offset.blend = .red_only;
    const frame: gpu.Frame = .{ .layers = &.{
        .{ .world = &.{under} },
        .{ .offscreen = .{ .target = low, .clear = left } },
        .{ .world = &.{stripe} },
        .main,
        .{ .world = &.{ .{ .sprite = zoom }, .{ .sprite = offset } } },
    } };
    try std.testing.expectError(error.PrimaryTargetAlias, drawer.render(target.*, .{ .layers = &.{
        .{ .offscreen = .{ .target = target.* } },
    } }));
    var foreign = zoom;
    foreign.texture.owner = @ptrFromInt(1);
    try std.testing.expectError(error.WrongDevice, drawer.render(target.*, .{ .layers = &.{
        .{ .world = &.{.{ .sprite = foreign }} },
    } }));
    const feedback: gpu.Layer = .{ .world = &.{.{ .sprite = zoom }} };
    try std.testing.expectError(error.TextureFeedback, drawer.render(low, .{ .layers = &.{feedback} }));
    try std.testing.expectError(error.TextureFeedback, drawer.render(target.*, .{ .layers = &.{
        .{ .offscreen = .{ .target = low } }, feedback,
    } }));

    // Drain earlier texture and index uploads before warming the offscreen path.
    // SDL recycles command buffers and descriptor caches as fences signal. Keep
    // one submission in flight during both phases so timing cannot change pool use.
    try std.testing.expect(sdl.SDL_WaitForGPUIdle(device.handle));
    const frames: usize = 64;
    for (0..2) |phase| {
        const bytes = counter.allocated_bytes;
        const sdl_calls = Memory.calls.load(.monotonic);
        for (0..frames) |_| {
            const stats = try drawer.render(target.*, frame);
            try std.testing.expectEqual(3, stats.passes);
            try std.testing.expectEqual(4, stats.draws);
            try drawer.wait();
        }
        if (phase == 1) {
            const allocated = counter.allocated_bytes - bytes;
            const allocs = Memory.calls.load(.monotonic) - sdl_calls;
            std.debug.print("Offscreen texture, {d} measured frames: drawer {d} B, SDL {d} allocation calls\n", .{ frames, allocated, allocs });
            try std.testing.expectEqual(0, allocated);
            try std.testing.expectEqual(0, allocs);
        }
    }

    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (0..32) |y| for (0..32) |x| {
        var want = background;
        if (y < 16) {
            if (x < 16) want = if (x < 8) left else right;
            if (x >= 4 and x < 20) want.r = if (x < 12) left.r else right.r;
        }
        try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b, want.a }, pixels[(y * 32 + x) * 4 ..][0..4]);
    };

    // With no original primary layers, the first offscreen pass runs before the main clear.
    const stats = try drawer.render(target.*, .{ .layers = frame.layers[1..] });
    try std.testing.expectEqual(2, stats.passes);
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[pixels.len - 4 ..]);
}

fn checkOffscreenAlpha(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    var low = try gpu.Offscreen.init(drawer.device, 2, 2);
    defer low.deinit();
    const rect: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 2, .h = 2 };
    const red: gpu.World = .{ .solid = .{ .dst = rect, .tint = .{ .r = 255, .g = 0, .b = 0, .a = 128 } } };
    const blue: ui.draw.Color = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const sprite: gpu.World = .{ .sprite = .{
        .texture = low.asTexture(),
        .src = rect,
        .dst = rect,
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .premultiplied_alpha,
    } };
    _ = try drawer.render(target.*, .{ .clear = blue, .layers = &.{
        .{ .offscreen = .{ .target = low, .clear = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } },
        .{ .world = &.{red} },
        .main,
        .{ .world = &.{sprite} },
    } });
    var low_pixels: [2 * 2 * 4]u8 = undefined;
    try low.readRgba(&low_pixels);
    for (0..4) |i| {
        try std.testing.expectEqualSlices(u8, &.{ 128, 0, 0, 128 }, low_pixels[i * 4 ..][0..4]);
    }
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    const composited = pixels;
    for (0..2) |y| for (0..2) |x| {
        try std.testing.expectEqualSlices(u8, &.{ 128, 0, 127, 255 }, pixels[(y * 32 + x) * 4 ..][0..4]);
    };

    _ = try drawer.render(target.*, .{ .clear = blue, .layers = &.{
        .{ .offscreen = .{ .target = low, .clear = null } },
        .main,
        .{ .world = &.{sprite} },
    } });
    try target.readRgba(&pixels);
    try std.testing.expectEqualSlices(u8, &composited, &pixels);
}

fn expectCachedFrame(cached: *gpu.Drawer, reference: *gpu.Drawer, ct: *gpu.Offscreen, rt: *gpu.Offscreen, layers: []const gpu.Layer, text: ?gpu.Text, label: []const u8) !void {
    var ref_layers: [5]gpu.Layer = undefined;
    const baseline = ref_layers[0..layers.len];
    @memcpy(baseline, layers);
    baseline[0].ui.revision = null;
    const a = try cached.render(ct.*, .{ .layers = layers, .text = text });
    const b = try reference.render(rt.*, .{ .layers = baseline, .text = text });
    try std.testing.expectEqual(b.quads, a.quads);
    try std.testing.expectEqual(b.draws, a.draws);
    try std.testing.expectEqual(b.passes, a.passes);
    const n = @as(usize, ct.width) * ct.height * 4;
    var pa: [64 * 64 * 4]u8 = undefined;
    var pb: [64 * 64 * 4]u8 = undefined;
    try ct.readRgba(pa[0..n]);
    try rt.readRgba(pb[0..n]);
    std.testing.expectEqualSlices(u8, pb[0..n], pa[0..n]) catch |err| {
        std.debug.print("Cached frame mismatch: {s}\n", .{label});
        return err;
    };
}

test "cached UI prefix matches uncached frames through atlas growth and recovery" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    const opts: gpu.Options = .{
        .max_quads = 32,
        .bitmap = .{ .width = 8, .height = 8, .layers = 2 },
        .sdf = .{ .width = 8, .height = 8, .layers = 1 },
        .max_atlas_layers = 8,
        .sdf_scale_override = 1,
    };
    var cached = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer cached.deinit();
    var reference = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer reference.deinit();
    var ct = try gpu.Offscreen.init(device, 32, 32);
    defer ct.deinit();
    var rt = try gpu.Offscreen.init(device, 32, 32);
    defer rt.deinit();
    var ct2 = try gpu.Offscreen.init(device, 24, 40);
    defer ct2.deinit();
    var rt2 = try gpu.Offscreen.init(device, 24, 40);
    defer rt2.deinit();

    var font: Font = .{ .sdf_from = 100 };
    const engine = font.engine();
    const full: [64]u8 = @splat(255);
    // Sample near the outline threshold so changing canvas_scale changes the pixels.
    const sdfpix: [64]u8 = @splat(106);
    const half: [64]u8 = @splat(100);
    const first_uploads = [_]api.Upload{
        .{ .atlas = 7, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full },
        .{ .atlas = 100, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &sdfpix },
    };
    const red: ui.draw.Color = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    var head_cmds = [_]ui.draw.Command{
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .tint = red } },
        .{ .glyph = .{ .atlas = 7, .mode = .bitmap, .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = 8, .y = 0, .w = 8, .h = 8 }, .tint = white } },
        .{ .scissor_push = .{ .x = 0, .y = 8, .w = 12, .h = 12 } },
        .{ .solid = .{ .dst = .{ .x = 0, .y = 8, .w = 20, .h = 8 }, .tint = .{ .r = 0, .g = 0, .b = 255, .a = 255 }, .affine = .{ .xx = 0.9, .xy = 0.2, .yx = -0.2, .yy = 0.9, .dx = 1, .dy = 2 } } },
        .scissor_pop,
        .{ .glyph = .{ .atlas = 100, .mode = .sdf, .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = 16, .y = 26, .w = 12, .h = 12 }, .tint = white, .outline = .{ .width = 1, .color = red }, .shadow = .{ .offset = .{ 1, 1 }, .color = red } } },
    };
    var head: gpu.UiLayer = .{ .commands = &head_cmds, .revision = 1, .canvas_scale = 1 };
    var world: [4]gpu.World = undefined;
    for (&world, 0..) |*w, i| w.* = .{ .solid = .{ .dst = .{ .x = @floatFromInt(4 * i), .y = 24, .w = 4, .h = 4 }, .tint = .{ .r = 0, .g = @intCast(60 * i), .b = 0, .a = 255 } } };
    const tail_ui = [_]ui.draw.Command{.{ .glyph = .{ .atlas = 7, .mode = .bitmap, .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = 20, .y = 0, .w = 8, .h = 8 }, .tint = .{ .r = 9, .g = 99, .b = 199, .a = 255 } } }};

    // 0..7: steady head, suffix length changes every frame (shrink/grow across all three slots).
    for (0..8) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0..i % 5 -| 1] }, .{ .ui = .{ .commands = tail_ui[0 .. i % 2] } } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, if (i == 0) gpu.Text{ .engine = engine, .uploads = &first_uploads } else null, "steady");
        try std.testing.expect(cached.prefix != null);
    }
    // canvas_scale change with same revision.
    head.canvas_scale = 2;
    for (0..4) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0..i] } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "canvas_scale");
    }
    // In-place patch with revision bump (tint and glyph UV) mid-ring.
    head_cmds[1].glyph.src = .{ .x = 2, .y = 2, .w = 4, .h = 4 };
    head_cmds[0].solid.tint.g = 77;
    head.revision = 2;
    for (0..4) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0 .. 3 - i % 3] } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "patch");
    }
    // Atlas texture recreation (pages 8,9 exceed 2 layers) with unchanged head; no vertex growth.
    const grow_uploads = [_]api.Upload{
        .{ .atlas = 8, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &half },
        .{ .atlas = 9, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &half },
        .{ .atlas = 7, .x = 0, .y = 0, .w = 4, .h = 4, .pixels = half[0..16] },
    };
    const vertex_capacity = cached.batch.vertices.len;
    const before_atlas = cached.arrays[0].handle;
    for (&cached.slots) |*slot| try std.testing.expect(slot.prefix_uploaded);
    for (0..5) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0..2] } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, if (i == 0) gpu.Text{ .engine = engine, .uploads = &grow_uploads } else null, "atlas growth");
        if (i == 0) {
            try std.testing.expectEqual(vertex_capacity, cached.batch.vertices.len);
            try std.testing.expect(before_atlas != cached.arrays[0].handle);
            // Other slots must upload the rebuilt prefix when reused.
            const next = cached.next_slot;
            try std.testing.expect(!cached.slots[next].prefix_uploaded);
        }
    }
    // Alternate target sizes. Only the taller target reveals the bottom of the SDF glyph.
    for (0..6) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0 .. i % 3] } };
        if (i % 2 == 0)
            try expectCachedFrame(&cached, &reference, &ct2, &rt2, &layers, null, "size B")
        else
            try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "size A");
    }
    // Error in the suffix after a cache hit, then recovery.
    const bad = [_]ui.draw.Command{.{ .quad = .{ .texture = 3, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .tint = white } }};
    {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0..1] }, .{ .ui = .{ .commands = &bad } } };
        try std.testing.expect(cached.prefix != null);
        try std.testing.expectError(error.BadTextureId, cached.render(ct, .{ .layers = &layers }));
    }
    for (0..4) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0 .. i + 1] } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "after error");
    }
    // Switch away from the cached primary pass, then resume the primary target.
    var side = try gpu.Offscreen.init(device, 16, 16);
    defer side.deinit();
    for (0..4) |i| {
        const layers = [_]gpu.Layer{
            .{ .ui = head },
            .{ .offscreen = .{ .target = side } },
            .{ .world = world[0..2] },
            .main,
            .{ .world = world[0 .. i + 1] },
        };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "offscreen suffix");
    }

    // Options mutated between frames.
    cached.options.linear = true;
    reference.options.linear = true;
    for (0..3) |i| {
        const layers = [_]gpu.Layer{ .{ .ui = head }, .{ .world = world[0 .. i + 1] } };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "options");
    }

    // Shared bindings can change in place outside a reported command patch.
    const red_texture = try cached.loadRgba(&.{ 255, 0, 0, 255, 255, 0, 0, 255 }, 2, 1, 8);
    defer cached.releaseTexture(red_texture);
    const split_texture = try cached.loadRgba(&.{ 0, 255, 0, 255, 0, 0, 255, 255 }, 2, 1, 8);
    defer cached.releaseTexture(split_texture);
    var textures = [_]?gpu.Texture{red_texture};
    var filters = [_]?gpu.Filter{ .point, null };
    var commands = [_]ui.draw.Command{
        .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .dst = .{ .x = 0, .y = 0, .w = 16, .h = 8 }, .tint = white } },
        head_cmds[0],
    };
    commands[1].solid.dst.x = 16;
    var layers = [_]gpu.Layer{.{ .ui = .{
        .commands = &commands,
        .textures = &textures,
        .filters = &filters,
        .revision = 1,
    } }};
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "original binding");

    textures[0] = split_texture;
    commands[1].solid.tint.g = 150;
    layers[0].ui.revision = 2;
    layers[0].ui.patched = .{ .begin = 1, .end = 2 };
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "patch with texture swap");

    filters[0] = .linear;
    commands[1].solid.tint.g = 200;
    layers[0].ui.revision = 3;
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "patch with filter swap");
}

test "cached UI prefix patches a rect list that keeps its quad count in place, and rebuilds when the count changes" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    const opts: gpu.Options = .{ .max_quads = 32 };
    var cached = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer cached.deinit();
    var reference = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer reference.deinit();
    var ct = try gpu.Offscreen.init(device, 32, 32);
    defer ct.deinit();
    var rt = try gpu.Offscreen.init(device, 32, 32);
    defer rt.deinit();

    var items: [6]ui.draw.RectFill = undefined;
    const Plot = struct {
        fn fill(out: []ui.draw.RectFill, frame: usize) void {
            for (out, 0..) |*item, i| {
                const v: u8 = @intCast((frame * 37 + i * 41) % 256);
                const x: f32 = @floatFromInt(i * 4);
                const h: f32 = @floatFromInt(4 + (frame + i) % 12);
                item.* = .{ .rect = .{ .x = x, .y = 24 - h, .w = 3, .h = h }, .tint = .{ .r = v, .g = 255 - v, .b = @intCast(i * 40), .a = 255 } };
            }
        }
    };
    Plot.fill(&items, 0);
    var commands = [_]ui.draw.Command{
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .tint = .{ .r = 20, .g = 20, .b = 60, .a = 255 } } },
        .{ .rects = .{ .items = &items, .node = .{ .x = 2, .y = 2, .w = 26, .h = 26 }, .k = .{ 1, 1 }, .b = .{ 0, 0 }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 200 } } },
        .{ .solid = .{ .dst = .{ .x = 24, .y = 24, .w = 6, .h = 6 }, .tint = .{ .r = 255, .g = 255, .b = 0, .a = 255 } } },
    };
    var layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands, .revision = 1 } }};
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects first frame");
    try std.testing.expectEqual(1, cached.prefix_builds);

    // New colours and positions, the same length: patched in place, the same pixels as a rebuild.
    for (1..6) |frame| {
        Plot.fill(&items, frame);
        layers[0].ui.revision.? += 1;
        layers[0].ui.patched = .{ .begin = 1, .end = 2 };
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects patched");
        try std.testing.expectEqual(1, cached.prefix_builds);
        try std.testing.expectEqual(frame, cached.prefix_patches);
    }
    // A shorter list draws fewer quads: rebuilt.
    commands[1].rects.items = items[0..5];
    layers[0].ui.revision.? += 1;
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects shorter");
    try std.testing.expectEqual(2, cached.prefix_builds);
    // The same length with an item moved out of the node also draws fewer quads: rebuilt.
    items[2].rect.x = 40;
    layers[0].ui.revision.? += 1;
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects item outside");
    try std.testing.expectEqual(3, cached.prefix_builds);
    // Back inside: one more quad, rebuilt; the next colour or position change patches again.
    items[2].rect.x = 9;
    items[2].tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    layers[0].ui.revision.? += 1;
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects item back");
    try std.testing.expectEqual(4, cached.prefix_builds);
    items[2].tint = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    items[3].rect.y -= 3;
    layers[0].ui.revision.? += 1;
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects patched after rebuild");
    try std.testing.expectEqual(4, cached.prefix_builds);
}

test "cached UI prefix leaves cached vertices untouched when a patched rect list draws a different number of quads" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    const opts: gpu.Options = .{ .max_quads = 32 };
    var cached = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer cached.deinit();
    var reference = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer reference.deinit();
    var ct = try gpu.Offscreen.init(device, 32, 32);
    defer ct.deinit();
    var rt = try gpu.Offscreen.init(device, 32, 32);
    defer rt.deinit();

    var items: [6]ui.draw.RectFill = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .rect = .{ .x = @floatFromInt(i * 4), .y = 4, .w = 3, .h = 10 }, .tint = .{ .r = 200, .g = 40, .b = 40, .a = 255 } };
    var commands = [_]ui.draw.Command{
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .tint = .{ .r = 20, .g = 20, .b = 60, .a = 255 } } },
        .{ .rects = .{ .items = &items, .node = .{ .x = 2, .y = 2, .w = 26, .h = 26 }, .k = .{ 1, 1 }, .b = .{ 0, 0 } } },
    };
    var layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands, .revision = 1, .patched = .{ .begin = 1, .end = 2 } } }};
    try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects bail first frame");
    try std.testing.expectEqual(1, cached.prefix_builds);

    // Each round changes every tint and the drawn count (one item leaves the node, then comes back). The background
    // solid, outside the patched span, takes a paint slot the layer lacks: the rebuild that follows the bail fails
    // before it writes a vertex, so the batch still shows what the patch attempt left. It must be the cached prefix.
    for ([_]f32{ 40, 20 }, 0..) |x, round| {
        const used = cached.batch.used;
        const saved = try std.testing.allocator.dupe(u8, std.mem.sliceAsBytes(cached.batch.vertices[0..used]));
        defer std.testing.allocator.free(saved);
        const builds = cached.prefix_builds;
        const patches = cached.prefix_patches;
        for (&items) |*item| item.tint = .{ .r = 40, .g = @intCast(100 + round * 100), .b = 40, .a = 255 };
        items[5].rect.x = x;
        commands[0].solid.paint_slot = 1;
        layers[0].ui.revision.? += 1;
        try std.testing.expectError(error.BadPaintSlot, cached.render(ct, .{ .layers = &layers }));
        try std.testing.expect(cached.prefix == null);
        try std.testing.expectEqual(builds, cached.prefix_builds);
        try std.testing.expectEqual(patches, cached.prefix_patches);
        try std.testing.expectEqualSlices(u8, saved, std.mem.sliceAsBytes(cached.batch.vertices[0..used]));

        // Valid again: rebuilt, the same as an uncached frame.
        commands[0].solid.paint_slot = 0;
        layers[0].ui.revision.? += 1;
        try expectCachedFrame(&cached, &reference, &ct, &rt, &layers, null, "rects rebuilt after bail");
        try std.testing.expectEqual(builds + 1, cached.prefix_builds);
        try std.testing.expectEqual(patches, cached.prefix_patches);
    }
}

fn checkRuntimeTexture(drawer: *gpu.Drawer, target: *gpu.Offscreen) !void {
    const rgba = [_]u8{
        0,   0,   255, 255,
        0,   255, 0,   255,
        255, 0,   0,   255,
        0,   255, 0,   255,
    };
    const texture = try drawer.loadRgba(&rgba, 2, 2, 8);
    defer drawer.releaseTexture(texture);

    const model: ui.uib.Model = .{
        .documents = scroll_model.documents,
        .textures = &.{.{ .path = "authored.png", .width = 1, .height = 1 }},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Icon", .sprite = .{ .tex = "authored.png" } } },
        },
    };
    var allocations = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var project: ui.Project = .{ .arena = .init(std.testing.allocator), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(allocations.allocator(), "Screen", .{ .pixels = .{ 32, 32 } });
    defer screen.deinit();
    const icon: ui.host.TypedNode(&.{ .tex, .alpha }, struct {}) = .{ .screen = &screen, .id = screen.runtime.find("Icon").? };
    _ = try screen.collect();
    const id = try screen.registerTexture("procedural", texture.width, texture.height, .{ 1, 0, 1, 2 });
    try std.testing.expectEqual(1, id);
    try std.testing.expectError(error.DuplicateTexture, screen.registerTexture("authored.png", 2, 2, null));
    try std.testing.expectError(error.InvalidTexture, screen.registerTexture("bad region", 2, 2, .{ 1, 0, 2, 1 }));
    // Warm the display cache's existing paint-patch scratch buffer.
    try icon.set(.alpha, 254);
    _ = try screen.collect();
    try icon.set(.alpha, 255);
    allocations.fail_index = allocations.alloc_index;
    try icon.set(.tex, "procedural");
    try std.testing.expectError(error.TextureInUse, screen.unregisterTexture(id));
    const frame = try screen.collect();
    try std.testing.expect(!frame.relayout);
    try std.testing.expectEqual(id, frame.list.commands[0].quad.texture);
    try std.testing.expectEqual(@as(f32, 1), frame.list.commands[0].quad.src.x);
    var texture_table = [2]?gpu.Texture{ null, texture };
    _ = try drawer.render(target.*, .{ .layers = &.{.{ .ui = .{
        .commands = frame.list.commands,
        .textures = &texture_table,
        .revision = screen.runtime.revision,
    } }} });
    var pixels: [32 * 32 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (0..32 * 32) |i| try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, pixels[i * 4 ..][0..4]);

    const red_rgba = [_]u8{ 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255 };
    const red = try drawer.loadRgba(&red_rgba, 2, 2, 8);
    defer drawer.releaseTexture(red);
    try screen.replaceTextureNamed("procedural", red.width, red.height, .{ 0, 0, 1, 2 });
    const replaced = try screen.collect();
    try std.testing.expect(!replaced.relayout);
    try std.testing.expectEqual(id, replaced.list.commands[0].quad.texture);
    try std.testing.expectEqual(@as(f32, 0), replaced.list.commands[0].quad.src.x);
    texture_table[id] = red;
    _ = try drawer.render(target.*, .{ .layers = &.{.{ .ui = .{
        .commands = replaced.list.commands,
        .textures = &texture_table,
        .revision = screen.runtime.revision,
        .patched = replaced.patched,
    } }} });
    try target.readRgba(&pixels);
    for (0..32 * 32) |i| try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[i * 4 ..][0..4]);

    try icon.setTexture(0);
    try screen.unregisterTexture(id);
    try std.testing.expectError(error.InvalidValue, icon.setTexture(id));

    allocations.fail_index = std.math.maxInt(usize);
    const jpeg = try drawer.loadImage(@embedFile("../src/gpu/testdata/progressive.jpg"), .{ .mips = true });
    defer drawer.releaseTexture(jpeg);
    try std.testing.expect(jpeg.mips);
    try std.testing.expectEqual(48, jpeg.width);
    try std.testing.expectEqual(64, jpeg.height);
    const reused = try screen.registerTexture("jpeg", jpeg.width, jpeg.height, .{ 0, 0, 1, 1 });
    try std.testing.expectEqual(id, reused);
    try icon.setTexture(reused);
    const replacement = try screen.collect();
    _ = try drawer.render(target.*, .{ .ui_commands = replacement.list.commands, .ui_textures = &.{ null, jpeg } });
    try target.readRgba(&pixels);
    for (0..32 * 32) |i| {
        const pixel = pixels[i * 4 ..][0..4];
        for (pixel, [_]u8{ 0x22, 0x2c, 0x39, 0xff }) |actual, expected| {
            try std.testing.expect(@abs(@as(i16, actual) - expected) <= 4);
        }
    }
}

fn checkMipmaps(drawer: *gpu.Drawer, device: gpu.Device) !void {
    const a = std.testing.allocator;
    const rgba = try a.alloc(u8, 256 * 256 * 4);
    defer a.free(rgba);
    for (0..256) |y| for (0..256) |x| {
        const value: u8 = if ((x + y) % 2 == 0) 0 else 255;
        rgba[(y * 256 + x) * 4 ..][0..4].* = .{ value, value, value, 255 };
    };
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    var readback: [96 * 96 * 4]u8 = undefined;
    for ([_][2]u32{ .{ 256, 256 }, .{ 256, 1 } }) |size| {
        const w, const h = size;
        for ([_]bool{ false, true }) |mips| {
            const texture = try drawer.loadRgbaWithOptions(rgba, w, h, w * 4, .{ .mips = mips });
            defer drawer.releaseTexture(texture);
            const sprite: gpu.Sprite = .{
                .texture = texture,
                .src = .{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) },
                .dst = .{ .x = 16, .y = 16, .w = 64, .h = 64 },
                .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                .filter = .point,
                .rotation = if (w == h) 0.11 else 0,
            };
            _ = try drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
            try target.readRgba(&readback);
            var black: usize = 0;
            var white: usize = 0;
            for (28..68) |y| for (28..68) |x| {
                const value = readback[(y * 96 + x) * 4];
                if (mips) {
                    try std.testing.expect(value == 127 or value == 128);
                } else {
                    try std.testing.expect(value == 0 or value == 255);
                    if (value == 0) black += 1 else white += 1;
                }
            };
            if (!mips and w == h) {
                try std.testing.expect(black > 0);
                try std.testing.expect(white > 0);
            }
        }
    }
}

const SheetRegion = extern struct {
    page: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    trim_x: u16,
    trim_y: u16,
    source_w: u16,
    source_h: u16,
    reserved: u16 = 0,
    pivot_x: f32,
    pivot_y: f32,
};

const sheet_regions = [_]SheetRegion{
    .{ .page = 0, .x = 4, .y = 6, .w = 20, .h = 24, .trim_x = 2, .trim_y = 3, .source_w = 24, .source_h = 30, .pivot_x = 12, .pivot_y = 28 },
    .{ .page = 0, .x = 24, .y = 30, .w = 17, .h = 29, .trim_x = 1, .trim_y = 0, .source_w = 19, .source_h = 29, .pivot_x = 8.5, .pivot_y = 29 },
    .{ .page = 1, .x = 0, .y = 0, .w = 7, .h = 5, .trim_x = 0, .trim_y = 0, .source_w = 7, .source_h = 5, .pivot_x = 3.5, .pivot_y = 5 },
    .{ .page = 2, .x = 1, .y = 2, .w = 6, .h = 5, .trim_x = 1, .trim_y = 1, .source_w = 8, .source_h = 7, .pivot_x = 4, .pivot_y = 6 },
    .{ .page = 0, .x = 0, .y = 0, .w = 48, .h = 64, .trim_x = 0, .trim_y = 0, .source_w = 48, .source_h = 64, .pivot_x = 24, .pivot_y = 64 },
};

pub const SheetFixture = struct {
    const Page = struct { width: u32, height: u32 };
    pages: [3]Page = .{ .{ .width = 48, .height = 64 }, .{ .width = 7, .height = 5 }, .{ .width = 9, .height = 9 } },
    regions: []const SheetRegion = &sheet_regions,

    pub const pngs = [3][]const u8{
        @embedFile("../src/gpu/testdata/image.png"),
        @embedFile("../src/gpu/testdata/trailing-zlib.png"),
        @embedFile("../src/gpu/testdata/extra-inflated.png"),
    };
};

/// `anim.SpriteSet.quad`, which the host tests cannot import, then the layer transform.
fn sheetWorldSprite(sheet: gpu.SpriteSheet, layer: gpu.SpriteLayer, inst: gpu.SpriteInstance) gpu.World {
    const r = sheet_regions[@min(inst.region, sheet_regions.len - 1)];
    const scale = inst.scale * layer.scale;
    const x = layer.origin[0] + inst.x * layer.scale;
    const y = layer.origin[1] + inst.y * layer.scale;
    const flip = inst.flags & gpu.SpriteInstance.flip_x != 0;
    const w: f32 = @floatFromInt(r.w);
    const h: f32 = @floatFromInt(r.h);
    const sx: f32 = @floatFromInt(r.x);
    const left = @as(f32, @floatFromInt(r.trim_x)) - r.pivot_x;
    return .{ .sprite = .{
        .texture = sheet.texture,
        .layer = r.page,
        .src = .{ .x = if (flip) sx + w else sx, .y = @floatFromInt(r.y), .w = if (flip) -w else w, .h = h },
        .dst = .{
            .x = x + (if (flip) -left - w else left) * scale,
            .y = y + (@as(f32, @floatFromInt(r.trim_y)) - r.pivot_y) * scale,
            .w = w * scale,
            .h = h * scale,
        },
        .tint = layer.tint,
        .flash = .{ .r = layer.flash.r, .g = layer.flash.g, .b = layer.flash.b, .a = inst.flash },
        .blend = layer.blend,
        .filter = layer.filter,
        .snap = layer.snap,
    } };
}

pub const sheet_instances = [_]gpu.SpriteInstance{
    .{ .x = 20, .y = 40, .scale = 1, .region = 0 },
    .{ .x = 36, .y = 44.5, .scale = 1.5, .region = 1, .flags = 1, .flash = 128 },
    .{ .x = 60.25, .y = 30, .scale = 2, .region = 2 },
    .{ .x = 72, .y = 52, .scale = 0.5, .region = 3, .flags = 1 },
    .{ .x = 50, .y = 70, .scale = 0.75, .region = 4, .flash = 255 },
    .{ .x = 28.5, .y = 62, .scale = 1, .region = 1, .flash = 40 },
    .{ .x = 44, .y = 36.25, .scale = 1, .region = 0, .flags = 1 },
    .{ .x = 14, .y = 20, .scale = 2, .region = 3 },
};

pub fn expectSheetPixels(drawer: *gpu.Drawer, device: gpu.Device, layer: gpu.SpriteLayer, label: []const u8) !void {
    return expectSheetPixelsCovering(drawer, device, layer, label, 1000);
}

/// `min_covered`: how many pixels must differ from the clear colour, so a blank scene cannot pass.
pub fn expectSheetPixelsCovering(drawer: *gpu.Drawer, device: gpu.Device, layer: gpu.SpriteLayer, label: []const u8, min_covered: usize) !void {
    var world: [sheet_instances.len]gpu.World = undefined;
    for (&world, layer.instances) |*command, inst| command.* = sheetWorldSprite(layer.sheet, layer, inst);
    if (layer.material.id != .default) for (&world) |*command| {
        command.sprite.material = &layer.material;
    };
    var expected = try gpu.Offscreen.init(device, 96, 96);
    defer expected.deinit();
    var actual = try gpu.Offscreen.init(device, 96, 96);
    defer actual.deinit();
    const clear: ui.draw.Color = .{ .r = 30, .g = 60, .b = 90, .a = 200 };
    const reference = try drawer.render(expected, .{ .clear = clear, .layers = &.{.{ .world = &world }} });
    const stats = try drawer.render(actual, .{ .clear = clear, .layers = &.{.{ .sprites = layer }} });
    try std.testing.expectEqual(reference.quads, stats.quads);
    try std.testing.expectEqual(@as(usize, 1), stats.draws);
    var want: [96 * 96 * 4]u8 = undefined;
    var got: [96 * 96 * 4]u8 = undefined;
    try expected.readRgba(&want);
    try actual.readRgba(&got);
    var differing: usize = 0;
    var covered: usize = 0;
    var max_delta: u8 = 0;
    for (want, got, 0..) |w, g, i| {
        if (w != g) differing += 1;
        if (i % 4 == 3 and !std.mem.eql(u8, want[i - 3 ..][0..4], &.{ 30, 60, 90, 200 })) covered += 1;
        max_delta = @max(max_delta, if (w > g) w - g else g - w);
    }
    // A blank scene would pass trivially.
    try std.testing.expect(covered > min_covered);
    if (differing != 0) {
        std.debug.print("sprite layer pixels differ ({s}): {d} bytes, max channel delta {d}\n", .{ label, differing, max_delta });
        return error.PixelMismatch;
    }
}

test "sprite layer matches world sprites, skips resident instances and survives bad input" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();

    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 4 });
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    try std.testing.expectEqual(@as(u32, 3), sheet.texture.layers);
    try std.testing.expectEqual(@as(u32, sheet_regions.len), sheet.region_count);

    const base: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &sheet_instances, .filter = .point };
    const straight_tint: ui.draw.Color = .{ .r = 200, .g = 150, .b = 255, .a = 180 };
    const premultiplied_tint: ui.draw.Color = .{ .r = 100, .g = 75, .b = 128, .a = 128 };
    var layer = base;
    try expectSheetPixels(&drawer, device, layer, "premultiplied");
    layer.flash = .{ .r = 255, .g = 64, .b = 0, .a = 255 };
    layer.tint = premultiplied_tint;
    try expectSheetPixels(&drawer, device, layer, "premultiplied, tint and flash colour");
    layer.blend = .straight_alpha;
    layer.tint = straight_tint;
    try expectSheetPixels(&drawer, device, layer, "straight");
    layer.blend = .additive;
    try expectSheetPixels(&drawer, device, layer, "additive");
    layer.blend = .additive_premultiplied;
    layer.tint = premultiplied_tint;
    try expectSheetPixels(&drawer, device, layer, "additive premultiplied");
    layer = base;
    layer.filter = .linear;
    try expectSheetPixels(&drawer, device, layer, "linear");
    layer.filter = .point;
    layer.origin = .{ 3.5, 9.25 };
    layer.scale = 1.5;
    try expectSheetPixels(&drawer, device, layer, "origin and scale");
    layer.scale = 2;
    layer.origin = .{ -7, 11.5 };
    layer.snap = true;
    try expectSheetPixels(&drawer, device, layer, "snap, scale 2");
    layer.scale = 1.5;
    layer.origin = .{ 5.25, 0.5 };
    layer.blend = .straight_alpha;
    try expectSheetPixels(&drawer, device, layer, "snap, scale 1.5, straight");

    // A region index past the table clamps to the last region.
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    var other = try gpu.Offscreen.init(device, 96, 96);
    defer other.deinit();
    const wild: [1]gpu.SpriteInstance = .{.{ .x = 40, .y = 60, .scale = 1, .region = 60000 }};
    var last = wild;
    last[0].region = sheet_regions.len - 1;
    _ = try drawer.render(target, .{ .layers = &.{.{ .sprites = .{ .sheet = sheet, .instances = &wild } }} });
    _ = try drawer.render(other, .{ .layers = &.{.{ .sprites = .{ .sheet = sheet, .instances = &last } }} });
    var a: [96 * 96 * 4]u8 = undefined;
    var b: [96 * 96 * 4]u8 = undefined;
    try target.readRgba(&a);
    try other.readRgba(&b);
    try std.testing.expectEqualSlices(u8, &b, &a);

    // Layers keep their order against world layers that share the texture, and later vertex runs
    // still see the paint buffer and view transform.
    const solid = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 96, .h = 96 }, .tint = .{ .r = 40, .g = 0, .b = 0, .a = 255 } } }};
    var mixed_world: [sheet_instances.len + 2]gpu.World = undefined;
    mixed_world[0] = solid[0];
    for (mixed_world[1 .. 1 + sheet_instances.len], &sheet_instances) |*command, inst| command.* = sheetWorldSprite(sheet, base, inst);
    const above = sheetWorldSprite(sheet, base, .{ .x = 30, .y = 50, .scale = 1, .region = 0, .flags = 1 });
    mixed_world[mixed_world.len - 1] = above;
    const mixed_layers = [_]gpu.Layer{
        .{ .world = &solid },
        .{ .sprites = base },
        .{ .world = &.{above} },
    };
    const mixed = try drawer.render(target, .{ .layers = &mixed_layers });
    try std.testing.expectEqual(@as(usize, 3), mixed.draws);
    try std.testing.expectEqual(sheet_instances.len + 2, mixed.quads);
    _ = try drawer.render(other, .{ .layers = &.{.{ .world = &mixed_world }} });
    try target.readRgba(&a);
    try other.readRgba(&b);
    try std.testing.expectEqualSlices(u8, &b, &a);

    // Once every slot holds a first layer, a changed second layer is copied to its own base and the
    // first layer's bytes stay put.
    var kept = base;
    kept.revision = 7;
    var staged = base;
    for (0..3) |_| _ = try drawer.render(target, .{ .layers = &.{ .{ .sprites = kept }, .{ .sprites = staged } } });
    var moved = sheet_instances;
    for (&moved) |*inst| inst.x += 9;
    staged.instances = &moved;
    const partial = try drawer.render(target, .{ .layers = &.{ .{ .sprites = kept }, .{ .sprites = staged } } });
    try std.testing.expectEqual(sheet_instances.len * @sizeOf(gpu.SpriteInstance), partial.instance_upload_bytes);
    var both: [2 * sheet_instances.len]gpu.World = undefined;
    for (both[0..sheet_instances.len], &sheet_instances) |*command, inst| command.* = sheetWorldSprite(sheet, base, inst);
    for (both[sheet_instances.len..], &moved) |*command, inst| command.* = sheetWorldSprite(sheet, base, inst);
    _ = try drawer.render(other, .{ .layers = &.{.{ .world = &both }} });
    try target.readRgba(&a);
    try other.readRgba(&b);
    try std.testing.expectEqualSlices(u8, &b, &a);

    // An empty layer draws nothing.
    const empty = try drawer.render(target, .{ .layers = &.{.{ .sprites = .{ .sheet = sheet, .instances = &.{} } }} });
    try std.testing.expectEqual(@as(usize, 0), empty.draws);
    try std.testing.expectEqual(@as(usize, 0), empty.quads);
    try std.testing.expectEqual(@as(usize, 0), empty.instance_upload_bytes);

    // O(1) validation.
    var invalid = base;
    invalid.blend = .replace;
    try std.testing.expectError(error.UnsupportedSpriteBlend, drawer.render(target, .{ .layers = &.{.{ .sprites = invalid }} }));
    invalid = base;
    invalid.scale = std.math.nan(f32);
    try std.testing.expectError(error.InvalidSpriteLayer, drawer.render(target, .{ .layers = &.{.{ .sprites = invalid }} }));
    invalid = base;
    invalid.origin[1] = std.math.inf(f32);
    try std.testing.expectError(error.InvalidSpriteLayer, drawer.render(target, .{ .layers = &.{.{ .sprites = invalid }} }));
    invalid = base;
    invalid.sheet.texture = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(invalid.sheet.texture);
    try std.testing.expectError(error.InvalidSpriteSheet, drawer.render(target, .{ .layers = &.{.{ .sprites = invalid }} }));

    try checkResidentInstances(&drawer, target, sheet, &counter);
}

fn checkResidentInstances(drawer: *gpu.Drawer, target: gpu.Offscreen, sheet: gpu.SpriteSheet, counter: *const std.testing.FailingAllocator) !void {
    const stride = @sizeOf(gpu.SpriteInstance);
    const bytes = sheet_instances.len * stride;
    var edited = sheet_instances;
    var layer: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &sheet_instances, .revision = 1 };
    var frame: gpu.Frame = .{ .layers = &.{.{ .sprites = layer }} };
    try drawer.warm(.{ .target = target, .frame = frame });
    const allocated = counter.allocated_bytes;
    const sdl_calls = Memory.calls.load(.monotonic);

    // Each slot of the ring stages once per revision, then nothing.
    for (0..3) |_| try std.testing.expectEqual(bytes, (try drawer.render(target, frame)).instance_upload_bytes);
    for (0..6) |_| {
        const stats = try drawer.render(target, frame);
        try std.testing.expectEqual(@as(usize, 0), stats.instance_upload_bytes);
        try std.testing.expectEqual(@as(usize, 1), stats.draws);
        try drawer.wait();
    }
    layer.revision = 2;
    frame.layers = &.{.{ .sprites = layer }};
    for (0..3) |_| try std.testing.expectEqual(bytes, (try drawer.render(target, frame)).instance_upload_bytes);
    try std.testing.expectEqual(@as(usize, 0), (try drawer.render(target, frame)).instance_upload_bytes);

    // A new slice or length restages under the same revision.
    edited[0].x += 8;
    layer.instances = &edited;
    frame.layers = &.{.{ .sprites = layer }};
    for (0..3) |_| try std.testing.expectEqual(bytes, (try drawer.render(target, frame)).instance_upload_bytes);
    layer.instances = edited[0 .. edited.len - 1];
    frame.layers = &.{.{ .sprites = layer }};
    for (0..3) |_| try std.testing.expectEqual(bytes - stride, (try drawer.render(target, frame)).instance_upload_bytes);

    // Without a revision, every frame stages.
    layer.revision = null;
    frame.layers = &.{.{ .sprites = layer }};
    for (0..4) |_| try std.testing.expectEqual(bytes - stride, (try drawer.render(target, frame)).instance_upload_bytes);
    try drawer.wait();
    try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));

    // Fifteen instances outgrow the buffers, which grow at a frame boundary like the paint table.
    // Once each slot holds the first layer, only the second layer, which has no revision, stages.
    layer.revision = 3;
    var second = layer;
    second.revision = null;
    second.instances = &sheet_instances;
    frame.layers = &.{ .{ .sprites = layer }, .{ .sprites = second } };
    for (0..3) |_| try std.testing.expectEqual(2 * bytes - stride, (try drawer.render(target, frame)).instance_upload_bytes);
    for (0..3) |_| try std.testing.expectEqual(bytes, (try drawer.render(target, frame)).instance_upload_bytes);
    second.revision = 4;
    frame.layers = &.{ .{ .sprites = layer }, .{ .sprites = second } };
    for (0..3) |_| try std.testing.expectEqual(bytes, (try drawer.render(target, frame)).instance_upload_bytes);
    for (0..4) |_| try std.testing.expectEqual(@as(usize, 0), (try drawer.render(target, frame)).instance_upload_bytes);
    try drawer.wait();

    try std.testing.expectEqual(allocated, counter.allocated_bytes);
}

const particle_clear: ui.draw.Color = .{ .r = 30, .g = 60, .b = 90, .a = 200 };
const target_pixels = 96 * 96 * 4;

fn unpackTint(tint: u32) ui.draw.Color {
    return .{ .r = @truncate(tint), .g = @truncate(tint >> 8), .b = @truncate(tint >> 16), .a = @truncate(tint >> 24) };
}

fn mul255(a: u8, b: u8) u8 {
    return @intCast((@as(u32, a) * b + 127) / 255);
}

/// The CPU spelling of one particle: `Batch.quad` rotates a destination rectangle about its own centre, so the rect
/// is the region's quad scaled about the pivot anchor, with its centre turned about the anchor.
fn particleWorldSprite(sheet: gpu.SpriteSheet, layer: gpu.ParticleLayer, inst: gpu.ParticleInstance) gpu.World {
    const r = sheet_regions[@min(inst.region, sheet_regions.len - 1)];
    const kx = inst.scale * layer.scale;
    const ky = (if (inst.scale_y == 0) inst.scale else inst.scale_y) * layer.scale;
    const flip = inst.flags & gpu.ParticleInstance.flip_x != 0;
    const w: f32 = @floatFromInt(r.w);
    const h: f32 = @floatFromInt(r.h);
    const sx: f32 = @floatFromInt(r.x);
    const left = @as(f32, @floatFromInt(r.trim_x)) - r.pivot_x;
    const top = @as(f32, @floatFromInt(r.trim_y)) - r.pivot_y;
    const lx = ((if (flip) -left - w else left) + w / 2) * kx;
    const ly = (top + h / 2) * ky;
    const c = @cos(inst.rotation);
    const s = @sin(inst.rotation);
    const cx = layer.origin[0] + inst.x * layer.scale + lx * c - ly * s;
    const cy = layer.origin[1] + inst.y * layer.scale + lx * s + ly * c;
    var tint = unpackTint(inst.tint);
    if (layer.blend == .premultiplied_alpha or layer.blend == .additive_premultiplied) {
        tint.r = mul255(tint.r, tint.a);
        tint.g = mul255(tint.g, tint.a);
        tint.b = mul255(tint.b, tint.a);
    }
    tint = .{ .r = mul255(tint.r, layer.tint.r), .g = mul255(tint.g, layer.tint.g), .b = mul255(tint.b, layer.tint.b), .a = mul255(tint.a, layer.tint.a) };
    return .{
        .sprite = .{
            .texture = sheet.texture,
            .layer = r.page,
            .src = .{ .x = if (flip) sx + w else sx, .y = @floatFromInt(r.y), .w = if (flip) -w else w, .h = h },
            .dst = .{ .x = cx - w * kx / 2, .y = cy - h * ky / 2, .w = w * kx, .h = h * ky },
            .tint = tint,
            // The material amount a particle carries (`ParticleInstance.reserved` bits 0..7) is the sprite's flash weight.
            .flash = .{ .r = 255, .g = 255, .b = 255, .a = @truncate(inst.reserved) },
            .blend = layer.blend,
            .filter = layer.filter,
            .rotation = inst.rotation,
            // Only unrotated quads snap their edges like the shader; a rotated one snaps its anchor, tested separately.
            .snap = layer.snap and inst.rotation == 0,
        },
    };
}

fn renderPixels(drawer: *gpu.Drawer, target: *gpu.Offscreen, layers: []const gpu.Layer, out: *[target_pixels]u8) !gpu.Stats {
    const stats = try drawer.render(target.*, .{ .clear = particle_clear, .layers = layers });
    try target.readRgba(out);
    return stats;
}

fn coveredPixels(pixels: *const [target_pixels]u8) usize {
    var covered: usize = 0;
    for (0..pixels.len / 4) |i| {
        if (!std.mem.eql(u8, pixels[i * 4 ..][0..4], &.{ particle_clear.r, particle_clear.g, particle_clear.b, particle_clear.a })) covered += 1;
    }
    return covered;
}

/// Draws particle layers, then the same instances as CPU world sprites, and compares the pixels. `bad` is how many
/// bytes may differ by more than `delta` (rotated edges can resolve differently from the CPU's vertices).
fn expectParticlesMatchWorld(
    drawer: *gpu.Drawer,
    target: *gpu.Offscreen,
    other: *gpu.Offscreen,
    sheet: gpu.SpriteSheet,
    layers: []const gpu.ParticleLayer,
    label: []const u8,
    delta: u8,
    bad: usize,
) !void {
    var world: [32]gpu.World = undefined;
    var count: usize = 0;
    var frame: [4]gpu.Layer = undefined;
    for (layers, 0..) |layer, i| {
        frame[i] = .{ .particles = layer };
        for (layer.instances) |inst| {
            world[count] = particleWorldSprite(sheet, layer, inst);
            if (layer.material.id != .default) world[count].sprite.material = &layers[i].material;
            count += 1;
        }
    }
    var want: [target_pixels]u8 = undefined;
    var got: [target_pixels]u8 = undefined;
    const stats = try renderPixels(drawer, target, frame[0..layers.len], &got);
    try std.testing.expectEqual(layers.len, stats.draws);
    _ = try drawer.render(other.*, .{ .clear = particle_clear, .layers = &.{.{ .world = world[0..count] }} });
    try other.readRgba(&want);
    var differing: usize = 0;
    var max_delta: u8 = 0;
    for (want, got) |w, g| {
        const d = if (w > g) w - g else g - w;
        if (d > delta) differing += 1;
        max_delta = @max(max_delta, d);
    }
    // A blank scene would pass trivially.
    try std.testing.expect(coveredPixels(&got) > 60);
    if (differing > bad) {
        std.debug.print("particle layer pixels differ ({s}): {d} bytes over {d}, max channel delta {d}\n", .{ label, differing, delta, max_delta });
        return error.PixelMismatch;
    }
}

/// `b` is `a` turned a quarter turn clockwise on screen about the integer point (ax, ay): a pixel centre offset
/// (dx, dy) from the point moves to (-dy, dx). Exact for point-filtered sprites at integer scale, whose edges sit on
/// pixel edges.
fn expectQuarterTurn(a: *const [target_pixels]u8, b: *const [target_pixels]u8, ax: i32, ay: i32, label: []const u8) !void {
    var compared: usize = 0;
    for (0..96) |py| for (0..96) |px| {
        const x: i32 = @intCast(px);
        const y: i32 = @intCast(py);
        const bx = ax + ay - y - 1;
        const by = ay + x - ax;
        if (bx < 0 or bx >= 96 or by < 0 or by >= 96) continue;
        const from = a[(py * 96 + px) * 4 ..][0..4];
        const to = b[(@as(usize, @intCast(by)) * 96 + @as(usize, @intCast(bx))) * 4 ..][0..4];
        if (!std.mem.eql(u8, from, to)) {
            std.debug.print("quarter turn ({s}): pixel ({d}, {d}) is {any}, its turned image is {any}\n", .{ label, px, py, from.*, to.* });
            return error.PixelMismatch;
        }
        compared += 1;
    };
    try std.testing.expect(compared > 3000);
    try std.testing.expect(coveredPixels(a) > 60 and coveredPixels(b) > 60);
}

/// `b` is `a` mirrored vertically about the row boundary `ay` (an integer): pixel row y maps to 2 * ay - 1 - y.
fn expectMirrorY(a: *const [target_pixels]u8, b: *const [target_pixels]u8, ay: i32, label: []const u8) !void {
    var compared: usize = 0;
    for (0..96) |py| for (0..96) |px| {
        const y: i32 = @intCast(py);
        const by = 2 * ay - 1 - y;
        if (by < 0 or by >= 96) continue;
        const from = a[(py * 96 + px) * 4 ..][0..4];
        const to = b[(@as(usize, @intCast(by)) * 96 + px) * 4 ..][0..4];
        if (!std.mem.eql(u8, from, to)) {
            std.debug.print("vertical mirror ({s}): pixel ({d}, {d}) is {any}, its mirror is {any}\n", .{ label, px, py, from.*, to.* });
            return error.PixelMismatch;
        }
        compared += 1;
    };
    try std.testing.expect(compared > 3000);
    try std.testing.expect(coveredPixels(a) > 60 and !std.mem.eql(u8, a, b));
}

fn tintOf(r: u8, g: u8, b: u8, a: u8) u32 {
    return gpu.ParticleInstance.packColor(.{ .r = r, .g = g, .b = b, .a = a });
}

test "particle layer: rotation, tint, flip, scale_y, blends, order and bad input" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();

    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 4 });
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    var other = try gpu.Offscreen.init(device, 96, 96);
    defer other.deinit();
    const base: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &.{}, .filter = .point };
    var a: [target_pixels]u8 = undefined;
    var b: [target_pixels]u8 = undefined;

    // Rotation: a quarter turn clockwise about the anchor (y down), checked against the unrotated render.
    var one = [1]gpu.ParticleInstance{.{ .x = 30, .y = 70, .scale = 1, .region = 4 }};
    var layer = base;
    layer.instances = &one;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    one[0].rotation = std.math.pi / 2.0;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try expectQuarterTurn(&a, &b, 30, 70, "region 4");
    // Also under other blends and with a flip (which mirrors before the turn).
    one[0].rotation = 0;
    one[0].flags = gpu.ParticleInstance.flip_x;
    one[0].region = 1;
    one[0].tint = tintOf(255, 200, 100, 180);
    for ([_]gpu.Blend{ .straight_alpha, .additive }) |blend| {
        layer.blend = blend;
        one[0].rotation = 0;
        _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
        one[0].rotation = std.math.pi / 2.0;
        _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
        try expectQuarterTurn(&a, &b, 30, 70, "flipped region 1");
    }

    // Per-instance tint and alpha, under every blend, against the CPU's per-sprite tint.
    const tinted = [_]gpu.ParticleInstance{
        .{ .x = 20, .y = 40, .scale = 1, .region = 0, .tint = tintOf(255, 128, 64, 255) },
        .{ .x = 36, .y = 44, .scale = 1.5, .region = 1, .tint = tintOf(200, 255, 255, 128) },
        .{ .x = 60, .y = 30, .scale = 2, .region = 2, .tint = tintOf(255, 255, 255, 64) },
        .{ .x = 50, .y = 70, .scale = 1, .region = 4, .tint = tintOf(40, 220, 90, 200) },
        .{ .x = 24, .y = 80, .scale = 1, .region = 3 },
    };
    for ([_]gpu.Blend{ .premultiplied_alpha, .straight_alpha, .additive, .additive_premultiplied }) |blend| {
        layer = base;
        layer.instances = &tinted;
        layer.blend = blend;
        try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, @tagName(blend), 3, 0);
    }
    layer.blend = .premultiplied_alpha;
    layer.tint = .{ .r = 100, .g = 75, .b = 128, .a = 128 };
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "layer tint", 3, 0);
    layer.tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    layer.origin = .{ 3.5, 9.25 };
    layer.scale = 1.5;
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "origin and scale", 3, 0);

    // Flip, and rotation at arbitrary angles, scaled, against the CPU transform.
    const turned = [_]gpu.ParticleInstance{
        .{ .x = 28, .y = 40, .scale = 1.25, .rotation = 0.6, .region = 0, .tint = tintOf(255, 255, 255, 220) },
        .{ .x = 60, .y = 44, .scale = 1, .rotation = -1.1, .region = 4, .flags = gpu.ParticleInstance.flip_x },
        .{ .x = 70, .y = 78, .scale = 2, .rotation = 3.0, .region = 3 },
        .{ .x = 20, .y = 78, .scale = 1, .rotation = 0, .region = 1, .flags = gpu.ParticleInstance.flip_x },
    };
    layer = base;
    layer.instances = &turned;
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "rotated", 8, 200);
    layer.blend = .additive;
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "rotated additive", 8, 200);

    // Non-uniform scale: scale 1, scale_y 3 against the CPU, then turned a quarter; scale_y 0 is uniform.
    var stretch = [1]gpu.ParticleInstance{.{ .x = 40, .y = 50, .scale = 1, .scale_y = 3, .region = 3 }};
    layer = base;
    layer.instances = &stretch;
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "scale_y 3", 3, 0);
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    stretch[0].rotation = std.math.pi / 2.0;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try expectQuarterTurn(&a, &b, 40, 50, "scale_y 3");
    stretch[0].rotation = 0;
    stretch[0].scale = 2;
    stretch[0].scale_y = 0;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    stretch[0].scale_y = 2;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try std.testing.expectEqualSlices(u8, &a, &b);

    // Negative scale_y mirrors vertically about the anchor row, before any rotation.
    var mirrored = [1]gpu.ParticleInstance{.{ .x = 40, .y = 50, .scale = 1, .scale_y = 3, .region = 3 }};
    layer = base;
    layer.instances = &mirrored;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    mirrored[0].scale_y = -3;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try expectMirrorY(&a, &b, 50, "scale_y -3");
    mirrored[0].rotation = std.math.pi / 2.0;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    try expectQuarterTurn(&b, &a, 40, 50, "scale_y -3 turned");

    // Snap: unrotated quads round their edges like the CPU's snap. A rotated quad rounds only its anchor, so the
    // snapped render is the unsnapped render at the anchor rounded to the nearest pixel (within half a pixel of it).
    var snapped = tinted;
    for (&snapped, 0..) |*p, i| {
        p.x += 0.37 * @as(f32, @floatFromInt(i + 1));
        p.y += 0.62 - 0.21 * @as(f32, @floatFromInt(i));
    }
    layer = base;
    layer.instances = &snapped;
    layer.snap = true;
    layer.scale = 1.5;
    layer.origin = .{ 5.25, 0.5 };
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "snap", 3, 0);
    layer.blend = .straight_alpha;
    layer.scale = 2;
    layer.origin = .{ -7, 11.5 };
    try expectParticlesMatchWorld(&drawer, &target, &other, sheet, &.{layer}, "snap, scale 2, straight", 3, 0);
    var turned_one = [1]gpu.ParticleInstance{.{ .x = 30.3, .y = 70.6, .scale = 1, .rotation = 0.5, .region = 4 }};
    layer = base;
    layer.instances = &turned_one;
    layer.snap = true;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    layer.snap = false;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    turned_one[0].x = 30;
    turned_one[0].y = 71;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try std.testing.expectEqualSlices(u8, &a, &b);

    // A region index past the table clamps to the last region.
    var wild = [1]gpu.ParticleInstance{.{ .x = 40, .y = 60, .scale = 1, .rotation = 0.3, .region = 60000 }};
    layer.instances = &wild;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &a);
    wild[0].region = sheet_regions.len - 1;
    _ = try renderPixels(&drawer, &target, &.{.{ .particles = layer }}, &b);
    try std.testing.expectEqualSlices(u8, &b, &a);

    // Several particle layers of different blends and a sprite layer keep paint order and each its own base.
    var second = base;
    second.instances = turned[0..2];
    second.blend = .additive;
    var third = base;
    third.instances = tinted[1..4];
    third.blend = .straight_alpha;
    third.origin = .{ 4, -6 };
    var sprites: gpu.SpriteLayer = .{ .sheet = sheet, .instances = sheet_instances[0..3], .filter = .point };
    sprites.revision = 1;
    const ordered = [_]gpu.Layer{ .{ .particles = third }, .{ .sprites = sprites }, .{ .particles = second }, .{ .particles = third } };
    var world: [16]gpu.World = undefined;
    var count: usize = 0;
    for (ordered) |l| switch (l) {
        .particles => |p| for (p.instances) |inst| {
            world[count] = particleWorldSprite(sheet, p, inst);
            count += 1;
        },
        .sprites => |s| for (s.instances) |inst| {
            world[count] = sheetWorldSprite(sheet, s, inst);
            count += 1;
        },
        else => unreachable,
    };
    const stats = try renderPixels(&drawer, &target, &ordered, &a);
    try std.testing.expectEqual(@as(usize, 4), stats.draws);
    try std.testing.expectEqual(@as(usize, 3 + 2 + 3 + 3), stats.quads);
    try std.testing.expectEqual(@as(usize, 3 * @sizeOf(gpu.SpriteInstance)), stats.instance_upload_bytes);
    try std.testing.expectEqual(@as(usize, 8 * @sizeOf(gpu.ParticleInstance)), stats.particle_upload_bytes);
    _ = try drawer.render(other, .{ .clear = particle_clear, .layers = &.{.{ .world = world[0..count] }} });
    try other.readRgba(&b);
    var differing: usize = 0;
    for (a, b) |x, y| {
        if ((if (x > y) x - y else y - x) > 8) differing += 1;
    }
    try std.testing.expect(differing < 200);

    // An empty layer draws nothing; validation matches spriteLayer().
    layer.instances = &.{};
    const empty = try drawer.render(target, .{ .layers = &.{.{ .particles = layer }} });
    try std.testing.expectEqual(@as(usize, 0), empty.draws);
    try std.testing.expectEqual(@as(usize, 0), empty.particle_upload_bytes);
    var invalid = base;
    invalid.instances = &tinted;
    invalid.blend = .replace;
    try std.testing.expectError(error.UnsupportedSpriteBlend, drawer.render(target, .{ .layers = &.{.{ .particles = invalid }} }));
    invalid.blend = .premultiplied_alpha;
    invalid.scale = std.math.nan(f32);
    try std.testing.expectError(error.InvalidSpriteLayer, drawer.render(target, .{ .layers = &.{.{ .particles = invalid }} }));
    invalid.scale = 1;
    invalid.origin[0] = std.math.inf(f32);
    try std.testing.expectError(error.InvalidSpriteLayer, drawer.render(target, .{ .layers = &.{.{ .particles = invalid }} }));
    invalid.origin[0] = 0;
    invalid.sheet.texture = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(invalid.sheet.texture);
    try std.testing.expectError(error.InvalidSpriteSheet, drawer.render(target, .{ .layers = &.{.{ .particles = invalid }} }));
}

test "particle layer allocates nothing per warm frame and leaves sprite residency alone" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();

    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 4 });
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();

    var crowd: [24]gpu.ParticleInstance = undefined;
    var additive: [8]gpu.ParticleInstance = undefined;
    const fill = struct {
        fn run(list: []gpu.ParticleInstance, frame: usize) void {
            for (list, 0..) |*p, i| {
                const t: f32 = @floatFromInt(frame + i * 3);
                p.* = .{
                    .x = 48 + 30 * @cos(t * 0.1),
                    .y = 48 + 30 * @sin(t * 0.13),
                    .scale = 0.5 + @as(f32, @floatFromInt(i % 3)) * 0.25,
                    .rotation = t * 0.2,
                    .region = @intCast(i % sheet_regions.len),
                    .tint = tintOf(255, @intCast(i * 9 % 256), 128, @intCast(255 - i * 7 % 200)),
                };
            }
        }
    }.run;
    fill(&crowd, 0);
    fill(&additive, 0);
    const sprites: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &sheet_instances, .filter = .point, .revision = 1 };
    var frame: gpu.Frame = .{ .layers = &.{
        .{ .sprites = sprites },
        .{ .particles = .{ .sheet = sheet, .instances = &crowd, .filter = .point } },
        .{ .particles = .{ .sheet = sheet, .instances = &additive, .filter = .point, .blend = .additive } },
    } };
    try drawer.warm(.{ .target = target, .frame = frame });
    const allocated = counter.allocated_bytes;
    const sdl_calls = Memory.calls.load(.monotonic);
    const particle_bytes = (crowd.len + additive.len) * @sizeOf(gpu.ParticleInstance);

    // The sprite layer's revision lets each slot skip it after three frames; particles restage every frame.
    for (0..64) |i| {
        fill(&crowd, i);
        fill(&additive, i + 100);
        frame.layers = &.{
            .{ .sprites = sprites },
            .{ .particles = .{ .sheet = sheet, .instances = &crowd, .filter = .point } },
            .{ .particles = .{ .sheet = sheet, .instances = &additive, .filter = .point, .blend = .additive } },
        };
        const stats = try drawer.render(target, frame);
        try std.testing.expectEqual(@as(usize, 3), stats.draws);
        try std.testing.expectEqual(particle_bytes, stats.particle_upload_bytes);
        if (i >= 3) try std.testing.expectEqual(@as(usize, 0), stats.instance_upload_bytes);
    }
    try drawer.wait();
    try std.testing.expectEqual(allocated, counter.allocated_bytes);
    try std.testing.expectEqual(sdl_calls, Memory.calls.load(.monotonic));
}

test "headless drawer batches a cached UI layer and world sprites without a GPU" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.HeadlessDrawer.init(counter.allocator(), .{ .max_quads = 16 });
    defer drawer.deinit();
    const a = drawer.texture(8, 8);
    const b = drawer.texture(8, 8);
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const rect: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const commands = [_]ui.draw.Command{
        .{ .quad = .{ .texture = 0, .src = rect, .dst = rect, .tint = white } },
        .{ .nine_slice = .{ .texture = 1, .src = rect, .dst = .{ .x = 0, .y = 0, .w = 40, .h = 40 }, .border = 2, .dst_border = 4, .tint = white } },
    };
    const textures = [_]?gpu.Texture{ a, b };
    const world = [_]gpu.World{.{ .sprite = .{ .texture = a, .src = rect, .dst = rect, .tint = white } }};
    const layers = [_]gpu.Layer{
        .{ .ui = .{ .commands = &commands, .textures = &textures, .revision = 1 } },
        .{ .world = &world },
    };
    var first: gpu.Stats = undefined;
    for (0..3) |_| first = try drawer.prepare(64, 64, .{ .layers = &layers });
    const digest = drawer.digest();
    try std.testing.expectEqual(@as(usize, 1 + 9 + 1), first.quads);
    try std.testing.expectEqual(first.quads * 4, first.vertices);
    try std.testing.expectEqual(@as(usize, 3), first.draws);
    const warm = counter.allocated_bytes;
    for (0..3) |_| _ = try drawer.prepare(64, 64, .{ .layers = &layers });
    try std.testing.expectEqual(warm, counter.allocated_bytes);
    try std.testing.expectEqual(digest, drawer.digest());
    // A different frame digests differently.
    _ = try drawer.prepare(64, 64, .{ .layers = layers[1..] });
    try std.testing.expect(digest != drawer.digest());

    // So does moving one sprite instance.
    var sheet_texture = a;
    sheet_texture.layers = 1;
    const sheet: gpu.SpriteSheet = .{ .texture = sheet_texture, .regions = @ptrFromInt(0x2000), .region_count = 1 };
    var instances = [_]gpu.SpriteInstance{.{ .x = 4, .y = 4, .scale = 1, .region = 0 }};
    const crowd = [_]gpu.Layer{.{ .sprites = .{ .sheet = sheet, .instances = &instances } }};
    _ = try drawer.prepare(64, 64, .{ .layers = &crowd });
    const before = drawer.digest();
    instances[0].x = 9;
    _ = try drawer.prepare(64, 64, .{ .layers = &crowd });
    try std.testing.expect(before != drawer.digest());
}

test "a reloadable texture swaps pixels and size at a frame boundary, keeps its handle and creates nothing mid-frame" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 32, 32);
    defer target.deinit();
    const counters = gpu.gpu_counters;
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

    const Solid = struct {
        fn of(comptime n: usize, r: u8, g: u8, b: u8) [n * 4]u8 {
            var out: [n * 4]u8 = undefined;
            for (0..n) |i| out[i * 4 ..][0..4].* = .{ r, g, b, 255 };
            return out;
        }
    };
    const red = Solid.of(4, 255, 0, 0);
    const green2 = Solid.of(4, 0, 255, 0);
    const green = Solid.of(16, 0, 255, 0);
    const blue = Solid.of(16, 0, 0, 255);
    const red4 = Solid.of(16, 255, 0, 0);
    const resident_base = drawer.resident_bytes;
    var tex = try drawer.loadRgbaWithOptions(&red, 2, 2, 8, .{ .reloadable = true });
    const handle = tex.handle;
    try drawer.warm(.{ .width = 32, .height = 32 });
    var px: [32 * 32 * 4]u8 = undefined;

    const Draw = struct {
        fn frame(d: *gpu.Drawer, t: gpu.Texture, out: gpu.Offscreen, color: ui.draw.Color) !void {
            // The source rectangle covers the texture as the game knows it.
            var world = [_]gpu.World{.{ .sprite = .{ .texture = t, .src = .{ .x = 0, .y = 0, .w = @floatFromInt(t.width), .h = @floatFromInt(t.height) }, .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .tint = color } }};
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try d.render(out, .{ .layers = &.{.{ .world = &world }} });
        }
    };
    try Draw.frame(&drawer, tex, target, white);
    try target.readRgba(&px);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[(16 * 32 + 16) * 4 ..][0..4]);
    try std.testing.expectEqual(@as(u32, 0), drawer.textureGeneration(tex));
    const resident_red = drawer.resident_bytes; // base + the 2x2 texture

    // Reload at the boundary before composing (a tick): same size first.
    var before = counters.*;
    const next = try drawer.loadRgbaWithOptions(&green2, 2, 2, 8, .{ .reloadable = true });
    drawer.adoptReload(tex, next);
    try std.testing.expect(drawer.reloadPending(tex));
    try std.testing.expectEqual(handle, tex.handle);
    // Until the frame that uploads it lands, the old pixels draw.
    try Draw.frame(&drawer, tex, target, white);
    try std.testing.expect(!drawer.reloadPending(tex));
    try std.testing.expectEqual(@as(u32, 1), drawer.textureGeneration(tex));
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u64, 1), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(resident_red, drawer.resident_bytes); // the old texture was released, the new one counted
    try Draw.frame(&drawer, tex, target, white);
    try target.readRgba(&px);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, px[(16 * 32 + 16) * 4 ..][0..4]);

    // A size change: the token keeps its handle, textureInfo reports the new size, the slot is refreshed by the game.
    before = counters.*;
    const stale = tex; // the game's copy from before the swap: it still says 2x2
    const bigger = try drawer.loadRgbaWithOptions(&blue, 4, 4, 16, .{ .reloadable = true });
    drawer.adoptReload(tex, bigger);
    try Draw.frame(&drawer, tex, target, white);
    try std.testing.expectEqual(@as(u32, 2), drawer.textureGeneration(tex));
    try std.testing.expectEqual(@as(u32, 2), tex.width); // the game's copy is stale until refreshed
    tex = drawer.textureInfo(tex);
    try std.testing.expectEqual(@as(u32, 4), tex.width);
    try std.testing.expectEqual(handle, tex.handle);
    try std.testing.expect(drawer.resident_bytes > resident_red);
    try Draw.frame(&drawer, tex, target, white);
    try target.readRgba(&px);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, px[(16 * 32 + 16) * 4 ..][0..4]);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);

    // A newer reload replaces one still in flight, and releasing the token mid-reload frees both entries.
    const a = try drawer.loadRgbaWithOptions(&green, 4, 4, 16, .{ .reloadable = true });
    drawer.adoptReload(tex, a);
    const b = try drawer.loadRgbaWithOptions(&red4, 4, 4, 16, .{ .reloadable = true });
    drawer.adoptReload(tex, b);
    // Released through the stale copy: the drawer subtracts what the entry holds, not what the copy says.
    drawer.releaseTexture(stale);
    try drawer.flushLazy();
    try std.testing.expectEqual(resident_base, drawer.resident_bytes);
    try std.testing.expectEqual(@as(usize, 0), drawer.lazy_swaps.items.len);
}

test "textures requested while composing wait for the frame boundary, draw like eager ones and cost one submit" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var eager_target = try gpu.Offscreen.init(device, 96, 96);
    defer eager_target.deinit();
    var lazy_target = try gpu.Offscreen.init(device, 96, 96);
    defer lazy_target.deinit();
    const counters = gpu.gpu_counters;

    const red_texel = [_]u8{ 255, 0, 0, 255 };
    const red_pixels = red_texel ++ red_texel ++ red_texel ++ red_texel;
    const ramp_pixels = blk: {
        var p: [16 * 16 * 4]u8 = undefined;
        for (0..16 * 16) |i| p[i * 4 ..][0..4].* = .{ @intCast(i % 16 * 16), @intCast(i / 16 * 16), 128, 255 };
        break :blk p;
    };
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const Quads = struct {
        fn world(red: gpu.Texture, ramp: gpu.Texture) [2]gpu.World {
            return .{
                .{ .sprite = .{ .texture = red, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .dst = .{ .x = 0, .y = 0, .w = 12, .h = 12 }, .tint = white } },
                .{ .sprite = .{ .texture = ramp, .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .dst = .{ .x = 80, .y = 0, .w = 16, .h = 16 }, .tint = white, .filter = .linear } },
            };
        }
    };

    // The same frame with textures loaded outside the compose window.
    const fixture: SheetFixture = .{};
    const eager_sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    const eager_red = try drawer.loadRgba(&red_pixels, 2, 2, 8);
    const eager_ramp = try drawer.loadRgba(&ramp_pixels, 16, 16, 64);
    const resident_eager = drawer.resident_bytes;
    var eager_world = Quads.world(eager_red, eager_ramp);
    _ = try drawer.render(eager_target, .{ .layers = &.{
        .{ .sprites = .{ .sheet = eager_sheet, .instances = &sheet_instances, .filter = .point } },
        .{ .world = &eager_world },
    } });
    var want: [96 * 96 * 4]u8 = undefined;
    try eager_target.readRgba(&want);
    drawer.releaseSpriteSheet(eager_sheet);
    drawer.releaseTexture(eager_red);
    drawer.releaseTexture(eager_ramp);
    const resident_base = drawer.resident_bytes;
    try std.testing.expect(resident_eager > resident_base);

    // Compose: three textures and a region table are requested. Nothing is created, uploaded or submitted yet.
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    const before = counters.*;
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    const red = try drawer.loadRgba(&red_pixels, 2, 2, 8);
    const ramp = try drawer.loadRgba(&ramp_pixels, 16, 16, 64);
    try std.testing.expectEqual(before.textures_created, counters.textures_created);
    try std.testing.expectEqual(before.submits, counters.submits);
    try std.testing.expectEqual(before.command_buffers, counters.command_buffers);
    try std.testing.expectEqual(@as(u32, 3), sheet.texture.layers);
    try std.testing.expectEqual(resident_base, drawer.resident_bytes);

    // The boundary creates them, uploads inside the frame's own command buffer and submits once.
    var lazy_world = Quads.world(red, ramp);
    const frame: gpu.Frame = .{ .layers = &.{
        .{ .sprites = .{ .sheet = sheet, .instances = &sheet_instances, .filter = .point } },
        .{ .world = &lazy_world },
    } };
    _ = try drawer.render(lazy_target, frame);
    try std.testing.expectEqual(@as(u64, 3), counters.textures_created - before.textures_created); // the sheet's array, red, ramp
    try std.testing.expectEqual(@as(u64, 1), counters.submits - before.submits);
    try std.testing.expectEqual(@as(u64, 1), counters.command_buffers - before.command_buffers);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(resident_eager, drawer.resident_bytes);
    gpu.Guard.compose_open = false;
    var got: [96 * 96 * 4]u8 = undefined;
    try lazy_target.readRgba(&got);
    try std.testing.expectEqualSlices(u8, &want, &got);

    // A second frame with every texture resident costs the frame's submit and nothing else.
    gpu.Guard.compose_open = true;
    const warm = counters.*;
    _ = try drawer.render(lazy_target, frame);
    try std.testing.expectEqual(warm.textures_created, counters.textures_created);
    try std.testing.expectEqual(@as(u64, 1), counters.submits - warm.submits);
    gpu.Guard.compose_open = false;
    try lazy_target.readRgba(&got);
    try std.testing.expectEqualSlices(u8, &want, &got);

    // Releasing a deferred texture frees its entry and its bytes.
    drawer.releaseSpriteSheet(sheet);
    drawer.releaseTexture(red);
    drawer.releaseTexture(ramp);
    try std.testing.expectEqual(resident_base, drawer.resident_bytes);

    // The pool grows in blocks: far more live deferred textures than one block holds, all created at the boundary, and
    // their entries are reused once released.
    gpu.Guard.compose_open = true;
    const many = 3 * 128 + 5;
    const held = try std.testing.allocator.alloc(gpu.Texture, many);
    defer std.testing.allocator.free(held);
    for (held) |*texture| texture.* = try drawer.loadRgba(&red_pixels, 2, 2, 8);
    try std.testing.expect(drawer.resolve(held[0].handle) == drawer.solid.?.handle);
    _ = try drawer.render(lazy_target, .{ .layers = &.{} });
    for (held) |texture| {
        try std.testing.expect(drawer.resolve(texture.handle) != texture.handle);
        try std.testing.expect(!drawer.textureFailed(texture));
    }
    for (held) |texture| drawer.releaseTexture(texture);
    for (held) |*texture| texture.* = try drawer.loadRgba(&red_pixels, 2, 2, 8);
    for (held) |texture| drawer.releaseTexture(texture);
    try std.testing.expectEqual(resident_base, drawer.resident_bytes);
    gpu.Guard.compose_open = false;

    // A GPU create inside the compose window outside the loaders is a violation: counted, and fatal in Debug.
    const saved = gpu.Guard.panic_on_violation;
    gpu.Guard.panic_on_violation = false;
    defer gpu.Guard.panic_on_violation = saved;
    gpu.Guard.compose_open = true;
    const violations = counters.violations;
    const stray = try device.image(4, 4, 1, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
    sdl.SDL_ReleaseGPUTexture(device.handle, stray);
    try std.testing.expectEqual(violations + 1, counters.violations);
    gpu.Guard.compose_open = false;
}

test "the profiler reports a frame's draws, uploads, command buffers and textures, and times the fence" {
    if (!host.profiler.enabled) return error.SkipZigTest;
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 64, 64);
    defer target.deinit();
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const texel = [_]u8{ 255, 0, 0, 255 };
    const pixels = texel ++ texel ++ texel ++ texel;
    host.profiler.global = .{};
    const p = &host.profiler.global;

    // Frame 1 loads a texture while composing (deferred) and draws it; frame 2 draws it again.
    var stats: gpu.Stats = undefined;
    for (0..2) |i| {
        p.beginFrame();
        gpu.Guard.compose_open = true;
        const red = if (i == 0) try drawer.loadRgba(&pixels, 2, 2, 8) else p_red;
        p_red = red;
        const world = [_]gpu.World{.{ .sprite = .{ .texture = red, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .dst = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .tint = white } }};
        stats = try drawer.render(target, .{ .layers = &.{.{ .world = &world }} });
        gpu.Guard.compose_open = false;
        p.endFrame();
        if (i == 0) {
            const f = p.recent(0).?;
            try std.testing.expectEqual(stats.draws, f.draws);
            try std.testing.expectEqual(@as(u32, 1), f.textures_created);
            try std.testing.expectEqual(@as(u32, 16), @as(u32, @intCast(f.texture_bytes_created)));
            try std.testing.expectEqual(@as(u32, 1), f.submits);
            try std.testing.expect(f.uploads >= 1);
            try std.testing.expect(f.upload_bytes >= 16);
            try std.testing.expect(f.texture_bytes_resident >= 16);
            try std.testing.expectEqual(@as(u32, 0), f.violations);
            try std.testing.expect(f.draws >= 1 and f.vertices >= 4 and f.quads >= 1);
        }
    }
    const second = p.recent(0).?;
    try std.testing.expectEqual(@as(u32, 0), second.textures_created);
    try std.testing.expectEqual(@as(u32, 1), second.submits);
    try std.testing.expectEqual(@as(usize, 2), p.count());
    drawer.releaseTexture(p_red);

    // Waiting for the fences samples the approximate GPU time; the summary and a budget read the ring.
    try drawer.wait();
    try std.testing.expect(gpu.gpu_counters.gpu_samples >= 1);
    try std.testing.expect(p.aggregate("draws", .max, 10).? >= 1);
    try std.testing.expectEqual(@as(?f64, null), p.aggregate("nonsense", .avg, 10));

    // The overlay builds drawable quads from the ring.
    p.overlay = true;
    const quads = host.profiler.overlay(4, 4, 2);
    try std.testing.expect(quads.len > 20);
    _ = try drawer.render(target, .{ .layers = &.{.{ .world = quads }} });
    p.overlay = false;
    try std.testing.expectEqual(@as(usize, 0), host.profiler.overlay(4, 4, 2).len);
    host.profiler.global = .{};
}

var p_red: gpu.Texture = undefined;

/// Queue submits SDL's Vulkan backend has made, and textures whose first layout transition is not recorded yet (the gabkit
/// patch counts them, `host/third_party/sdl-vulkan/patch.zig`). Lavapipe does not enforce image layouts and there is no
/// validation layer here, so the tests assert where the transition is recorded (the pending count) and that data
/// survives, not a Vulkan validation result.
extern fn GK_GetVulkanQueueSubmits() c_int;
extern fn GK_GetVulkanPendingInitialTransitions() c_int;

/// A texture round trip in one copy pass of `cmd`: upload `pixels` (8 x 8 RGBA), download them again.
const RoundTrip = struct {
    device: gpu.Device,
    pixels: [8 * 8 * 4]u8 = undefined,
    up: *sdl.SDL_GPUTransferBuffer = undefined,
    down: *sdl.SDL_GPUTransferBuffer = undefined,

    fn init(device: gpu.Device, seed: u8) !RoundTrip {
        var r: RoundTrip = .{ .device = device };
        for (&r.pixels, 0..) |*b, i| b.* = @truncate(i *% 7 +% seed);
        r.up = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, r.pixels.len);
        errdefer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, r.up);
        r.down = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, r.pixels.len);
        const mapped: [*]u8 = @ptrCast(sdl.SDL_MapGPUTransferBuffer(device.handle, r.up, false) orelse return error.TransferMap);
        @memcpy(mapped[0..r.pixels.len], &r.pixels);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, r.up);
        return r;
    }

    fn record(r: *const RoundTrip, cmd: *sdl.SDL_GPUCommandBuffer, texture: *sdl.SDL_GPUTexture) !void {
        const copy = sdl.SDL_BeginGPUCopyPass(cmd) orelse return error.CopyPass;
        const region: sdl.SDL_GPUTextureRegion = .{ .texture = texture, .w = 8, .h = 8, .d = 1 };
        sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = r.up, .pixels_per_row = 8, .rows_per_layer = 8 }, &region, false);
        sdl.SDL_DownloadFromGPUTexture(copy, &region, &.{ .transfer_buffer = r.down, .pixels_per_row = 8, .rows_per_layer = 8 });
        sdl.SDL_EndGPUCopyPass(copy);
    }

    /// Submits `cmd`, waits, and checks the downloaded pixels.
    fn finish(r: *const RoundTrip, cmd: *sdl.SDL_GPUCommandBuffer) !void {
        const fence = r.device.submitFenced(cmd) orelse return error.GpuSubmit;
        defer sdl.SDL_ReleaseGPUFence(r.device.handle, fence);
        try std.testing.expect(r.device.waitFence(fence));
        const got: [*]const u8 = @ptrCast(sdl.SDL_MapGPUTransferBuffer(r.device.handle, r.down, false) orelse return error.TransferMap);
        defer sdl.SDL_UnmapGPUTransferBuffer(r.device.handle, r.down);
        try std.testing.expectEqualSlices(u8, &r.pixels, got[0..r.pixels.len]);
    }

    fn deinit(r: *const RoundTrip) void {
        sdl.SDL_ReleaseGPUTransferBuffer(r.device.handle, r.up);
        sdl.SDL_ReleaseGPUTransferBuffer(r.device.handle, r.down);
    }
};

fn patchDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    errdefer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    if (device.metal) {
        device.deinit();
        return error.SkipZigTest;
    }
    return device;
}

test "SDL Vulkan patch: textures are created without a submit and their data survives the deferred transition" {
    var device = try patchDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const sampler = sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;

    // Creating any number of textures of every kind the host makes submits nothing; each waits for a first transition.
    const base = GK_GetVulkanQueueSubmits();
    const pending = GK_GetVulkanPendingInitialTransitions();
    var made: [24]*sdl.SDL_GPUTexture = undefined;
    for (&made, 0..) |*texture, i| switch (i % 4) {
        0 => texture.* = try device.image(8, 8, 1, devmod.rgba, sampler, false),
        1 => texture.* = try device.image(16, 16, 3, devmod.coverage, sampler, true),
        2 => texture.* = try device.imageWithLevels(32, 32, 1, devmod.rgba, sampler | sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET, false, 4),
        else => texture.* = try device.image(4, 4, 1, sdl.SDL_GPU_TEXTUREFORMAT_D16_UNORM, sdl.SDL_GPU_TEXTUREUSAGE_DEPTH_STENCIL_TARGET, false),
    };
    try std.testing.expectEqual(base, GK_GetVulkanQueueSubmits());
    try std.testing.expectEqual(pending + 24, GK_GetVulkanPendingInitialTransitions());

    // Textures released before anything touched them leave the pending list quietly.
    for (0..8) |_| sdl.SDL_ReleaseGPUTexture(device.handle, try device.image(8, 8, 1, devmod.rgba, sampler, false));
    try std.testing.expectEqual(base, GK_GetVulkanQueueSubmits());

    // The first submit takes every pending texture into a preamble in the same vkQueueSubmit: one submit in all, not 24,
    // and the pixels uploaded and read back in that buffer are intact.
    const trip = try RoundTrip.init(device, 3);
    defer trip.deinit();
    const cmd = try device.command();
    try trip.record(cmd, made[0]);
    try trip.finish(cmd);
    try std.testing.expectEqual(base + 1, GK_GetVulkanQueueSubmits());
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
    for (made) |texture| sdl.SDL_ReleaseGPUTexture(device.handle, texture);
}

test "SDL Vulkan patch: a texture created after the buffer was acquired is initialised before that buffer runs" {
    var device = try patchDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const pending = GK_GetVulkanPendingInitialTransitions();
    const cmd = try device.command();
    // Created while the buffer records, then uploaded and downloaded in it: the transition has to run before the copy.
    const texture = try device.image(8, 8, 1, devmod.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
    defer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
    try std.testing.expectEqual(pending + 1, GK_GetVulkanPendingInitialTransitions());
    const trip = try RoundTrip.init(device, 11);
    defer trip.deinit();
    try trip.record(cmd, texture);
    try trip.finish(cmd);
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
}

test "SDL Vulkan patch: a cancelled command buffer takes no pending transition with it" {
    var device = try patchDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const pending = GK_GetVulkanPendingInitialTransitions();
    const texture = try device.image(8, 8, 1, devmod.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
    defer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
    // The frame path acquires a buffer after creating textures and cancels it when there is no swapchain texture.
    const cancelled = try device.command();
    _ = sdl.SDL_CancelGPUCommandBuffer(cancelled);
    try std.testing.expectEqual(pending + 1, GK_GetVulkanPendingInitialTransitions());
    const trip = try RoundTrip.init(device, 29);
    defer trip.deinit();
    const cmd = try device.command();
    try trip.record(cmd, texture);
    try trip.finish(cmd);
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
}

test "SDL Vulkan patch: a buffer submitted before an earlier-acquired one keeps its upload (smoke; lavapipe cannot show the ordering)" {
    var device = try patchDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const pending = GK_GetVulkanPendingInitialTransitions();
    const texture = try device.image(8, 8, 1, devmod.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
    defer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
    // A worker's upload buffer is acquired after the game's frame buffer but submitted before it. The first submit takes
    // the texture's transition (checked through the pending count); that the transition then runs ahead of the upload
    // is queue order in the same vkQueueSubmit, which lavapipe does not enforce and this test cannot observe.
    const frame = try device.command();
    const upload = try device.command();
    const trip = try RoundTrip.init(device, 47);
    defer trip.deinit();
    try trip.record(upload, texture);
    try trip.finish(upload);
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
    const fence = device.submitFenced(frame) orelse return error.GpuSubmit;
    defer sdl.SDL_ReleaseGPUFence(device.handle, fence);
    try std.testing.expect(device.waitFence(fence));
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
}

test "SDL Vulkan patch: textures destroyed while pending leave the list empty and the next submit takes nothing" {
    var device = try patchDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const base = GK_GetVulkanQueueSubmits();
    const pending = GK_GetVulkanPendingInitialTransitions();
    for (0..4) |_| sdl.SDL_ReleaseGPUTexture(device.handle, try device.image(8, 8, 1, devmod.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false));
    try std.testing.expect(sdl.SDL_WaitForGPUIdle(device.handle));
    try std.testing.expectEqual(pending, GK_GetVulkanPendingInitialTransitions());
    const cmd = try device.command();
    try std.testing.expect(device.submit(cmd));
    try std.testing.expect(sdl.SDL_WaitForGPUIdle(device.handle));
    try std.testing.expectEqual(base + 1, GK_GetVulkanQueueSubmits());
}

extern fn GK_GetVulkanPipelineCacheLoadedBytes(device: *sdl.SDL_GPUDevice) usize;

/// A device whose Vulkan pipeline cache lives in `dir`, bound to the app version `build`.
fn cachedDevice(dir: []const u8, build: []const u8) !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    errdefer sdl.SDL_Quit();
    var device = gpu.Device.initWith(.{ .pipeline_cache_dir = dir, .pipeline_cache_build = build }) catch return error.SkipZigTest;
    if (device.metal) {
        device.deinit();
        return error.SkipZigTest;
    }
    return device;
}

fn warmPipelines(device: gpu.Device) !void {
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.warm(.{ .width = 64, .height = 64, .swapchain_format = devmod.rgba });
}

/// Starts a device on `dir`, checks that the driver cache was created with `expect` seed bytes, and warms pipelines. With
/// `saver` the device must be the GPU that saved the file: an offscreen process stops getting the hardware GPU after about a
/// dozen Vulkan instances (the loader lists llvmpipe only), so these checks come right after the save, and failing to
/// recreate the saving GPU is a failure, not a skip.
fn expectSeeded(dir: []const u8, build: []const u8, expect: usize, saver: ?[]const u8) !void {
    const cache = devmod.pipeline_cache;
    var device = try cachedDevice(dir, build);
    defer sdl.SDL_Quit();
    defer device.deinit();
    if (saver) |name| try std.testing.expectEqualStrings(name, std.mem.span(device.name()));
    try std.testing.expectEqual(expect, GK_GetVulkanPipelineCacheLoadedBytes(device.handle));
    try std.testing.expectEqual(@as(u64, expect), cache.status().loaded_bytes);
    try warmPipelines(device);
}

// At most 5 devices: the save, the hit, the driver-version rejection, then two patch-level rejections. Host-side rejections
// (torn, flipped, wrong build) need no device: `pipeline_cache.zig` tests them.
test "SDL Vulkan patch: the pipeline cache is saved, loaded by the next device on the same GPU, and a foreign or other-driver file is ignored" {
    const cache = devmod.pipeline_cache;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPathFile(io, ".", &dir_buf)];
    const build = "1.0.0";

    // 1. No file: pipelines compile through the new cache, and saving writes it.
    var saver_name: [128]u8 = undefined;
    var saver_len: usize = 0;
    {
        var device = try cachedDevice(dir, build);
        defer sdl.SDL_Quit();
        defer device.deinit();
        try std.testing.expectEqual(@as(usize, 0), GK_GetVulkanPipelineCacheLoadedBytes(device.handle));
        try warmPipelines(device);
        const name = std.mem.span(device.name());
        saver_len = @min(name.len, saver_name.len);
        @memcpy(saver_name[0..saver_len], name[0..saver_len]);
        // Warm: frames with no new pipeline make the worker thread save, without a call from the test.
        for (0..cache.warm_frames + 10) |_| device.tickPipelineCache();
        // The worker is idle again once its save (or its skip, on a driver that keeps nothing) is done.
        var waited: u32 = 0;
        while (cache.busy() and waited < 5000) : (waited += 1) sdl.SDL_Delay(1);
        try std.testing.expect(!cache.busy());
        // A driver that keeps nothing in a VkPipelineCache (lavapipe) has no data to round trip.
        if (cache.status().saves == 0) {
            device.savePipelineCache();
            if (cache.status().saves == 0) return error.SkipZigTest;
            return error.TestUnexpectedResult; // the cache has data but the warm save never ran
        }
        try std.testing.expect(cache.status().saved_bytes > cache.driver_header_bytes);
        // Unchanged since the save: no second write, from the background path or from another warm period.
        device.savePipelineCache();
        for (0..cache.warm_frames + 10) |_| device.tickPipelineCache();
        try std.testing.expectEqual(@as(u32, 1), cache.status().saves);
    }
    const saver = saver_name[0..saver_len];
    const loaded = cache.read(a, dir, cache.buildId(build)).?;
    defer a.free(loaded.file);
    const payload_len = loaded.payload.bytes.len;
    try std.testing.expectEqual(@as(u64, payload_len), cache.status().saved_bytes);
    const file = try a.dupe(u8, loaded.file);
    defer a.free(file);

    // 2. The hit: the next device on the saving GPU creates its cache from the file.
    try expectSeeded(dir, build, payload_len, saver);

    // 3. Only the driver version differs (vendor, device and UUID still match): the patch's driverVersion check refuses it.
    const other_driver = try a.dupe(u8, file);
    defer a.free(other_driver);
    std.mem.writeInt(u32, other_driver[12..16], std.mem.readInt(u32, other_driver[12..16], .little) +% 1, .little);
    try cache.writeAtomic(a, dir, other_driver);
    try expectSeeded(dir, build, 0, saver);

    // 4, 5. A sound envelope around another GPU's driver header (vendor 0xdead), and around a blob that is no driver header.
    const foreign = try a.alloc(u8, cache.envelope_bytes + 64);
    defer a.free(foreign);
    @memset(foreign[cache.envelope_bytes..], 0);
    std.mem.writeInt(u32, foreign[cache.envelope_bytes..][0..4], 32, .little);
    std.mem.writeInt(u32, foreign[cache.envelope_bytes..][4..8], 1, .little);
    std.mem.writeInt(u32, foreign[cache.envelope_bytes..][8..12], 0xdead, .little);
    cache.writeEnvelope(foreign, 64, 1, cache.buildId(build));
    const not_a_header = try a.dupe(u8, foreign);
    defer a.free(not_a_header);
    @memset(not_a_header[cache.envelope_bytes..], 0x55);
    cache.writeEnvelope(not_a_header, 64, 1, cache.buildId(build));
    for ([_][]const u8{ foreign, not_a_header }) |bad| {
        try cache.writeAtomic(a, dir, bad);
        try expectSeeded(dir, build, 0, null);
    }
}

test "deferred uploads start 16-byte aligned, and a texture that cannot be created draws as a solid without failing the frame" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 64, 64);
    defer target.deinit();

    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    var odd_pixels: [5 * 5 * 4]u8 = @splat(0x7f);
    // A texture the driver refuses (the first create at the boundary): the frame still succeeds and the texture is
    // marked failed.
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    const failures = gpu.gpu_counters.failures;
    const bad = try drawer.loadRgba(odd_pixels[0 .. 2 * 2 * 4], 2, 2, 8);
    gpu.Health.inject_create_failures = 1;
    // An odd-sized RGBA texture (36 bytes) then another (100): the second must not start at 36.
    const odd3 = try drawer.loadRgba(odd_pixels[0 .. 3 * 3 * 4], 3, 3, 12);
    const odd5 = try drawer.loadRgba(&odd_pixels, 5, 5, 20);
    var astc_texture: ?gpu.Texture = null;
    const astc = try astcFile(std.testing.allocator, .{ 4, 4 }, 8, 8);
    defer std.testing.allocator.free(astc);
    if (drawer.supportsAstc(.{ 4, 4 })) astc_texture = try drawer.loadImageArray(&.{astc}, .{});

    _ = try drawer.render(target, .{ .layers = &.{} });
    try std.testing.expect(drawer.textureFailed(bad));
    try std.testing.expect(drawer.resolve(bad.handle) == drawer.solid.?.handle);
    try std.testing.expect(gpu.gpu_counters.failures > failures);
    try std.testing.expect(!gpu.Health.lost());
    try std.testing.expect(!drawer.textureFailed(odd3));

    try std.testing.expectEqual(@as(u32, 0), drawer.stagedOffset(odd3).? % 16);
    try std.testing.expectEqual(@as(u32, 0), drawer.stagedOffset(odd5).? % 16);
    try std.testing.expect(drawer.stagedOffset(odd5).? >= 36);
    if (astc_texture) |texture| try std.testing.expectEqual(@as(u32, 0), drawer.stagedOffset(texture).? % 16);
    drawer.releaseTexture(bad);
    drawer.releaseTexture(odd3);
    drawer.releaseTexture(odd5);
    if (astc_texture) |texture| drawer.releaseTexture(texture);
}

test "a deferred burst that cannot be staged marks its textures failed instead of failing every frame" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 64, 64);
    defer target.deinit();
    // Warm frames (one per frame slot): the drawer's own buffers exist, so the next transfer buffer is the lazy staging one.
    for (0..4) |_| _ = try drawer.render(target, .{ .layers = &.{} });

    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    var pixels: [4 * 4 * 4]u8 = @splat(0x40);
    const burst = [_]gpu.Texture{
        try drawer.loadRgba(&pixels, 4, 4, 16),
        try drawer.loadRgba(&pixels, 4, 4, 16),
    };
    const resident = drawer.residentBytes();
    gpu.Health.inject_transfer_failures = 1;
    _ = try drawer.render(target, .{ .layers = &.{} });
    for (burst) |texture| {
        try std.testing.expect(drawer.textureFailed(texture));
        try std.testing.expect(drawer.resolve(texture.handle) == drawer.solid.?.handle);
    }
    try std.testing.expectEqual(resident, drawer.residentBytes()); // the burst's created textures were released again
    // The drawer is not stuck: later frames and later textures work.
    const later = try drawer.loadRgba(&pixels, 4, 4, 16);
    _ = try drawer.render(target, .{ .layers = &.{} });
    try std.testing.expect(!drawer.textureFailed(later));
    _ = try drawer.render(target, .{ .layers = &.{} });
    for (burst) |texture| drawer.releaseTexture(texture);
    drawer.releaseTexture(later);
}

// ---- Sprite materials (docs/host.md, "Sprite materials") ----

/// A 16 x 8 atlas of two regions: the left (0..8) is a 5 x 4 opaque patch touching the region's right edge, the right
/// (8..16) is opaque red, so a material that reads past the left region would show red.
fn materialTexel(x: i32, y: i32) [4]u8 {
    if (x < 0 or y < 0 or x >= 16 or y >= 8) return .{ 0, 0, 0, 0 };
    if (x >= 8) return .{ 255, 0, 0, 255 };
    if (x < 3 or y < 2 or y >= 6) return .{ 0, 0, 0, 0 };
    return .{ @intCast((x & 3) * 85), @intCast(40 + y * 30), @intCast(200 - x * 12), 255 };
}

fn materialAtlas() [16 * 8 * 4]u8 {
    var pixels: [16 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..16) |x| {
        pixels[(y * 16 + x) * 4 ..][0..4].* = materialTexel(@intCast(x), @intCast(y));
    };
    return pixels;
}

/// Palette: 4 columns x 2 rows.
fn lutTexel(i: usize, row: usize) [4]u8 {
    return .{ @intCast(255 - 60 * i - 20 * row), @intCast(30 + 50 * i + 40 * row), @intCast(90 + 20 * i + 100 * row), 255 };
}

fn lutPixels() [4 * 2 * 4]u8 {
    var pixels: [4 * 2 * 4]u8 = undefined;
    for (0..2) |row| for (0..4) |i| {
        pixels[(row * 4 + i) * 4 ..][0..4].* = lutTexel(i, row);
    };
    return pixels;
}

/// Cracks: 8 x 8, red channel 255 (early cracks), 128 (heavy) or 0.
fn crackValue(x: usize, y: usize) u8 {
    return switch ((x * 3 + y * 5) % 7) {
        0 => 255,
        1 => 128,
        else => 0,
    };
}

fn crackPixels() [8 * 8 * 4]u8 {
    var pixels: [8 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..8) |x| {
        pixels[(y * 8 + x) * 4 ..][0..4].* = .{ crackValue(x, y), 0, 0, 255 };
    };
    return pixels;
}

const crack_ink: ui.draw.Color = .{ .r = 18, .g = 12, .b = 16, .a = 255 };
const crack_edge: ui.draw.Color = .{ .r = 196, .g = 160, .b = 120, .a = 255 };

const MaterialCase = union(enum) {
    flash: struct { color: ui.draw.Color, amount: f32 },
    tint: struct { color: ui.draw.Color, mode: gpu.TintMode },
    outline: struct { color: ui.draw.Color, width: f32 },
    dissolve: struct { threshold: f32, edge: ui.draw.Color, edge_width: f32, cell: f32 },
    palette: struct { row: u32 },
    grayscale: f32,
    glow: struct { color: ui.draw.Color, core: f32, soft: f32, amount: f32 },
    cracks: struct { damage: f32, offset: [2]f32 },
};

const mat_clear: ui.draw.Color = .{ .r = 30, .g = 60, .b = 90, .a = 255 };

fn byteColor(c: ui.draw.Color) [4]f32 {
    return .{ @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255, @as(f32, @floatFromInt(c.b)) / 255, @as(f32, @floatFromInt(c.a)) / 255 };
}

/// The sprite's premultiplied pixel at a continuous texel position of the 16 x 8 atlas; zero outside the left region.
fn refSource(px: f32, py: f32) [4]f32 {
    if (px < 0 or px >= 8 or py < 0 or py >= 8) return .{ 0, 0, 0, 0 };
    const t = materialTexel(@intFromFloat(@floor(px)), @intFromFloat(@floor(py)));
    const a = @as(f32, @floatFromInt(t[3])) / 255;
    return .{ @as(f32, @floatFromInt(t[0])) / 255 * a, @as(f32, @floatFromInt(t[1])) / 255 * a, @as(f32, @floatFromInt(t[2])) / 255 * a, a };
}

fn refNoise(cx: i32, cy: i32) f32 {
    const x: u32 = @bitCast(cx);
    const y: u32 = @bitCast(cy);
    var h: u32 = x *% 374761393 +% y *% 668265263;
    h = (h ^ (h >> 13)) *% 1274126177;
    h ^= h >> 16;
    return @as(f32, @floatFromInt(h & 255)) / 256.0;
}

fn mix(a: f32, b: f32, t: f32) f32 {
    return a * (1 - t) + b * t;
}

/// The sprite's alpha filtered bilinearly at a continuous texel position, as the glow's gathers do.
fn fract(v: f32) f32 {
    return v - @floor(v);
}

fn refAlphaBilinear(px: f32, py: f32) f32 {
    const bx = @floor(px - 0.5);
    const by = @floor(py - 0.5);
    const fx = px - 0.5 - bx;
    const fy = py - 0.5 - by;
    const a00 = refSource(bx + 0.5, by + 0.5)[3];
    const a10 = refSource(bx + 1.5, by + 0.5)[3];
    const a01 = refSource(bx + 0.5, by + 1.5)[3];
    const a11 = refSource(bx + 1.5, by + 1.5)[3];
    return mix(mix(a00, a10, fx), mix(a01, a11, fx), fy);
}

fn crackShows(local: [2]f32, damage: f32) bool {
    const x: usize = @intCast(@mod(@as(i32, @intFromFloat(@floor(local[0]))), 8));
    const y: usize = @intCast(@mod(@as(i32, @intFromFloat(@floor(local[1]))), 8));
    return @as(f32, @floatFromInt(crackValue(x, y))) / 255 > 1 - damage;
}

/// CPU model of the built-in shader for one texel position, premultiplied.
fn refMaterial(case: MaterialCase, weight: u8, px: f32, py: f32) [4]f32 {
    var c = refSource(px, py);
    const w = @as(f32, @floatFromInt(weight)) / 255;
    switch (case) {
        .flash => |f| {
            const t = std.math.clamp(f.amount + w, 0, 1);
            const k = byteColor(f.color);
            for (0..3) |i| c[i] = mix(c[i], k[i] * c[3], t);
        },
        .tint => |f| {
            const k = byteColor(f.color);
            switch (f.mode) {
                .multiply => {
                    const m: [4]f32 = .{ c[0] * k[0] * k[3], c[1] * k[1] * k[3], c[2] * k[2] * k[3], c[3] * k[3] };
                    c = .{ m[0], m[1], m[2], m[3] };
                },
                .add => for (0..3) |i| {
                    c[i] = @min(c[i] + k[i] * k[3] * c[3], c[3]);
                },
            }
        },
        .outline => |f| {
            const width = std.math.clamp(f.width, 0, 4);
            const rings: usize = @intFromFloat(@ceil(width));
            var reach: f32 = 0;
            for (1..rings + 1) |k| {
                const r = width * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(rings));
                for ([_]f32{ -1, 0, 1 }) |dy| for ([_]f32{ -1, 0, 1 }) |dx| {
                    if (dx == 0 and dy == 0) continue;
                    reach = @max(reach, refSource(px + dx * r, py + dy * r)[3]);
                };
            }
            const k = byteColor(f.color);
            const oa = k[3] * reach;
            for (0..3) |i| c[i] += k[i] * oa * (1 - c[3]);
            c[3] += oa * (1 - c[3]);
        },
        .dissolve => |f| {
            const t = std.math.clamp(f.threshold + w, 0, 1);
            const cell = @max(f.cell, 1);
            const n = refNoise(@intFromFloat(@floor(px / cell)), @intFromFloat(@floor(py / cell)));
            const band = f.edge_width * @min(1, 4 * t);
            if (n < t) {
                c = .{ 0, 0, 0, 0 };
            } else if (n < t + band) {
                const k = byteColor(f.edge);
                for (0..3) |i| c[i] = mix(c[i], k[i] * c[3], k[3]);
            }
        },
        .palette => |f| {
            const index = if (c[3] > 0) c[0] / c[3] else 0;
            const col: usize = @intFromFloat(@floor(index * 3 + 0.5));
            const lut = lutTexel(col, f.row);
            for (0..3) |i| c[i] = @as(f32, @floatFromInt(lut[i])) / 255 * c[3];
        },
        .grayscale => |amount| {
            const t = std.math.clamp(amount + w, 0, 1);
            const luma = c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722;
            for (0..3) |i| c[i] = mix(c[i], luma, t);
        },
        .glow => |f| {
            const t = std.math.clamp(f.amount + w, 0, 1);
            const core = @max(f.core, 0);
            const reach = core + @max(f.soft, 0);
            const k = byteColor(f.color);
            if (c[3] < 1 and reach > 0 and k[3] * t > 0) {
                var share: f32 = 0;
                // The spiral starts at an angle that depends on the pixel (interleaved gradient noise on the fragment position,
                // which is the texel position plus the sprite's origin in these tests), so thin parts do not cause streaks.
                const frag_x = px + mat_origin;
                const frag_y = py + mat_origin;
                const spin = 6.2831853 * fract(52.9829189 * fract(frag_x * 0.06711056 + frag_y * 0.00583715));
                for (0..32) |i| {
                    const r2 = (@as(f32, @floatFromInt(i)) + 0.5) / 32;
                    const radius = @sqrt(r2) * reach;
                    const angle = spin + @as(f32, @floatFromInt(i)) * 2.399963229728653;
                    share += refAlphaBilinear(px + @cos(angle) * radius, py + @sin(angle) * radius) * (1 - r2);
                }
                share /= 16;
                const x = @min(core / reach, 0.999);
                const s = @sqrt(1 - x * x);
                const edge_share = @max((std.math.acos(x) - x * (1 + (2.0 / 3.0) * (1 - x * x)) * s) / std.math.pi, 0.02);
                const u = std.math.clamp(share / edge_share, 0, 1);
                const oa = k[3] * t * (u * u * (3 - 2 * u));
                for (0..3) |i| c[i] += k[i] * oa * (1 - c[3]);
                c[3] += oa * (1 - c[3]);
            }
        },
        .cracks => |f| {
            const damage = std.math.clamp(f.damage, 0, 1);
            if (damage > 0 and c[3] > 0) {
                const local = [2]f32{ px - 4 + 4 + f.offset[0], py - 4 + 4 + f.offset[1] };
                const ink = byteColor(crack_ink);
                const edge = byteColor(crack_edge);
                if (crackShows(local, damage)) {
                    for (0..3) |i| c[i] = mix(c[i], ink[i] * c[3], ink[3]);
                } else if (crackShows(.{ local[0] - 1, local[1] - 1 }, damage)) {
                    for (0..3) |i| c[i] = mix(c[i], edge[i] * c[3], edge[3]);
                }
            }
        },
    }
    return c;
}

fn buildMaterial(case: MaterialCase, lut: gpu.Texture, pattern: gpu.Texture) gpu.Material {
    return switch (case) {
        .flash => |f| .flash(f.color, f.amount),
        .tint => |f| .tint(f.color, f.mode),
        .outline => |f| .outline(f.color, f.width),
        .dissolve => |f| .dissolve(f.threshold, f.edge, f.edge_width, f.cell),
        .palette => |f| .palette(lut, f.row),
        .grayscale => |a| .grayscale(a),
        .glow => |f| .glow(f.color, f.core, f.soft, f.amount),
        .cracks => |f| .cracks(pattern, f.damage, crack_ink, crack_edge, f.offset),
    };
}

fn overClear(c: [4]f32) [3]u8 {
    var out: [3]u8 = undefined;
    const bg = byteColor(mat_clear);
    for (0..3) |i| out[i] = @intFromFloat(@round(std.math.clamp(c[i] + bg[i] * (1 - c[3]), 0, 1) * 255));
    return out;
}

const mat_size = 40;
const mat_origin = 16;

fn renderOnly(drawer: *gpu.Drawer, target: gpu.Offscreen, tex: gpu.Texture, m: *const gpu.Material, weight: u8, blend: gpu.Blend) !void {
    _ = try renderSprite(drawer, target, tex, m, weight, blend);
}

fn drawMaterialSprite(drawer: *gpu.Drawer, target: *gpu.Offscreen, tex: gpu.Texture, m: *const gpu.Material, weight: u8, blend: gpu.Blend, pixels: *[mat_size * mat_size * 4]u8) !gpu.Stats {
    const stats = try renderSprite(drawer, target.*, tex, m, weight, blend);
    try target.readRgba(pixels);
    return stats;
}

fn renderSprite(drawer: *gpu.Drawer, target: gpu.Offscreen, tex: gpu.Texture, m: *const gpu.Material, weight: u8, blend: gpu.Blend) !gpu.Stats {
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = mat_origin, .y = mat_origin, .w = 8, .h = 8 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .flash = .{ .r = 0, .g = 0, .b = 0, .a = weight },
        .blend = blend,
        .filter = .point,
        .material = m,
    };
    return drawer.render(target, .{ .clear = mat_clear, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
}

fn expectMaterialPixels(label: []const u8, case: MaterialCase, weight: u8, pixels: *const [mat_size * mat_size * 4]u8, pad: u8) !void {
    var covered: usize = 0;
    var worst: u8 = 0;
    for (0..mat_size) |y| for (0..mat_size) |x| {
        const inside = x + pad >= mat_origin and x < mat_origin + 8 + pad and y + pad >= mat_origin and y < mat_origin + 8 + pad;
        const expected: [3]u8 = if (inside)
            overClear(refMaterial(case, weight, @as(f32, @floatFromInt(x)) - mat_origin + 0.5, @as(f32, @floatFromInt(y)) - mat_origin + 0.5))
        else
            .{ mat_clear.r, mat_clear.g, mat_clear.b };
        const actual = pixels[(y * mat_size + x) * 4 ..][0..4];
        if (!std.mem.eql(u8, actual[0..3], &expected)) covered += 1;
        for (expected, actual[0..3]) |e, a| worst = @max(worst, if (e > a) e - a else a - e);
        if (actual[3] != 255) return error.UnexpectedAlpha;
    };
    if (worst > 2) {
        std.debug.print("material {s}: pixels differ from the CPU reference by up to {d} ({d} pixels not exact)\n", .{ label, worst, covered });
        return error.PixelMismatch;
    }
}

pub fn materialDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.init() catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

const material_cases = [_]struct { name: []const u8, case: MaterialCase, weight: u8 = 0 }{
    .{ .name = "flash 0", .case = .{ .flash = .{ .color = .{ .r = 255, .g = 64, .b = 0, .a = 255 }, .amount = 0 } } },
    .{ .name = "flash 0.5", .case = .{ .flash = .{ .color = .{ .r = 255, .g = 64, .b = 0, .a = 255 }, .amount = 0.5 } } },
    .{ .name = "flash 1", .case = .{ .flash = .{ .color = .{ .r = 255, .g = 64, .b = 0, .a = 255 }, .amount = 1 } } },
    .{ .name = "flash 0 + weight 255", .case = .{ .flash = .{ .color = .{ .r = 10, .g = 200, .b = 255, .a = 255 }, .amount = 0 } }, .weight = 255 },
    .{ .name = "flash 0.25 + weight 128", .case = .{ .flash = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .amount = 0.25 } }, .weight = 128 },
    .{ .name = "tint multiply", .case = .{ .tint = .{ .color = .{ .r = 128, .g = 255, .b = 64, .a = 255 }, .mode = .multiply } } },
    .{ .name = "tint multiply alpha", .case = .{ .tint = .{ .color = .{ .r = 200, .g = 100, .b = 255, .a = 128 }, .mode = .multiply } } },
    .{ .name = "tint add", .case = .{ .tint = .{ .color = .{ .r = 60, .g = 0, .b = 130, .a = 255 }, .mode = .add } } },
    .{ .name = "outline 1", .case = .{ .outline = .{ .color = .{ .r = 0, .g = 255, .b = 0, .a = 255 }, .width = 1 } } },
    .{ .name = "outline 2", .case = .{ .outline = .{ .color = .{ .r = 0, .g = 255, .b = 0, .a = 255 }, .width = 2 } } },
    .{ .name = "outline 3 translucent", .case = .{ .outline = .{ .color = .{ .r = 255, .g = 255, .b = 0, .a = 128 }, .width = 3 } } },
    .{ .name = "dissolve 0", .case = .{ .dissolve = .{ .threshold = 0, .edge = .{ .r = 255, .g = 255, .b = 0, .a = 255 }, .edge_width = 0.25, .cell = 2 } } },
    .{ .name = "dissolve 0.5", .case = .{ .dissolve = .{ .threshold = 0.5, .edge = .{ .r = 255, .g = 255, .b = 0, .a = 255 }, .edge_width = 0.25, .cell = 2 } } },
    .{ .name = "dissolve 1", .case = .{ .dissolve = .{ .threshold = 1, .edge = .{ .r = 255, .g = 255, .b = 0, .a = 255 }, .edge_width = 0.25, .cell = 2 } } },
    .{ .name = "dissolve 0.25 + weight 64", .case = .{ .dissolve = .{ .threshold = 0.25, .edge = .{ .r = 255, .g = 0, .b = 255, .a = 255 }, .edge_width = 0.2, .cell = 1 } }, .weight = 64 },
    .{ .name = "palette row 0", .case = .{ .palette = .{ .row = 0 } } },
    .{ .name = "palette row 1", .case = .{ .palette = .{ .row = 1 } } },
    .{ .name = "grayscale 1", .case = .{ .grayscale = 1 } },
    .{ .name = "grayscale 0.5", .case = .{ .grayscale = 0.5 } },
    .{ .name = "grayscale 0 + weight 255", .case = .{ .grayscale = 0 }, .weight = 255 },
    .{ .name = "glow 2 + 3", .case = .{ .glow = .{ .color = .{ .r = 255, .g = 154, .b = 60, .a = 255 }, .core = 2, .soft = 3, .amount = 1 } } },
    .{ .name = "glow 1.3 + 5.5 translucent", .case = .{ .glow = .{ .color = .{ .r = 79, .g = 214, .b = 154, .a = 200 }, .core = 1.3, .soft = 5.5, .amount = 1 } } },
    .{ .name = "glow 0 + 4 half amount", .case = .{ .glow = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .core = 0, .soft = 4, .amount = 0.5 } } },
    .{ .name = "glow 2 + 7 + weight 64", .case = .{ .glow = .{ .color = .{ .r = 176, .g = 108, .b = 255, .a = 255 }, .core = 2, .soft = 7, .amount = 0.25 } }, .weight = 64 },
    .{ .name = "cracks early", .case = .{ .cracks = .{ .damage = 0.25, .offset = .{ 0, 0 } } } },
    .{ .name = "cracks both", .case = .{ .cracks = .{ .damage = 0.75, .offset = .{ 0, 0 } } } },
    .{ .name = "cracks both, offset", .case = .{ .cracks = .{ .damage = 0.75, .offset = .{ 3, -5 } } } },
    .{ .name = "cracks none", .case = .{ .cracks = .{ .damage = 0, .offset = .{ 0, 0 } } } },
};

test "built-in materials match a CPU reference, and an outline never reads the neighbouring region" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    const lut_pixels = lutPixels();
    const lut = try drawer.loadRgba(&lut_pixels, 4, 2, 16);
    defer drawer.releaseTexture(lut);
    const crack_pixels = crackPixels();
    const crack = try drawer.loadRgba(&crack_pixels, 8, 8, 32);
    defer drawer.releaseTexture(crack);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    for (material_cases) |entry| {
        const material = buildMaterial(entry.case, lut, crack);
        _ = try drawMaterialSprite(&drawer, &target, tex, &material, entry.weight, .premultiplied_alpha, &pixels);
        try expectMaterialPixels(entry.name, entry.case, entry.weight, &pixels, material.pad);
    }

    // The patch touches the region's right edge: an outline's pad area beside it is the outline colour, not the
    // neighbouring region's red.
    const outline = gpu.Material.outline(.{ .r = 0, .g = 255, .b = 0, .a = 255 }, 2);
    _ = try drawMaterialSprite(&drawer, &target, tex, &outline, 0, .premultiplied_alpha, &pixels);
    for ([_][2]usize{ .{ mat_origin + 8, mat_origin + 3 }, .{ mat_origin + 9, mat_origin + 4 } }) |at| {
        const px = pixels[(at[1] * mat_size + at[0]) * 4 ..][0..4];
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, px);
    }
    // Two texels past the patch, outside the ring: untouched background, and no red anywhere.
    try std.testing.expectEqualSlices(u8, &.{ 30, 60, 90, 255 }, pixels[((mat_origin + 3) * mat_size + mat_origin + 10) * 4 ..][0..4]);
    var red: usize = 0;
    for (0..mat_size * mat_size) |i| {
        if (pixels[i * 4] == 255 and pixels[i * 4 + 1] == 0) red += 1;
    }
    // The patch's own red-channel-255 columns are opaque (255, g, b): only (255, 0, *) would be the neighbour's red.
    try std.testing.expectEqual(@as(usize, 0), red);
}

test "straight-alpha blend draws the same materials" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    for ([_]usize{ 1, 5, 9, 13 }) |i| {
        const entry = material_cases[i];
        const material = buildMaterial(entry.case, tex, tex);
        const stats = try drawMaterialSprite(&drawer, &target, tex, &material, entry.weight, .straight_alpha, &pixels);
        try std.testing.expectEqual(@as(usize, 1), stats.draws);
        try expectMaterialPixels(entry.name, entry.case, entry.weight, &pixels, material.pad);
    }
    // Replace, subtract and channel-write blends have no material variant.
    const flash = gpu.Material.flash(mat_clear, 1);
    try std.testing.expectError(error.UnsupportedMaterialBlend, drawMaterialSprite(&drawer, &target, tex, &flash, 0, .replace, &pixels));
}

test "instanced sprite layers draw materials like world sprites" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 4 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    const lut_pixels = lutPixels();
    const lut = try drawer.loadRgba(&lut_pixels, 4, 2, 16);
    defer drawer.releaseTexture(lut);
    const crack_pixels = crackPixels();
    const crack = try drawer.loadRgba(&crack_pixels, 8, 8, 32);
    defer drawer.releaseTexture(crack);
    const base: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &sheet_instances, .filter = .point };
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const materials = [_]gpu.Material{
        .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0),
        .tint(.{ .r = 120, .g = 255, .b = 200, .a = 255 }, .multiply),
        .outline(.{ .r = 0, .g = 255, .b = 255, .a = 255 }, 2),
        .dissolve(0.3, .{ .r = 255, .g = 255, .b = 0, .a = 255 }, 0.2, 2),
        .palette(lut, 1),
        .grayscale(0.7),
        .glow(.{ .r = 255, .g = 154, .b = 60, .a = 255 }, 2, 7, 1),
        .cracks(crack, 0.75, crack_ink, crack_edge, .{ 1, 2 }),
    };
    for (materials, 0..) |m, i| {
        var label: [48]u8 = undefined;
        var layer = base;
        layer.material = m;
        try expectSheetPixels(&drawer, device, layer, try std.fmt.bufPrint(&label, "material {d}", .{i}));
        layer.snap = true;
        layer.scale = 1.5;
        layer.origin = .{ 5.25, 0.5 };
        try expectSheetPixels(&drawer, device, layer, try std.fmt.bufPrint(&label, "material {d}, snap and scale", .{i}));
    }
    for (materials, 0..) |m, i| {
        // Linear filtering and a half-size layer: padding and region clamps at a non-integer texel-to-pixel ratio.
        var label: [48]u8 = undefined;
        var layer = base;
        layer.material = m;
        layer.filter = .linear;
        layer.scale = 0.5;
        layer.origin = .{ 40.5, 40.25 };
        // A half-size layer covers a quarter of the pixels.
        try expectSheetPixelsCovering(&drawer, device, layer, try std.fmt.bufPrint(&label, "material {d}, linear and 0.5 scale", .{i}), 150);
    }
    var layer = base;
    layer.material = materials[2];
    layer.blend = .straight_alpha;
    layer.tint = white;
    try expectSheetPixels(&drawer, device, layer, "material, straight alpha");
    // An unregistered material and an unsupported blend are errors, not silent default draws.
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    layer.material = gpu.Material.custom(@enumFromInt(gpu.materials_first_custom), extern struct { a: [4]f32 }{ .a = .{ 0, 0, 0, 0 } }, 0, null);
    try std.testing.expectError(error.UnknownMaterial, drawer.render(target, .{ .layers = &.{.{ .sprites = layer }} }));
    layer.material = materials[0];
    layer.blend = .additive;
    _ = try drawer.render(target, .{ .layers = &.{.{ .sprites = layer }} });
}

const material_particles = [_]gpu.ParticleInstance{
    .{ .x = 20, .y = 40, .scale = 1, .region = 0, .tint = tintOf(255, 128, 64, 255) },
    .{ .x = 36, .y = 44, .scale = 1.5, .region = 1, .tint = tintOf(200, 255, 255, 128), .reserved = 128 },
    .{ .x = 60, .y = 30, .scale = 2, .region = 2, .tint = tintOf(255, 255, 255, 64), .flags = gpu.ParticleInstance.flip_x },
    .{ .x = 50, .y = 70, .scale = 1, .region = 4, .tint = tintOf(40, 220, 90, 200), .reserved = 255 },
    .{ .x = 24, .y = 80, .scale = 1, .region = 3, .reserved = 40 },
};

fn materialTargets(device: gpu.Device) ![2]gpu.Offscreen {
    var a = try gpu.Offscreen.init(device, 96, 96);
    errdefer a.deinit();
    return .{ a, try gpu.Offscreen.init(device, 96, 96) };
}

test "particle layers draw materials like world sprites, flash differs from default, and nothing builds mid-frame" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 8 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    const lut_pixels = lutPixels();
    const lut = try drawer.loadRgba(&lut_pixels, 4, 2, 16);
    defer drawer.releaseTexture(lut);
    const checker = try drawer.registerMaterial(.{
        .name = "checker",
        .fragment = host.shaders.checker,
        .fragment_array = host.shaders.checker_array,
        .fragment_straight = host.shaders.checker_straight,
        .fragment_straight_array = host.shaders.checker_straight_array,
        .abi = gpu.material_abi,
        .samplers = 1,
    });
    var targets = try materialTargets(device);
    defer for (&targets) |*t| t.deinit();
    const violations = gpu.gpu_counters.violations;

    const base: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &material_particles, .filter = .point };
    const materials = [_]gpu.Material{
        .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0),
        .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0.5),
        .tint(.{ .r = 120, .g = 255, .b = 200, .a = 255 }, .multiply),
        .outline(.{ .r = 0, .g = 255, .b = 255, .a = 255 }, 2),
        .dissolve(0.3, .{ .r = 255, .g = 255, .b = 0, .a = 255 }, 0.2, 2),
        .palette(lut, 1),
        .grayscale(0.7),
        .custom(checker, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null),
    };
    for (materials, 0..) |m, i| {
        // Every blend a particle layer allows (the custom checker has all four variants), against the same instances as world sprites.
        for ([_]gpu.Blend{ .premultiplied_alpha, .straight_alpha, .additive, .additive_premultiplied }) |blend| {
            var label: [64]u8 = undefined;
            var layer = base;
            layer.material = m;
            layer.blend = blend;
            try expectParticlesMatchWorld(&drawer, &targets[0], &targets[1], sheet, &.{layer}, try std.fmt.bufPrint(&label, "material {d} {s}", .{ i, @tagName(blend) }), 3, 0);
        }
        var layer = base;
        layer.material = m;
        layer.origin = .{ 3.5, 9.25 };
        layer.scale = 1.5;
        layer.snap = true;
        try expectParticlesMatchWorld(&drawer, &targets[0], &targets[1], sheet, &.{layer}, "origin, scale and snap", 3, 0);
    }

    // A built-in material changes the pixels: a full red flash turns every covered pixel red, the default keeps the art.
    var plain: [target_pixels]u8 = undefined;
    var red: [target_pixels]u8 = undefined;
    var layer = base;
    _ = try renderPixels(&drawer, &targets[0], &.{.{ .particles = layer }}, &plain);
    layer.material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1);
    _ = try renderPixels(&drawer, &targets[0], &.{.{ .particles = layer }}, &red);
    try std.testing.expect(!std.mem.eql(u8, &plain, &red));
    var reds: usize = 0;
    for (0..red.len / 4) |i| {
        const px = red[i * 4 ..][0..4];
        if (px[0] > 200 and px[1] < 40 and px[2] < 40) reds += 1;
    }
    try std.testing.expect(reds > 100);
    // `.default` is the plain path: an explicit default and an omitted material render the same.
    layer.material = .default;
    var again: [target_pixels]u8 = undefined;
    _ = try renderPixels(&drawer, &targets[0], &.{.{ .particles = layer }}, &again);
    try std.testing.expectEqualSlices(u8, &plain, &again);

    // Errors: an unregistered id, a custom material without the straight variant, an unsupported blend.
    layer.material = gpu.Material.custom(@enumFromInt(gpu.materials_first_custom + 5), extern struct { a: [4]f32 }{ .a = .{ 0, 0, 0, 0 } }, 0, null);
    try std.testing.expectError(error.UnknownMaterial, drawer.render(targets[0], .{ .layers = &.{.{ .particles = layer }} }));
    const no_straight = try drawer.registerMaterial(.{ .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .abi = gpu.material_abi, .samplers = 1 });
    layer.material = gpu.Material.custom(no_straight, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null);
    layer.blend = .straight_alpha;
    try std.testing.expectError(error.UnknownMaterial, drawer.render(targets[0], .{ .layers = &.{.{ .particles = layer }} }));
    layer.blend = .premultiplied_alpha;
    _ = try drawer.render(targets[0], .{ .layers = &.{.{ .particles = layer }} });
    layer.material = materials[0];
    layer.blend = .replace;
    try std.testing.expectError(error.UnsupportedSpriteBlend, drawer.render(targets[0], .{ .layers = &.{.{ .particles = layer }} }));
    try drawer.wait();
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "headless drawer batches particle materials and digests them only when present" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
    defer headless.deinit();
    try headless.enableMaterials();
    const sheet: gpu.SpriteSheet = .{ .texture = .{ .handle = @ptrFromInt(16), .width = 64, .height = 64, .layers = 1 }, .regions = @ptrFromInt(32), .region_count = 1 };
    const plain: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &material_particles };
    var layer = plain;
    _ = try headless.prepare(64, 64, .{ .layers = &.{.{ .particles = plain }} });
    const base_digest = headless.digest();
    layer.material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0.5);
    const stats = try headless.prepare(64, 64, .{ .layers = &.{ .{ .particles = plain }, .{ .particles = layer } } });
    try std.testing.expectEqual(@as(usize, 2), stats.draws);
    try std.testing.expectEqual(@as(usize, 1), stats.material_switches);
    try std.testing.expect(headless.digest() != base_digest);
    _ = try headless.prepare(64, 64, .{ .layers = &.{.{ .particles = plain }} });
    try std.testing.expectEqual(base_digest, headless.digest());
    layer.material = .custom(@enumFromInt(gpu.materials_first_custom), extern struct { a: [4]f32 }{ .a = .{ 0, 0, 0, 0 } }, 0, null);
    try std.testing.expectError(error.UnknownMaterial, headless.prepare(64, 64, .{ .layers = &.{.{ .particles = layer }} }));
}

const rotated_particles = [_]gpu.ParticleInstance{
    .{ .x = 30, .y = 34, .scale = 1.5, .region = 0, .rotation = 0.6, .tint = tintOf(255, 200, 150, 255) },
    .{ .x = 64, .y = 60, .scale = 1, .region = 1, .rotation = std.math.pi / 2.0, .flags = gpu.ParticleInstance.flip_x },
    .{ .x = 36, .y = 74, .scale = 2, .scale_y = 1.2, .region = 3, .rotation = -1.1, .tint = tintOf(120, 255, 200, 200) },
};

test "a rotated particle under an outline material, which grows the quad by its pad, covers what the world quad covers" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 8 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var targets = try materialTargets(device);
    defer for (&targets) |*t| t.deinit();
    const outline: gpu.Material = .outline(.{ .r = 0, .g = 255, .b = 255, .a = 255 }, 2);
    try std.testing.expect(outline.pad > 0);
    const plain: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &rotated_particles, .filter = .linear };
    var layer = plain;
    layer.material = outline;
    try expectParticlesMatchWorld(&drawer, &targets[0], &targets[1], sheet, &.{layer}, "rotated outline", 8, 0);
    // The pad shows: the outlined layer covers clearly more pixels than the same instances without it, and the ring is the material's colour.
    var with: [target_pixels]u8 = undefined;
    var without: [target_pixels]u8 = undefined;
    _ = try renderPixels(&drawer, &targets[0], &.{.{ .particles = layer }}, &with);
    _ = try renderPixels(&drawer, &targets[0], &.{.{ .particles = plain }}, &without);
    try std.testing.expect(coveredPixels(&with) > coveredPixels(&without) + 40);
    var ring: usize = 0;
    for (0..with.len / 4) |i| {
        const px = with[i * 4 ..][0..4];
        if (px[0] < 60 and px[1] > 200 and px[2] > 200) ring += 1;
    }
    try std.testing.expect(ring > 30);
}

fn particleMaterialRig(device: gpu.Device) !gpu.Drawer {
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 8 });
    errdefer drawer.deinit();
    try drawer.enableMaterials();
    return drawer;
}

fn drawMaterialParticles(drawer: *gpu.Drawer, target: gpu.Offscreen, sheet: gpu.SpriteSheet, material: gpu.Material) !void {
    const layer: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &material_particles, .filter = .point, .material = material };
    _ = try drawer.render(target, .{ .clear = particle_clear, .layers = &.{.{ .particles = layer }} });
    try drawer.wait();
}

test "particle-material pipelines are opt-in: a game that never draws one builds none, and the first frame builds them at the boundary" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    const before = gpu.gpu_counters.pipelines_created;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    const checker = try drawer.registerMaterial(.{ .name = "checker", .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .fragment_straight = host.shaders.checker_straight, .fragment_straight_array = host.shaders.checker_straight_array, .abi = gpu.material_abi, .samplers = 1 });
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    const sprite_only = gpu.gpu_counters.pipelines_created;
    // Per format a material shader with all four variants builds 4 world pipelines and 2 instanced ones, the built-ins and the checker
    // alike: 12 for the RGBA8 set. Nothing here is a particle pipeline.
    try std.testing.expect(sprite_only - before >= 12);
    try std.testing.expect(!drawer.material_particles_ready);
    for (drawer.pipelines.materials) |m| for (m.particles) |p| try std.testing.expect(p == null);

    // Frames without a particle material, and sprite materials, build nothing.
    const layer: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &material_particles, .filter = .point };
    _ = try drawer.render(target, .{ .layers = &.{.{ .particles = layer }} });
    try std.testing.expectEqual(sprite_only, gpu.gpu_counters.pipelines_created);
    try std.testing.expect(!drawer.material_particles_ready);

    // The first frame with a particle material builds them (built-ins and the checker: 2 each) at the frame boundary, not mid-frame.
    try drawMaterialParticles(&drawer, target, sheet, .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1));
    try std.testing.expect(drawer.material_particles_ready);
    try std.testing.expectEqual(sprite_only + 4, gpu.gpu_counters.pipelines_created);
    try std.testing.expect(drawer.pipelines.materials[0].particles[0] != null and drawer.pipelines.materials[0].particles[1] != null);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
    // Later frames build nothing, and a material registered later gets its own on registration.
    const built = gpu.gpu_counters.pipelines_created;
    try drawMaterialParticles(&drawer, target, sheet, .custom(checker, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null));
    try std.testing.expectEqual(built, gpu.gpu_counters.pipelines_created);
    const late = try drawer.registerMaterial(.{ .name = "late", .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .abi = gpu.material_abi, .samplers = 1 });
    // No straight variants: 3 sprite pipelines and 1 particle pipeline.
    try std.testing.expectEqual(built + 4, gpu.gpu_counters.pipelines_created);
    try drawMaterialParticles(&drawer, target, sheet, .custom(late, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null));
    try std.testing.expectEqual(built + 4, gpu.gpu_counters.pipelines_created);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "a live reload swaps a material's pipelines atomically, keeping its id, particles and every other material" {
    if (comptime !host.shader_reload.enabled) return error.SkipZigTest;
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    const checker_desc: gpu.MaterialDesc = .{ .name = "checker", .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .fragment_straight = host.shaders.checker_straight, .fragment_straight_array = host.shaders.checker_straight_array, .abi = gpu.material_abi, .samplers = 1 };
    const checker = try drawer.registerMaterial(checker_desc);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    const params = CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } };
    // A particle frame builds the particle pipelines, so the reload must carry them over.
    var before: [target_pixels]u8 = undefined;
    try drawMaterialParticles(&drawer, target, sheet, .custom(checker, params, 0, null));
    try target.readRgba(&before);
    const old_world = drawer.pipelines.materials[1].world[0][0].?;
    const old_particles = drawer.pipelines.materials[1].particles[0].?;
    const builtin_world = drawer.pipelines.materials[0].world[0][0].?;
    const created = gpu.gpu_counters.pipelines_created;

    try drawer.reloadMaterial(checker, checker_desc);
    try std.testing.expect(gpu.gpu_counters.pipelines_created > created);
    try std.testing.expect(drawer.pipelines.materials[1].world[0][0].? != old_world);
    try std.testing.expect(drawer.pipelines.materials[1].particles[0].? != old_particles);
    try std.testing.expectEqual(builtin_world, drawer.pipelines.materials[0].world[0][0].?);
    var after: [target_pixels]u8 = undefined;
    try drawMaterialParticles(&drawer, target, sheet, .custom(checker, params, 0, null));
    try target.readRgba(&after);
    try std.testing.expectEqualSlices(u8, &before, &after);

    // Refusals change nothing.
    const kept = drawer.pipelines.materials[1].world[0][0].?;
    var stale = checker_desc;
    stale.abi = gpu.material_abi + 1;
    try std.testing.expectError(error.MaterialAbiMismatch, drawer.reloadMaterial(checker, stale));
    var bad_samplers = checker_desc;
    bad_samplers.samplers = 3;
    try std.testing.expectError(error.InvalidMaterial, drawer.reloadMaterial(checker, bad_samplers));
    try std.testing.expectError(error.UnknownMaterial, drawer.reloadMaterial(@enumFromInt(gpu.materials_first_custom + 7), checker_desc));
    try std.testing.expectError(error.UnknownMaterial, drawer.reloadMaterial(.default, checker_desc));
    try std.testing.expectEqual(kept, drawer.pipelines.materials[1].world[0][0].?);

    // The built-in shader reloads through the same path and later sets would be built from the new code.
    try drawer.reloadMaterial(.flash, .{ .name = "builtin", .abi = gpu.material_abi, .samplers = 2, .fragment = host.shaders.sprite_material, .fragment_array = host.shaders.sprite_material_array, .fragment_straight = host.shaders.sprite_material_straight, .fragment_straight_array = host.shaders.sprite_material_straight_array });
    try std.testing.expect(drawer.pipelines.materials[0].world[0][0].? != builtin_world);
    try std.testing.expect(drawer.materials.builtin_desc != null);
    try drawMaterialParticles(&drawer, target, sheet, .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1));
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "a reload that fails in a later pipeline set leaves every set on the old shader" {
    if (comptime !host.shader_reload.enabled) return error.SkipZigTest;
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const desc: gpu.MaterialDesc = .{ .name = "checker", .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .fragment_straight = host.shaders.checker_straight, .fragment_straight_array = host.shaders.checker_straight_array, .abi = gpu.material_abi, .samplers = 1 };
    const checker = try drawer.registerMaterial(desc);
    try drawer.prepareParticleMaterials();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expect(drawer.hdr_ready);
    const slot = 1;
    const rgba_world = drawer.pipelines.materials[slot].world[0][0].?;
    const rgba_particles = drawer.pipelines.materials[slot].particles[0].?;
    const hdr_world = drawer.hdr_pipelines.materials[slot].world[0][0].?;
    const hdr_particles = drawer.hdr_pipelines.materials[slot].particles[0].?;
    const old_bytes = drawer.materials.owned[slot - 1].ptr;

    // The RGBA8 set is rebuilt first and succeeds; the HDR set then fails: the first set must be put back, and the failed
    // reload must not keep the new shader bytes (the allocator's leak check covers them).
    pipeline.test_fail_format = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    defer pipeline.test_fail_format = null;
    try std.testing.expectError(error.InjectedPipelineFailure, drawer.reloadMaterial(checker, desc));
    try std.testing.expectEqual(rgba_world, drawer.pipelines.materials[slot].world[0][0].?);
    try std.testing.expectEqual(rgba_particles, drawer.pipelines.materials[slot].particles[0].?);
    try std.testing.expectEqual(hdr_world, drawer.hdr_pipelines.materials[slot].world[0][0].?);
    try std.testing.expectEqual(hdr_particles, drawer.hdr_pipelines.materials[slot].particles[0].?);
    try std.testing.expectEqual(old_bytes, drawer.materials.owned[slot - 1].ptr);

    // The same reload goes through once the failure is gone, and swaps every set.
    pipeline.test_fail_format = null;
    try drawer.reloadMaterial(checker, desc);
    try std.testing.expect(rgba_world != drawer.pipelines.materials[slot].world[0][0].?);
    try std.testing.expect(hdr_world != drawer.hdr_pipelines.materials[slot].world[0][0].?);
    try std.testing.expect(old_bytes != drawer.materials.owned[slot - 1].ptr);
}

test "rebuilding the built-in pipelines that fails in a later set leaves every set on the old pipelines" {
    if (comptime !host.shader_reload.enabled) return error.SkipZigTest;
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const desc: gpu.MaterialDesc = .{ .name = "checker", .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .fragment_straight = host.shaders.checker_straight, .fragment_straight_array = host.shaders.checker_straight_array, .abi = gpu.material_abi, .samplers = 1 };
    _ = try drawer.registerMaterial(desc);
    try drawer.prepareParticleMaterials();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expect(drawer.hdr_ready);
    const rgba_sprite = drawer.pipelines.sprites[0][0].?;
    const rgba_post = drawer.pipelines.post.composite.?;
    const hdr_sprite = drawer.hdr_pipelines.sprites[0][0].?;

    // The RGBA8 set is rebuilt first and succeeds; the HDR set then fails on its material: nothing is swapped.
    pipeline.test_fail_format = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    defer pipeline.test_fail_format = null;
    try std.testing.expectError(error.InjectedPipelineFailure, drawer.reloadBuiltins());
    try std.testing.expectEqual(rgba_sprite, drawer.pipelines.sprites[0][0].?);
    try std.testing.expectEqual(rgba_post, drawer.pipelines.post.composite.?);
    try std.testing.expectEqual(hdr_sprite, drawer.hdr_pipelines.sprites[0][0].?);

    pipeline.test_fail_format = null;
    try drawer.reloadBuiltins();
    try std.testing.expect(rgba_sprite != drawer.pipelines.sprites[0][0].?);
    try std.testing.expect(hdr_sprite != drawer.hdr_pipelines.sprites[0][0].?);
}

test "particle-material pipelines follow the HDR and swapchain sets built after they were prepared" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    try drawer.prepareParticleMaterials();
    try std.testing.expect(drawer.material_particles_ready);

    // The HDR set is built after the prepare (at `enablePost`, a boundary): it must get its own particle-material pipelines.
    const before_hdr = gpu.gpu_counters.pipelines_created;
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expect(drawer.hdr_ready);
    try std.testing.expect(gpu.gpu_counters.pipelines_created > before_hdr);
    try std.testing.expect(drawer.hdr_pipelines.materials[0].particles[0] != null and drawer.hdr_pipelines.materials[0].particles[1] != null);

    // So does a swapchain-format set created after it (the path `present` and `warm` take for a window's format).
    if (!device.metal) {
        const before_swap = gpu.gpu_counters.pipelines_created;
        try drawer.warm(.{ .target = target, .swapchain_format = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM });
        try std.testing.expect(gpu.gpu_counters.pipelines_created > before_swap);
        try std.testing.expect(drawer.swapchain_pipelines.materials[0].particles[0] != null and drawer.swapchain_pipelines.materials[0].particles[1] != null);
    }

    // A material particle layer inside the post_world bracket draws in the HDR world pass, with nothing built mid-frame.
    const layer: gpu.ParticleLayer = .{ .sheet = sheet, .instances = &material_particles, .filter = .point, .material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1) };
    const frame = [_]gpu.Layer{ .post_world, .{ .particles = layer }, .{ .post = .{ .tonemap = .none } } };
    const before_frame = gpu.gpu_counters.pipelines_created;
    var pixels: [target_pixels]u8 = undefined;
    const stats = try renderPixels(&drawer, &target, &frame, &pixels);
    try drawer.wait();
    try std.testing.expect(drawer.hdrActive());
    try std.testing.expect(stats.draws >= 1);
    try std.testing.expect(coveredPixels(&pixels) > 60);
    try std.testing.expectEqual(before_frame, gpu.gpu_counters.pipelines_created);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "prepareParticleMaterials builds them at a frame boundary, refuses inside the compose window, and the first frame then builds nothing" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();

    gpu.Guard.compose_open = true;
    try std.testing.expectError(error.ParticleMaterialsPreparedWhileComposing, drawer.prepareParticleMaterials());
    gpu.Guard.compose_open = false;
    try std.testing.expect(!drawer.material_particles_ready);

    const before = gpu.gpu_counters.pipelines_created;
    try drawer.prepareParticleMaterials();
    try std.testing.expect(drawer.material_particles_ready);
    try std.testing.expectEqual(before + 2, gpu.gpu_counters.pipelines_created); // the built-ins' premultiplied and straight pair
    try drawer.prepareParticleMaterials(); // idempotent
    try std.testing.expectEqual(before + 2, gpu.gpu_counters.pipelines_created);

    try drawMaterialParticles(&drawer, target, sheet, .grayscale(0.5));
    try std.testing.expectEqual(before + 2, gpu.gpu_counters.pipelines_created);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "a refused lazy particle-material build is logged once, not retried, and the layer draws with the default shader" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    const red: gpu.Material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1);
    var plain: [target_pixels]u8 = undefined;
    try drawMaterialParticles(&drawer, target, sheet, .{});
    try target.readRgba(&plain);
    var drawn: [target_pixels]u8 = undefined;

    pipeline.test_fail_format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
    defer pipeline.test_fail_format = null;
    // The first frame with a particle material tries the build, which fails: the frame still draws, with the default shader.
    try drawMaterialParticles(&drawer, target, sheet, red);
    try target.readRgba(&drawn);
    try std.testing.expect(!drawer.material_particles_ready);
    try std.testing.expect(drawer.material_particles_failed);
    try std.testing.expectEqualSlices(u8, &plain, &drawn);
    // Later frames do not retry: no pipeline is created, even once the failure is gone.
    pipeline.test_fail_format = null;
    const latched = gpu.gpu_counters.pipelines_created;
    try drawMaterialParticles(&drawer, target, sheet, red);
    try std.testing.expectEqual(latched, gpu.gpu_counters.pipelines_created);
    try std.testing.expect(!drawer.material_particles_ready);
    // The material is still checked: an unregistered id is an error, as when the pipelines exist.
    const unknown = gpu.Material.custom(@enumFromInt(gpu.materials_first_custom + 5), extern struct { a: [4]f32 }{ .a = .{ 0, 0, 0, 0 } }, 0, null);
    try std.testing.expectError(error.UnknownMaterial, drawMaterialParticles(&drawer, target, sheet, unknown));

    // An explicit prepare builds them and turns the materials back on.
    try drawer.prepareParticleMaterials();
    try std.testing.expect(drawer.material_particles_ready and !drawer.material_particles_failed);
    try drawMaterialParticles(&drawer, target, sheet, red);
    try target.readRgba(&drawn);
    try std.testing.expect(!std.mem.eql(u8, &plain, &drawn));
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

test "materialParticlesFailed and Stats.particle_material_fallbacks show the fallback, retryParticleMaterials tries again, and a later success clears it" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const violations = gpu.gpu_counters.violations;
    var drawer = try particleMaterialRig(device);
    defer drawer.deinit();
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var target = try gpu.Offscreen.init(device, 96, 96);
    defer target.deinit();
    const red: gpu.Material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 1);
    const layers = [_]gpu.Layer{.{ .particles = .{ .sheet = sheet, .instances = &material_particles, .filter = .point, .material = red } }};
    try std.testing.expect(!drawer.materialParticlesFailed());

    pipeline.test_fail_format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
    defer pipeline.test_fail_format = null;
    const failed = try drawer.render(target, .{ .clear = particle_clear, .layers = &layers });
    try drawer.wait();
    try std.testing.expect(drawer.materialParticlesFailed());
    try std.testing.expectEqual(@as(usize, 1), failed.particle_material_fallbacks);
    // A frame without a material layer counts none, and the latch stays.
    const plain_layers = [_]gpu.Layer{.{ .particles = .{ .sheet = sheet, .instances = &material_particles, .filter = .point } }};
    const plain = try drawer.render(target, .{ .clear = particle_clear, .layers = &plain_layers });
    try drawer.wait();
    try std.testing.expectEqual(@as(usize, 0), plain.particle_material_fallbacks);
    try std.testing.expect(drawer.materialParticlesFailed());

    // A retry while the GPU still refuses: the next frame tries once and latches again.
    drawer.retryParticleMaterials();
    try std.testing.expect(!drawer.materialParticlesFailed());
    const again = try drawer.render(target, .{ .clear = particle_clear, .layers = &layers });
    try drawer.wait();
    try std.testing.expect(drawer.materialParticlesFailed());
    try std.testing.expectEqual(@as(usize, 1), again.particle_material_fallbacks);

    // The failure is gone: a retry builds them on the next frame and the fallback count returns to 0.
    pipeline.test_fail_format = null;
    drawer.retryParticleMaterials();
    const fixed = try drawer.render(target, .{ .clear = particle_clear, .layers = &layers });
    try drawer.wait();
    try std.testing.expect(!drawer.materialParticlesFailed());
    try std.testing.expect(drawer.material_particles_ready);
    try std.testing.expectEqual(@as(usize, 0), fixed.particle_material_fallbacks);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
}

const CheckerParams = extern struct { a: [4]f32, b: [4]f32, cell: [4]f32 };

test "a custom material shader built through shaders.sh draws on both paths" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 4 });
    defer drawer.deinit();
    const id = try drawer.registerMaterial(.{
        .name = "checker",
        .fragment = host.shaders.checker,
        .fragment_array = host.shaders.checker_array,
        .fragment_straight = host.shaders.checker_straight,
        .fragment_straight_array = host.shaders.checker_straight_array,
        .abi = gpu.material_abi, .samplers = 1,
    });
    try std.testing.expect(@intFromEnum(id) >= gpu.materials_first_custom);
    const params: CheckerParams = .{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } };
    const material = gpu.Material.custom(id, params, 0, null);
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    for ([_]gpu.Blend{ .premultiplied_alpha, .straight_alpha }) |blend| {
        _ = try drawMaterialSprite(&drawer, &target, tex, &material, 0, blend, &pixels);
        var opaque_pixels: usize = 0;
        for (0..8) |y| for (0..8) |x| {
            const t = materialTexel(@intCast(x), @intCast(y));
            const px = pixels[((mat_origin + y) * mat_size + mat_origin + x) * 4 ..][0..4];
            if (t[3] == 0) {
                try std.testing.expectEqualSlices(u8, &.{ 30, 60, 90, 255 }, px);
                continue;
            }
            opaque_pixels += 1;
            const red = ((x / 2) + (y / 2)) % 2 == 0;
            try std.testing.expectEqualSlices(u8, if (red) &.{ 255, 0, 0, 255 } else &.{ 0, 0, 255, 255 }, px);
        };
        try std.testing.expectEqual(@as(usize, 20), opaque_pixels);
    }
    // The same shader on a sprite layer: its region bounds come from the instanced vertex shader.
    const fixture: SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var layer: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &sheet_instances, .filter = .point };
    layer.material = material;
    try expectSheetPixels(&drawer, device, layer, "custom checker");
    // Only the registered ids are valid, and a second registration gets the next id.
    const second = try drawer.registerMaterial(.{ .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .abi = gpu.material_abi, .samplers = 1 });
    try std.testing.expectEqual(@intFromEnum(id) + 1, @intFromEnum(second));
    const without_straight = gpu.Material.custom(second, params, 0, null);
    try std.testing.expectError(error.UnknownMaterial, drawMaterialSprite(&drawer, &target, tex, &without_straight, 0, .straight_alpha, &pixels));
    _ = try drawMaterialSprite(&drawer, &target, tex, &without_straight, 0, .premultiplied_alpha, &pixels);
}

test "materials break a run only when the material differs, and the profiler counts the switches" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enableMaterials();
    const tex = headless.texture(16, 8);
    const red: ui.draw.Color = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const a = gpu.Material.flash(red, 0);
    const b = gpu.Material.grayscale(0.5);
    const same_as_a = gpu.Material.flash(red, 0);
    var world: [16]gpu.World = undefined;
    const sprite = struct {
        fn make(t: gpu.Texture, m: ?*const gpu.Material, weight: u8, i: usize) gpu.World {
            return .{ .sprite = .{
                .texture = t,
                .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
                .dst = .{ .x = @floatFromInt(i * 9), .y = 0, .w = 8, .h = 8 },
                .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                .flash = .{ .r = 0, .g = 0, .b = 0, .a = weight },
                .blend = .premultiplied_alpha,
                .material = m,
            } };
        }
    }.make;
    // Same material, a different per-sprite amount each: one draw, and equal values behind different pointers merge.
    for (&world, 0..) |*w, i| w.* = sprite(tex, if (i % 2 == 0) &a else &same_as_a, @intCast(i * 16), i);
    var stats = try headless.prepare(200, 40, .{ .layers = &.{.{ .world = &world }} });
    try std.testing.expectEqual(@as(usize, 1), stats.draws);
    try std.testing.expectEqual(@as(usize, 1), stats.material_switches);
    const merged = headless.digest();
    // Alternating materials: one draw each.
    for (&world, 0..) |*w, i| w.* = sprite(tex, if (i % 2 == 0) &a else &b, 0, i);
    stats = try headless.prepare(200, 40, .{ .layers = &.{.{ .world = &world }} });
    try std.testing.expectEqual(@as(usize, 16), stats.draws);
    try std.testing.expectEqual(@as(usize, 16), stats.material_switches);
    try std.testing.expect(headless.digest() != merged);
    // Default, material, default: three draws, two switches into and out of the material (plus none at the start).
    world[0] = sprite(tex, null, 0, 0);
    world[1] = sprite(tex, &a, 0, 1);
    world[2] = sprite(tex, null, 0, 2);
    world[3] = sprite(tex, null, 0, 3);
    stats = try headless.prepare(200, 40, .{ .layers = &.{.{ .world = world[0..4] }} });
    try std.testing.expectEqual(@as(usize, 3), stats.draws);
    try std.testing.expectEqual(@as(usize, 2), stats.material_switches);
    // Sprite layers with and without a material, and a frame with no material reports no switch.
    var sheet_texture = headless.texture(16, 16);
    sheet_texture.layers = 1;
    const sheet: gpu.SpriteSheet = .{ .texture = sheet_texture, .regions = @ptrFromInt(0x10), .region_count = 1 };
    const instances = [_]gpu.SpriteInstance{ .{ .x = 0, .y = 0, .scale = 1, .region = 0, .flash = 10 }, .{ .x = 4, .y = 0, .scale = 1, .region = 0, .flash = 200 } };
    stats = try headless.prepare(200, 40, .{ .layers = &.{
        .{ .sprites = .{ .sheet = sheet, .instances = &instances } },
        .{ .sprites = .{ .sheet = sheet, .instances = &instances, .material = a } },
        .{ .sprites = .{ .sheet = sheet, .instances = &instances, .material = same_as_a } },
        .{ .sprites = .{ .sheet = sheet, .instances = &instances, .material = b, .tint = white } },
    } });
    // Layers never merge, so four draws; the two layers with equal materials are not a switch between them.
    try std.testing.expectEqual(@as(usize, 4), stats.draws);
    try std.testing.expectEqual(@as(usize, 2), stats.material_switches);
    stats = try headless.prepare(200, 40, .{ .layers = &.{.{ .world = &.{sprite(tex, null, 0, 0)} }} });
    try std.testing.expectEqual(@as(usize, 0), stats.material_switches);
    // A frame without a material digests as it always did: the same scene twice, with and without the opt-in.
    var plain = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer plain.deinit();
    const plain_tex = plain.texture(16, 8);
    _ = try plain.prepare(200, 40, .{ .layers = &.{.{ .world = &.{sprite(plain_tex, null, 0, 0)} }} });
    const plain_digest = plain.digest();
    _ = try headless.prepare(200, 40, .{ .layers = &.{.{ .world = &.{sprite(tex, null, 0, 0)} }} });
    try std.testing.expectEqual(plain_digest, headless.digest());
    // Unregistered materials and an overfull table fail the frame.
    var bare = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer bare.deinit();
    const bare_tex = bare.texture(16, 8);
    try std.testing.expectError(error.UnknownMaterial, bare.prepare(200, 40, .{ .layers = &.{.{ .world = &.{sprite(bare_tex, &a, 0, 0)} }} }));
}

test "every material draws without a GPU violation, including its first use inside the compose window" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    try drawer.enableMaterials();
    const id = try drawer.registerMaterial(.{ .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .fragment_straight = host.shaders.checker_straight, .fragment_straight_array = host.shaders.checker_straight_array, .abi = gpu.material_abi, .samplers = 1 });
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    const atlas = materialAtlas();
    const lut_pixels = lutPixels();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    const lut = try drawer.loadRgba(&lut_pixels, 4, 2, 16);
    defer drawer.releaseTexture(lut);
    const crack_pixels = crackPixels();
    const crack = try drawer.loadRgba(&crack_pixels, 8, 8, 32);
    defer drawer.releaseTexture(crack);
    try drawer.warm(.{ .target = target });

    const before = counters.*;
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        for ([_]gpu.Blend{ .premultiplied_alpha, .straight_alpha }) |blend| {
            for (material_cases) |entry| {
                const material = buildMaterial(entry.case, lut, crack);
                try renderOnly(&drawer, target, tex, &material, entry.weight, blend);
            }
            const custom = gpu.Material.custom(id, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 1, 0, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null);
            try renderOnly(&drawer, target, tex, &custom, 0, blend);
        }
        // Registering inside the compose window is refused, not built mid-frame.
        try std.testing.expectError(error.MaterialRegisteredWhileComposing, drawer.registerMaterial(.{ .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .abi = gpu.material_abi }));
    }
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);

    // A pipeline built inside the compose window is a violation, counted like any other mid-frame GPU create.
    const saved = gpu.Guard.panic_on_violation;
    gpu.Guard.panic_on_violation = false;
    defer gpu.Guard.panic_on_violation = saved;
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    const violations = counters.violations;
    gpu.Guard.pipelineCreation();
    try std.testing.expectEqual(violations + 1, counters.violations);
}


/// Draws the sprite (atlas region 0, 8 x 8 texels) at `dst` with `filter` and returns the pixels of a 40 x 40 target.
fn drawScaledSprite(drawer: *gpu.Drawer, target: *gpu.Offscreen, tex: gpu.Texture, m: *const gpu.Material, dst: ui.draw.Rect, filter: gpu.Filter, pixels: *[mat_size * mat_size * 4]u8) !void {
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = dst,
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .premultiplied_alpha,
        .filter = filter,
        .material = m,
    };
    _ = try drawer.render(target.*, .{ .clear = mat_clear, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    try target.readRgba(pixels);
}

test "an outline never reads past its region, with linear filtering, fractional widths and half-size sprites" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    const green: ui.draw.Color = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
    // The opaque patch ends at the region's right edge (texel x = 8); the next texel belongs to the red neighbour,
    // which a tap on the boundary would see.
    for ([_]struct { scale: f32, width: f32, column: usize, rows: [2]usize }{
        .{ .scale = 0.5, .width = 1, .column = mat_origin + 4, .rows = .{ mat_origin + 1, mat_origin + 2 } },
        .{ .scale = 1.0, .width = 1.5, .column = mat_origin + 9, .rows = .{ mat_origin + 3, mat_origin + 4 } },
        .{ .scale = 1.0, .width = 1, .column = mat_origin + 9, .rows = .{ mat_origin + 3, mat_origin + 4 } },
    }) |case| for ([_]gpu.Filter{ .point, .linear }) |filter| {
        const outline = gpu.Material.outline(green, case.width);
        const size = 8 * case.scale;
        try drawScaledSprite(&drawer, &target, tex, &outline, .{ .x = mat_origin, .y = mat_origin, .w = size, .h = size }, filter, &pixels);
        for (case.rows) |row| {
            const px = pixels[(row * mat_size + case.column) * 4 ..][0..4];
            // The outline is green over the background; the neighbour's red must never appear.
            if (px[0] > 100) {
                std.debug.print("outline at scale {d}, width {d}: pixel ({d},{d}) is {any}, the neighbour's red bled in\n", .{ case.scale, case.width, case.column, row, px.* });
                return error.OutlineBled;
            }
        }
        // And the outline is there where it belongs: texel (2, 3), left of the patch's first column.
        if (case.scale == 1.0) {
            const near = pixels[((mat_origin + 3) * mat_size + mat_origin + 2) * 4 ..][0..4];
            try std.testing.expect(near[1] > 150 and near[0] < 100);
        }
    };
    // Texel (7, 0) is transparent and 1.5 texels from the patch, so a ring of width <= 1.25 finds nothing legitimate
    // there. Its right-hand taps sit near the region's edge: a linear tap that mixes in the red neighbour (or an
    // inclusive bound) draws a green pixel that is not outlining anything.
    for ([_]f32{ 0.6, 1.0, 1.25 }) |width| {
        const outline = gpu.Material.outline(green, width);
        try drawScaledSprite(&drawer, &target, tex, &outline, .{ .x = mat_origin, .y = mat_origin, .w = 8, .h = 8 }, .linear, &pixels);
        const px = pixels[(mat_origin * mat_size + mat_origin + 7) * 4 ..][0..4];
        if (px[1] > 100) {
            std.debug.print("outline width {d}: pixel (7,0) is {any}, a tap read the neighbouring region\n", .{ width, px.* });
            return error.OutlineBled;
        }
    }
}

test "registration copies the shader bytes, refuses another ABI and leaves nothing behind on failure" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    const a = std.testing.allocator;
    var desc: gpu.MaterialDesc = .{ .name = "checker", .abi = gpu.material_abi, .fragment = host.shaders.checker, .fragment_array = host.shaders.checker_array, .samplers = 1 };

    // Another ABI is refused before anything is built.
    desc.abi = gpu.material_abi + 1;
    try std.testing.expectError(error.MaterialAbiMismatch, drawer.registerMaterial(desc));
    desc.abi = gpu.material_abi;

    // A failure halfway (the straight variant is not SPIR-V) releases the pipelines already built and keeps the slot.
    desc.fragment_straight = .{ "not spir-v", "not msl" };
    try std.testing.expectError(error.ShaderCreation, drawer.registerMaterial(desc));
    try std.testing.expect(drawer.pipelines.materials[1].world[0][0] == null);
    try std.testing.expect(drawer.pipelines.materials[1].world[1][0] == null);
    try std.testing.expect(drawer.pipelines.materials[1].instanced[0] == null);
    try std.testing.expect(drawer.materials.custom[0] == null);
    desc.fragment_straight = null;

    // The drawer owns what it registered: the caller's bytes may be freed or overwritten afterwards.
    var blobs: [4][]u8 = undefined;
    for (&blobs, [_][]const u8{ host.shaders.checker[0], host.shaders.checker[1], host.shaders.checker_array[0], host.shaders.checker_array[1] }) |*blob, src|
        blob.* = try a.dupe(u8, src);
    desc.fragment = .{ blobs[0], blobs[1] };
    desc.fragment_array = .{ blobs[2], blobs[3] };
    const id = try drawer.registerMaterial(desc);
    try std.testing.expectEqual(@as(u16, gpu.materials_first_custom), @intFromEnum(id));
    for (blobs) |blob| {
        @memset(blob, 0xaa);
        a.free(blob);
    }
    const kept = drawer.materials.custom[0].?;
    try std.testing.expectEqualSlices(u8, host.shaders.checker[0], kept.fragment[0]);
    try std.testing.expectEqualSlices(u8, host.shaders.checker_array[1], kept.fragment_array[1]);
    try std.testing.expectEqualStrings("checker", kept.name);
    try std.testing.expect(@intFromPtr(kept.fragment[0].ptr) % 4 == 0);
    // And it still draws.
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    const material = gpu.Material.custom(id, CheckerParams{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } }, 0, null);
    _ = try drawMaterialSprite(&drawer, &target, tex, &material, 0, .premultiplied_alpha, &pixels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[((mat_origin + 2) * mat_size + mat_origin + 3) * 4 ..][0..4]);
}

test "an outline on a texture that is not resident reads the placeholder in bounds" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    // The sprite's texture was requested in the compose window and its creation fails, so it resolves to the drawer's
    // 1x1 solid while the material's region (0..8 texels) lies far outside that texture.
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    gpu.Health.inject_create_failures = 1;
    const green: ui.draw.Color = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
    const outline = gpu.Material.outline(green, 1.5);
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = mat_origin, .y = mat_origin, .w = 8, .h = 8 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .premultiplied_alpha,
        .material = &outline,
    };
    _ = try drawer.render(target, .{ .clear = mat_clear, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    gpu.Guard.compose_open = false;
    try std.testing.expect(drawer.textureFailed(tex));
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    try target.readRgba(&pixels);
    // One texel left of the sprite: only the outline can colour it, from taps that the clamp keeps on the placeholder.
    const ring = pixels[((mat_origin + 4) * mat_size + mat_origin - 1) * 4 ..][0..4];
    try std.testing.expect(ring[1] > 150 and ring[0] < 100);
}

// Soft masks (docs/host.md "Soft masks"). The shader's mapping is checked against its CPU twin in src/gpu/softmask.zig; these
// render real frames and read pixels back.

const mask_size = 128;
const mask_white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const mask_black: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

const MaskRig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    solid: gpu.Texture,
    pixels: [mask_size * mask_size * 4]u8 = undefined,

    fn init(rig: *MaskRig) !void {
        rig.device = try materialDevice();
        errdefer sdl.SDL_Quit();
        errdefer rig.device.deinit();
        rig.drawer = try gpu.Drawer.init(std.testing.allocator, rig.device, .{ .linear = true });
        errdefer rig.drawer.deinit();
        rig.target = try gpu.Offscreen.init(rig.device, mask_size, mask_size);
        errdefer rig.target.deinit();
        rig.solid = try rig.drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    }

    fn deinit(rig: *MaskRig) void {
        rig.drawer.releaseTexture(rig.solid);
        rig.target.deinit();
        rig.drawer.deinit();
        rig.device.deinit();
        sdl.SDL_Quit();
    }

    /// A 1 x n or w x h mask texture from alpha values (white RGB).
    fn alphaTexture(rig: *MaskRig, comptime w: u32, comptime h: u32, alphas: [w * h]u8, array: bool) !gpu.Texture {
        var rgba: [w * h * 4]u8 = undefined;
        for (alphas, 0..) |a, i| rgba[i * 4 ..][0..4].* = .{ 255, 255, 255, a };
        if (array) return rig.drawer.loadRgbaArray(&.{.{ .pixels = &rgba, .width = w, .height = h, .pitch = w * 4 }}, .{});
        return rig.drawer.loadRgba(&rgba, w, h, w * 4);
    }

    fn pixel(rig: *const MaskRig, x: usize, y: usize) [3]u8 {
        return rig.pixels[(y * mask_size + x) * 4 ..][0..3].*;
    }

    /// Renders `commands` (texture 0 is the solid, 1 the mask texture, if any) and reads the frame back.
    fn draw(rig: *MaskRig, commands: []const ui.draw.Command, masks: []const ui.draw.MaskEntry, paints: []const ui.draw.PaintEntry, mask_texture: ?gpu.Texture, revision: ?u64) !void {
        const textures = [_]?gpu.Texture{ rig.solid, mask_texture };
        _ = try rig.drawer.render(rig.target, .{ .clear = mask_black, .layers = &.{.{ .ui = .{
            .commands = commands,
            .mask_table = masks,
            .paint_table = paints,
            .textures = &textures,
            .revision = revision,
        } }} });
        try rig.target.readRgba(&rig.pixels);
    }
};

fn solidQuad(x: f32, y: f32, w: f32, h: f32, refs: ui.draw.MaskRefs) ui.draw.Command {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = mask_white, .mask = refs } };
}

fn rectMask(x: f32, y: f32, w: f32, h: f32) ui.draw.MaskEntry {
    return .{ .edges = .{ .{ x, x, x + w, x + w }, .{ y, y, y + h, y + h } } };
}

fn expectNear(expected: i32, actual: u8, tolerance: i32) !void {
    try std.testing.expect(@abs(expected - @as(i32, actual)) <= tolerance);
}

test "a sprite mask scales a quad by its alpha, on a 2D and an array mask texture" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    // Four texels across 80 px: alpha 255, 170, 85, 0 at the texel centres 10, 30, 50 and 70 px.
    for ([_]bool{ false, true }) |array| {
        const mask_texture = try rig.alphaTexture(4, 1, .{ 255, 170, 85, 0 }, array);
        defer rig.drawer.releaseTexture(mask_texture);
        const entry: ui.draw.MaskEntry = .{
            .texture = 1,
            .edges = .{ .{ 8, 8, 88, 88 }, .{ 20, 20, 40, 40 } },
            .texels = .{ .{ 0, 0, 4, 4 }, .{ 0, 0, 1, 1 } },
        };
        try rig.draw(&.{solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 })}, &.{entry}, &.{}, mask_texture, null);
        try expectNear(255, rig.pixel(18, 30)[0], 6); // texel 0 centre
        try expectNear(170, rig.pixel(38, 30)[0], 6);
        try expectNear(85, rig.pixel(58, 30)[0], 6);
        try expectNear(0, rig.pixel(78, 30)[0], 6);
        // Outside the mask's rectangle nothing shows.
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(4, 30));
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(40, 50));
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(100, 30));
    }
}

test "prepareMasks builds the mask pipelines at a frame boundary and refuses inside the compose window" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    try std.testing.expect(!rig.drawer.masks_ready);
    try std.testing.expect(rig.drawer.solid_array == null);

    gpu.Guard.compose_open = true;
    try std.testing.expectError(error.MasksPreparedWhileComposing, rig.drawer.prepareMasks());
    gpu.Guard.compose_open = false;
    try std.testing.expect(!rig.drawer.masks_ready);

    try rig.drawer.prepareMasks();
    try std.testing.expect(rig.drawer.masks_ready);
    const dummy = rig.drawer.solid_array.?;
    try rig.drawer.prepareMasks(); // idempotent: nothing is built twice
    try std.testing.expectEqual(dummy.handle, rig.drawer.solid_array.?.handle);

    // A masked frame after it renders as usual and builds nothing new.
    const mask_texture = try rig.alphaTexture(4, 1, .{ 255, 170, 85, 0 }, false);
    defer rig.drawer.releaseTexture(mask_texture);
    const entry: ui.draw.MaskEntry = .{
        .texture = 1,
        .edges = .{ .{ 8, 8, 88, 88 }, .{ 20, 20, 40, 40 } },
        .texels = .{ .{ 0, 0, 4, 4 }, .{ 0, 0, 1, 1 } },
    };
    try rig.draw(&.{solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 })}, &.{entry}, &.{}, mask_texture, null);
    try expectNear(255, rig.pixel(18, 30)[0], 6);
    try std.testing.expectEqual(dummy.handle, rig.drawer.solid_array.?.handle);
}

test "a nine-slice mask keeps its borders and stretches its middle" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    // 12 x 12 texels, border 4: opaque only in the middle 4 x 4.
    var alphas: [144]u8 = @splat(0);
    for (4..8) |y| for (4..8) |x| {
        alphas[y * 12 + x] = 255;
    };
    const mask_texture = try rig.alphaTexture(12, 12, alphas, false);
    defer rig.drawer.releaseTexture(mask_texture);
    // Drawn 100 x 100 with 16 px borders, so the opaque middle spans 16 to 84 on both axes.
    const entry: ui.draw.MaskEntry = .{
        .texture = 1,
        .edges = .{ .{ 10, 26, 94, 110 }, .{ 10, 26, 94, 110 } },
        .texels = .{ .{ 0, 4, 8, 12 }, .{ 0, 4, 8, 12 } },
    };
    try rig.draw(&.{solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 })}, &.{entry}, &.{}, mask_texture, null);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(14, 60)); // inside the left border band
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(60, 100)); // bottom band
    try expectNear(255, rig.pixel(60, 60)[0], 3);
    try expectNear(255, rig.pixel(35, 50)[0], 3); // the middle begins at 26, well past the 4 texel mark a plain sprite would have
    try expectNear(255, rig.pixel(80, 60)[0], 3);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(100, 60)); // right band
}

test "a rotated and scaled mask follows its affine, and invert flips what it keeps" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    // A 10 x 10 rectangle rotated a quarter turn and scaled by 2: dest (x, y) -> (100 - 2y, 50 + 2x), the device rectangle
    // x 80..100, y 50..70.
    var entry = rectMask(0, 0, 10, 10);
    entry.affine = .{ .xx = 0, .xy = -2, .yx = 2, .yy = 0, .dx = 100, .dy = 50 };
    try rig.draw(&.{solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 })}, &.{entry}, &.{}, null, null);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(90, 60));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(110, 60));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(90, 75));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(75, 60));
    entry.invert = true;
    try rig.draw(&.{solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 })}, &.{entry}, &.{}, null, null);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(90, 60));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(110, 60));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(90, 75));
}

test "two nested masks multiply" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    var outer = rectMask(10, 10, 80, 80);
    outer.alpha = 0.5;
    var inner = rectMask(50, 50, 60, 60);
    inner.alpha = 0.5;
    const commands = [_]ui.draw.Command{
        solidQuad(0, 0, mask_size, mask_size, .{ 1, 2 }),
        solidQuad(0, 0, 20, 20, .{ 1, 0 }),
    };
    try rig.draw(&commands, &.{ outer, inner }, &.{}, null, null);
    try expectNear(64, rig.pixel(70, 70)[0], 3); // both: 0.5 x 0.5
    // The second command lists only the outer mask: its own quad sits at 0..20, where outer covers 10..20 at one half.
    try expectNear(128, rig.pixel(15, 15)[0], 3);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(30, 70)); // inside outer, outside inner
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(100, 100)); // inside inner, outside outer
}

test "a moving mask changes its pose without re-emitting geometry, and a scroll slot moves a masked subtree" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    var entry = rectMask(0, 0, 30, 30);
    entry.slot = 1;
    // One masked quad in the same paint slot as its mask: the pair moves together, the mask is the window's edge.
    var quad = solidQuad(0, 0, 30, 30, .{ 1, 0 });
    quad.solid.paint_slot = 1;
    const commands = [_]ui.draw.Command{quad};
    var paints = [_]ui.draw.PaintEntry{ .{}, .{ .x = .{ 1, 0, 10, 1 }, .y = .{ 0, 1, 10, 0 } } };
    try rig.draw(&commands, &.{entry}, &paints, null, 1);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(20, 20));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(5, 5));
    // Same revision, so the drawer reuses the cached vertices; only the table entry's pose changed.
    paints[1] = .{ .x = .{ 1, 0, 60, 1 }, .y = .{ 0, 1, 50, 0 } };
    try rig.draw(&commands, &.{entry}, &paints, null, 1);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(70, 60));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(20, 20));
    // A mask on a slot of its own moves relative to content in another slot: the content's window slides over it.
    var window = rectMask(0, 0, 30, 30);
    window.slot = 2;
    var content = solidQuad(0, 0, mask_size, mask_size, .{ 1, 0 });
    content.solid.paint_slot = 1;
    paints = .{ .{}, .{} };
    const two = [_]ui.draw.PaintEntry{ .{}, .{}, .{ .x = .{ 1, 0, 40, 1 }, .y = .{ 0, 1, 40, 0 } } };
    try rig.draw(&.{content}, &.{window}, &two, null, 2);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(50, 50));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(20, 20));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(90, 90));
}

test "a mask scales sprite quads, nine-slices and glyphs alike" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    const half = rectMask(0, 0, 64, mask_size);
    // A textured quad and a nine-slice from the white texture: only the left half shows.
    const commands = [_]ui.draw.Command{
        .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = .{ .x = 0, .y = 0, .w = 128, .h = 40 }, .tint = mask_white, .mask = .{ 1, 0 } } },
        .{ .nine_slice = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = .{ .x = 0, .y = 50, .w = 128, .h = 30 }, .border = 0, .dst_border = 0, .tint = mask_white, .mask = .{ 1, 0 } } },
    };
    try rig.draw(&commands, &.{half}, &.{}, null, null);
    for ([_]usize{ 20, 65 }) |y| {
        try std.testing.expectEqual([3]u8{ 255, 255, 255 }, rig.pixel(30, y));
        try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(100, y));
    }
    // A glyph from the fake font (a solid 8 x 8 cell): same rule.
    var font: Font = .{};
    const engine = font.engine();
    const full: [64]u8 = @splat(255);
    const uploads = [_]api.Upload{.{ .atlas = Font.atlas_id, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full }};
    const glyph: ui.draw.Command = .{ .glyph = .{
        .atlas = Font.atlas_id,
        .mode = .bitmap,
        .src = Font.glyph_size,
        .dst = .{ .x = 56, .y = 90, .w = 16, .h = 16 },
        .tint = mask_white,
        .mask = .{ 1, 0 },
    } };
    var small = try gpu.Drawer.init(std.testing.allocator, rig.device, .{ .linear = true, .bitmap = .{ .width = 8, .height = 8, .layers = 1 } });
    defer small.deinit();
    const glyph_commands = [_]ui.draw.Command{glyph};
    _ = try small.render(rig.target, .{ .clear = mask_black, .text = .{ .engine = engine, .uploads = &uploads }, .layers = &.{.{ .ui = .{
        .commands = &glyph_commands,
        .mask_table = &.{half},
    } }} });
    try rig.target.readRgba(&rig.pixels);
    try expectNear(255, rig.pixel(60, 98)[0], 8); // left of the cut at x = 64
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, rig.pixel(68, 98));
}

test "a mask is a run break; equal masks merge; no mask leaves the digest alone" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    const tex = headless.texture(8, 8);
    const textures = [_]?gpu.Texture{tex};
    const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const quad = struct {
        fn make(x: f32, refs: ui.draw.MaskRefs) ui.draw.Command {
            return .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .dst = .{ .x = x, .y = 0, .w = 8, .h = 8 }, .tint = mask_white, .mask = refs } };
        }
    }.make;
    _ = src;
    const table = [_]ui.draw.MaskEntry{ rectMask(0, 0, 100, 100), rectMask(0, 0, 50, 50) };
    // Plain, masked, masked the same way, masked another way, plain again: four runs.
    const commands = [_]ui.draw.Command{ quad(0, .{ 0, 0 }), quad(9, .{ 1, 0 }), quad(18, .{ 1, 0 }), quad(27, .{ 2, 0 }), quad(36, .{ 0, 0 }) };
    const stats = try headless.prepare(64, 64, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .mask_table = &table, .textures = &textures } }} });
    try std.testing.expectEqual(@as(usize, 4), stats.draws);
    // A frame whose commands list no mask digests as it did before masks existed, whatever table rides along.
    const plain = [_]ui.draw.Command{ quad(0, .{ 0, 0 }), quad(9, .{ 0, 0 }) };
    _ = try headless.prepare(64, 64, .{ .layers = &.{.{ .ui = .{ .commands = &plain, .textures = &textures } }} });
    const without = headless.digest();
    _ = try headless.prepare(64, 64, .{ .layers = &.{.{ .ui = .{ .commands = &plain, .mask_table = &table, .textures = &textures } }} });
    try std.testing.expectEqual(without, headless.digest());
    // A bad reference is an error, not a stale read.
    try std.testing.expectError(error.BadMaskRef, headless.prepare(64, 64, .{ .layers = &.{.{ .ui = .{ .commands = &.{quad(0, .{ 3, 0 })}, .mask_table = &table, .textures = &textures } }} }));
}

test "warm masked frames allocate nothing, on either allocator, with a moving mask and a changing pose" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counts.allocator(), device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, mask_size, mask_size);
    defer target.deinit();
    const solid = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(solid);
    const shape = try drawer.loadRgba(&.{ 255, 255, 255, 255, 255, 255, 255, 90 }, 2, 1, 8);
    defer drawer.releaseTexture(shape);
    const textures = [_]?gpu.Texture{ solid, shape };
    var outer: ui.draw.MaskEntry = .{ .texture = 1, .edges = .{ .{ 8, 8, 100, 100 }, .{ 8, 8, 100, 100 } }, .texels = .{ .{ 0, 0, 2, 2 }, .{ 0, 0, 1, 1 } }, .slot = 1 };
    const inner = rectMask(20, 20, 60, 60);
    var quad = solidQuad(0, 0, mask_size, mask_size, .{ 1, 2 });
    quad.solid.paint_slot = 1;
    const commands = [_]ui.draw.Command{quad};
    var paints = [_]ui.draw.PaintEntry{ .{}, .{ .x = .{ 1, 0, 0, 1 }, .y = .{ 0, 1, 0, 0 } } };
    var revision: u64 = 1;
    // SDL's Vulkan backend grows each pooled command buffer's tracking arrays the first time that buffer records more than before,
    // and which buffers a frame lands on depends on fence timing: warm the pool so no frame below can be the first on one.
    try drawer.warm(.{ .target = target, .frame = .{ .clear = mask_black, .layers = &.{.{ .ui = .{
        .commands = &commands,
        .mask_table = &.{ outer, inner },
        .paint_table = &paints,
        .textures = &textures,
        .revision = revision,
    } }} } });
    var calls: usize = 0;
    var bytes: usize = 0;
    var zig_calls: usize = 0;
    for (0..24) |frame| {
        if (frame == 8) {
            try drawer.wait();
            calls = Memory.calls.load(.monotonic);
            bytes = Memory.bytes.load(.monotonic);
            zig_calls = counts.alloc_index + counts.resize_index;
        }
        // The mask node slides by whole pixels; every fourth frame the geometry itself is new.
        paints[1].x[2] = @floatFromInt(frame % 5);
        if (frame % 4 == 0) revision += 1;
        outer.alpha = if (frame % 2 == 0) 1 else 0.75;
        _ = try drawer.render(target, .{ .clear = mask_black, .layers = &.{.{ .ui = .{
            .commands = &commands,
            .mask_table = &.{ outer, inner },
            .paint_table = &paints,
            .textures = &textures,
            .revision = revision,
        } }} });
    }
    try drawer.wait();
    try std.testing.expectEqual(calls, Memory.calls.load(.monotonic));
    try std.testing.expectEqual(bytes, Memory.bytes.load(.monotonic));
    try std.testing.expectEqual(zig_calls, counts.alloc_index + counts.resize_index);
}

test "the flat frame form forwards ui_mask_table, and a masked command without its table is an error, not a stale read" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    const table = [_]ui.draw.MaskEntry{rectMask(0, 0, 32, 32)};
    const commands = [_]ui.draw.Command{solidQuad(0, 0, 16, 16, .{ 1, 0 })};
    const stats = try headless.prepare(64, 64, .{ .ui_commands = &commands, .ui_mask_table = &table });
    try std.testing.expectEqual(@as(usize, 1), stats.draws);
    try std.testing.expectError(error.BadMaskRef, headless.prepare(64, 64, .{ .ui_commands = &commands }));
}

// Materials on UI nodes (docs/host.md "Materials on UI nodes"): a quad command with `material` draws that material,
// under the command's paint pose and soft masks.

const mat_blob_px = blk: {
    // 8 x 8: an opaque 4 x 4 core in the middle with a soft rim, so a glow has an edge to follow.
    var px: [8 * 8 * 4]u8 = @splat(0);
    for (0..8) |y| for (0..8) |x| {
        const inside = x >= 2 and x < 6 and y >= 2 and y < 6;
        const rim = x >= 1 and x < 7 and y >= 1 and y < 7;
        const a: u8 = if (inside) 255 else if (rim) 90 else 0;
        px[(y * 8 + x) * 4 ..][0..4].* = .{ 255, 255, 255, a };
    };
    break :blk px;
};
const mat_orange: ui.draw.Color = .{ .r = 255, .g = 154, .b = 60, .a = 255 };
fn matQuad(material: u16, refs: ui.draw.MaskRefs, slot: u16) ui.draw.Command {
    return .{ .quad = .{
        .texture = 2,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = 40, .y = 40, .w = 16, .h = 16 },
        .tint = mask_white,
        .mask = refs,
        .paint_slot = slot,
        .material = material,
    } };
}

/// Rotates by `degrees` about the point (48, 48), the centre of `matQuad`'s sprite.
fn matPose(degrees: f32) ui.draw.PaintEntry {
    const r = degrees * std.math.pi / 180.0;
    const c = @cos(r);
    const s = @sin(r);
    return .{ .x = .{ c, -s, 48 - c * 48 + s * 48, 1 }, .y = .{ s, c, 48 - s * 48 - c * 48, 0 } };
}

const MatRig = struct {
    rig: MaskRig,
    blob: gpu.Texture,
    mask_texture: ?gpu.Texture = null,

    fn init(m: *MatRig) !void {
        try m.rig.init();
        errdefer m.rig.deinit();
        try m.rig.drawer.enableMaterials();
        m.blob = try m.rig.drawer.loadRgba(&mat_blob_px, 8, 8, 32);
        m.mask_texture = null;
    }

    fn deinit(m: *MatRig) void {
        if (m.mask_texture) |t| m.rig.drawer.releaseTexture(t);
        m.rig.drawer.releaseTexture(m.blob);
        m.rig.deinit();
    }

    /// Draws `commands` (texture 0 solid, 1 the mask texture if any, 2 the blob) and reads the frame into `out`.
    fn draw(m: *MatRig, commands: []const ui.draw.Command, masks: []const ui.draw.MaskEntry, paints: []const ui.draw.PaintEntry, materials: []const gpu.Material, out: *[mask_size * mask_size * 4]u8) !void {
        const textures = [_]?gpu.Texture{ m.rig.solid, m.mask_texture, m.blob };
        _ = try m.rig.drawer.render(m.rig.target, .{ .clear = mask_black, .layers = &.{.{ .ui = .{
            .commands = commands,
            .mask_table = masks,
            .paint_table = paints,
            .materials = materials,
            .textures = &textures,
        } }} });
        try m.rig.target.readRgba(out);
    }
};

/// Expects `masked` to be the unmasked frame scaled by `coverage(x, y)` (the clear colour is black), within `tolerance`.
fn expectScaled(name: []const u8, unmasked: []const u8, masked: []const u8, tolerance: i32, comptime coverage: fn (x: usize, y: usize) f32) !void {
    var bad: usize = 0;
    var first: [2]usize = .{ 0, 0 };
    for (0..mask_size) |y| for (0..mask_size) |x| {
        const k = coverage(x, y);
        for (0..3) |channel| {
            const expected: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(unmasked[(y * mask_size + x) * 4 + channel])) * k));
            if (@abs(expected - @as(i32, masked[(y * mask_size + x) * 4 + channel])) > tolerance) {
                if (bad == 0) first = .{ x, y };
                bad += 1;
            }
        }
    };
    if (bad != 0) std.debug.print("{s}: {d} channels differ, first at ({d}, {d})\n", .{ name, bad, first[0], first[1] });
    try std.testing.expectEqual(@as(usize, 0), bad);
}

fn halfRect(x: usize, y: usize) f32 {
    return if (x >= 48 and x < 100 and y >= 20 and y < 100) 0.5 else 0;
}

fn hardRect(x: usize, y: usize) f32 {
    return if (x >= 44 and x < 100 and y >= 20 and y < 52) 1 else 0;
}

fn lit(pixels: []const u8, x: usize, y: usize) bool {
    const p = pixels[(y * mask_size + x) * 4 ..][0..3];
    return p[0] != 0 or p[1] != 0 or p[2] != 0;
}

fn maxDifference(a: []const u8, b: []const u8) i32 {
    var most: i32 = 0;
    for (0..mask_size * mask_size) |i| for (0..3) |channel| {
        most = @max(most, @as(i32, @intCast(@abs(@as(i32, a[i * 4 + channel]) - @as(i32, b[i * 4 + channel])))));
    };
    return most;
}

test "a glow on a UI node is clipped and faded by a soft mask and a hard mask, upright and rotated" {
    var m: MatRig = undefined;
    try m.init();
    defer m.deinit();
    const materials = [_]gpu.Material{gpu.Material.glow(mat_orange, 1, 3, 1)};
    const paints = [_]ui.draw.PaintEntry{ .{}, matPose(30) };
    var unmasked: [mask_size * mask_size * 4]u8 = undefined;
    var masked: [mask_size * mask_size * 4]u8 = undefined;

    // A rectangle mask at one half alpha keeps the right half of the node, faded; the left half and the glow beside it go.
    var half = rectMask(48, 20, 52, 80);
    half.alpha = 0.5;
    for ([_]u16{ 0, 1 }) |slot| {
        try m.draw(&.{matQuad(1, .{ 0, 0 }, slot)}, &.{}, &paints, &materials, &unmasked);
        try m.draw(&.{matQuad(1, .{ 1, 0 }, slot)}, &.{half}, &paints, &materials, &masked);
        try expectScaled(if (slot == 0) "glow, half mask" else "glow, rotated, half mask", &unmasked, &masked, 2, halfRect);
    }
    // The glow really is there: beside the sprite's body, outside its own rectangle, and the mask takes the left part away.
    try m.draw(&.{matQuad(1, .{ 0, 0 }, 0)}, &.{}, &paints, &materials, &unmasked);
    try std.testing.expect(lit(&unmasked, 38, 48));
    try std.testing.expect(lit(&unmasked, 58, 48));
    try m.draw(&.{matQuad(1, .{ 1, 0 }, 0)}, &.{half}, &paints, &materials, &masked);
    try std.testing.expect(!lit(&masked, 38, 48));
    try std.testing.expect(lit(&masked, 58, 48));

    // A hard mask (alpha 1) is a clip: inside it the pixels are the unmasked ones, outside nothing, rotated too.
    const hard = rectMask(44, 20, 56, 32);
    for ([_]u16{ 0, 1 }) |slot| {
        try m.draw(&.{matQuad(1, .{ 0, 0 }, slot)}, &.{}, &paints, &materials, &unmasked);
        try m.draw(&.{matQuad(1, .{ 1, 0 }, slot)}, &.{hard}, &paints, &materials, &masked);
        try expectScaled(if (slot == 0) "glow, hard mask" else "glow, rotated, hard mask", &unmasked, &masked, 1, hardRect);
    }
}

test "a UI node's material under a soft mask texture matches the plain sprite, on a 2D and an array mask" {
    var m: MatRig = undefined;
    try m.init();
    defer m.deinit();
    // The tint material multiplies by white: the sprite itself, through the material shader.
    const materials = [_]gpu.Material{ gpu.Material.tint(mask_white, .multiply), gpu.Material.glow(mat_orange, 1, 3, 1) };
    const paints = [_]ui.draw.PaintEntry{ .{}, matPose(30) };
    var plain: [mask_size * mask_size * 4]u8 = undefined;
    var shaded: [mask_size * mask_size * 4]u8 = undefined;
    var unmasked: [mask_size * mask_size * 4]u8 = undefined;
    // Four texels across 64 px (16 each): alpha 1, 2/3, 1/3 and 0 at the texel centres 40, 56, 72 and 88.
    const entry: ui.draw.MaskEntry = .{
        .texture = 1,
        .edges = .{ .{ 32, 32, 96, 96 }, .{ 24, 24, 72, 72 } },
        .texels = .{ .{ 0, 0, 4, 4 }, .{ 0, 0, 1, 1 } },
    };
    for ([_]bool{ false, true }) |array| {
        if (m.mask_texture) |t| m.rig.drawer.releaseTexture(t);
        m.mask_texture = try m.rig.alphaTexture(4, 1, .{ 255, 170, 85, 0 }, array);
        for ([_]u16{ 0, 1 }) |slot| {
            try m.draw(&.{matQuad(0, .{ 1, 0 }, slot)}, &.{entry}, &paints, &.{}, &plain);
            try m.draw(&.{matQuad(1, .{ 1, 0 }, slot)}, &.{entry}, &paints, &materials, &shaded);
            try std.testing.expect(maxDifference(&plain, &shaded) <= 3);
            // And it is the soft mask: a lit pixel of the plain sprite is dimmer toward the right.
            try std.testing.expect(lit(&plain, 46, 48));
        }
        // The glow under the same mask: the unmasked frame, scaled by the mask's alpha at the texel centres.
        try m.draw(&.{matQuad(2, .{ 0, 0 }, 0)}, &.{}, &paints, &materials, &unmasked);
        try m.draw(&.{matQuad(2, .{ 1, 0 }, 0)}, &.{entry}, &paints, &materials, &shaded);
        for ([_]struct { x: usize, k: f32 }{ .{ .x = 40, .k = 1 }, .{ .x = 56, .k = 170.0 / 255.0 }, .{ .x = 72, .k = 85.0 / 255.0 }, .{ .x = 88, .k = 0 } }) |at| {
            for ([_]usize{ 44, 48, 52 }) |y| {
                for (0..3) |channel| {
                    const want = @as(f32, @floatFromInt(unmasked[(y * mask_size + at.x) * 4 + channel])) * at.k;
                    try std.testing.expect(@abs(want - @as(f32, @floatFromInt(shaded[(y * mask_size + at.x) * 4 + channel]))) <= 7);
                }
            }
        }
    }
}

test "the masked material pipelines are built at the first masked frame with a material table, not with the masks" {
    var m: MatRig = undefined;
    try m.init();
    defer m.deinit();
    const keep = [_]ui.draw.MaskEntry{rectMask(0, 0, 100, 100)};
    var px: [mask_size * mask_size * 4]u8 = undefined;
    // Masks without a material table: the soft-mask pipelines, no material variants.
    try m.draw(&.{matQuad(0, .{ 1, 0 }, 0)}, &keep, &.{}, &.{}, &px);
    try std.testing.expect(m.rig.drawer.masks_ready);
    try std.testing.expect(!m.rig.drawer.mask_materials_ready);
    // A table without a mask builds none either.
    const materials = [_]gpu.Material{gpu.Material.glow(mat_orange, 1, 3, 1)};
    try m.draw(&.{matQuad(1, .{ 0, 0 }, 0)}, &.{}, &.{}, &materials, &px);
    try std.testing.expect(!m.rig.drawer.mask_materials_ready);
    // Both together build them, for the material registered before and the one registered after.
    try m.draw(&.{matQuad(1, .{ 1, 0 }, 0)}, &keep, &.{}, &materials, &px);
    try std.testing.expect(m.rig.drawer.mask_materials_ready);
    try std.testing.expect(m.rig.drawer.pipelines.masked_materials);
    try m.rig.drawer.prepareMaskedMaterials(); // idempotent
    gpu.Guard.compose_open = true;
    try std.testing.expectError(error.MasksPreparedWhileComposing, m.rig.drawer.prepareMaskedMaterials());
    gpu.Guard.compose_open = false;
}

test "a custom material is masked without a change to its source, and a shader without the variants is refused under a mask" {
    var m: MatRig = undefined;
    try m.init();
    defer m.deinit();
    const checker = try m.rig.drawer.registerMaterial(.{
        .name = "checker",
        .fragment = host.shaders.checker,
        .fragment_array = host.shaders.checker_array,
        .fragment_straight = host.shaders.checker_straight,
        .fragment_straight_array = host.shaders.checker_straight_array,
        .fragment_masked_straight = host.shaders.checker_masked_straight,
        .fragment_masked_straight_array = host.shaders.checker_masked_straight_array,
        .abi = gpu.material_abi,
        .samplers = 1,
    });
    const old = try m.rig.drawer.registerMaterial(.{
        .name = "checker-old",
        .fragment = host.shaders.checker,
        .fragment_array = host.shaders.checker_array,
        .fragment_straight = host.shaders.checker_straight,
        .fragment_straight_array = host.shaders.checker_straight_array,
        .abi = gpu.material_abi,
        .samplers = 1,
    });
    const params: CheckerParams = .{ .a = .{ 1, 0, 0, 1 }, .b = .{ 0, 0, 1, 1 }, .cell = .{ 2, 0, 0, 0 } };
    const materials = [_]gpu.Material{ gpu.Material.custom(checker, params, 0, null), gpu.Material.custom(old, params, 0, null) };
    const paints = [_]ui.draw.PaintEntry{ .{}, matPose(30) };
    var unmasked: [mask_size * mask_size * 4]u8 = undefined;
    var masked: [mask_size * mask_size * 4]u8 = undefined;
    var half = rectMask(48, 20, 52, 80);
    half.alpha = 0.5;
    for ([_]u16{ 0, 1 }) |slot| {
        try m.draw(&.{matQuad(1, .{ 0, 0 }, slot)}, &.{}, &paints, &materials, &unmasked);
        try m.draw(&.{matQuad(1, .{ 1, 0 }, slot)}, &.{half}, &paints, &materials, &masked);
        try expectScaled(if (slot == 0) "checker, half mask" else "checker, rotated, half mask", &unmasked, &masked, 2, halfRect);
    }
    // Without a mask the old shader draws; under one it is refused, not drawn unmasked.
    try m.draw(&.{matQuad(2, .{ 0, 0 }, 0)}, &.{}, &paints, &materials, &unmasked);
    try std.testing.expect(lit(&unmasked, 48, 48));
    try std.testing.expectError(error.UnmaskableMaterial, m.draw(&.{matQuad(2, .{ 1, 0 }, 0)}, &.{half}, &paints, &materials, &masked));
    try std.testing.expectError(error.BadMaterialRef, m.draw(&.{matQuad(3, .{ 0, 0 }, 0)}, &.{}, &paints, &materials, &masked));
}

const SheenParams = extern struct { tint: [4]f32 = .{ 1, 1, 1, 1 }, phase: f32 = 0.5, width: f32 = 0.15, slant: f32 = 0.25 };

fn registerSheen(drawer: *gpu.Drawer) !gpu.MaterialId {
    return drawer.registerMaterial(.{
        .name = "sheen",
        .fragment = host.shaders.sheen,
        .fragment_array = host.shaders.sheen_array,
        .fragment_straight = host.shaders.sheen_straight,
        .fragment_straight_array = host.shaders.sheen_straight_array,
        .fragment_masked_straight = host.shaders.sheen_masked_straight,
        .fragment_masked_straight_array = host.shaders.sheen_masked_straight_array,
        .fragment_glyph = host.shaders.sheen_glyph,
        .fragment_glyph_masked = host.shaders.sheen_glyph_masked,
        .abi = gpu.material_abi,
        .samplers = 1,
    });
}

const sheen_node: ui.draw.Rect = .{ .x = 16, .y = 32, .w = 96, .h = 40 };
const sheen_gray: ui.draw.Color = .{ .r = 110, .g = 110, .b = 110, .a = 255 };

/// The pixels where `got` is lit match `want` within `tolerance`; returns how many were lit.
fn expectLitMatch(name: []const u8, want: []const u8, got: []const u8, tolerance: i32) !usize {
    var count: usize = 0;
    var bad: usize = 0;
    for (0..mask_size) |y| for (0..mask_size) |x| {
        if (!lit(got, x, y)) continue;
        count += 1;
        for (0..3) |c| {
            const i = (y * mask_size + x) * 4 + c;
            if (@abs(@as(i32, want[i]) - @as(i32, got[i])) > tolerance) bad += 1;
        }
    };
    if (bad != 0) std.debug.print("{s}: {d} channels differ\n", .{ name, bad });
    try std.testing.expectEqual(@as(usize, 0), bad);
    return count;
}

test "a material sees the whole node on a nine-slice, a tiled strip and a fill: a sheen crosses them as on one sprite" {
    var m: MatRig = undefined;
    try m.init();
    defer m.deinit();
    const sheen = try registerSheen(&m.rig.drawer);
    const materials = [_]gpu.Material{gpu.Material.custom(sheen, SheenParams{}, 0, null)};
    // Texture 1 (the mask texture slot, unused as a mask here) is a 4 x 4 white image for the nine-slice and the tile.
    m.mask_texture = try m.rig.drawer.loadRgba(&(@as([64]u8, @splat(255))), 4, 4, 16);
    var plain: [mask_size * mask_size * 4]u8 = undefined;
    var got: [mask_size * mask_size * 4]u8 = undefined;
    try m.draw(&.{.{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = sheen_node, .tint = sheen_gray, .material = 1 } }}, &.{}, &.{}, &materials, &plain);
    // One band: bright in the middle of the node, the plain grey at its ends.
    try std.testing.expect(plain[(52 * mask_size + 64) * 4] > 200);
    try std.testing.expectEqual(@as(u8, 110), plain[(52 * mask_size + 20) * 4]);
    try std.testing.expectEqual(@as(u8, 110), plain[(52 * mask_size + 108) * 4]);

    try m.draw(&.{.{ .nine_slice = .{ .texture = 1, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .dst = sheen_node, .border = 1, .dst_border = 10, .tint = sheen_gray, .material = 1 } }}, &.{}, &.{}, &materials, &got);
    try std.testing.expect(maxDifference(&plain, &got) <= 2);
    try m.draw(&.{.{ .quad = .{ .texture = 1, .src = .{ .x = 0, .y = 0, .w = 13, .h = 5 }, .dst = sheen_node, .tint = sheen_gray, .tiled = true, .material = 1 } }}, &.{}, &.{}, &materials, &got);
    try std.testing.expect(maxDifference(&plain, &got) <= 2);
    var filled: ui.draw.Command = .{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = sheen_node, .tint = sheen_gray, .fill = .{ .amount = 0.6 }, .material = 1 } };
    try m.draw(&.{filled}, &.{}, &.{}, &materials, &got);
    const shown = try expectLitMatch("radial fill", &plain, &got, 2);
    try std.testing.expect(shown > 96 * 40 / 2 and shown < 96 * 40 * 7 / 10);
    filled.quad.fill = .{ .amount = 0.5, .kind = .from_start };
    try m.draw(&.{filled}, &.{}, &.{}, &materials, &got);
    _ = try expectLitMatch("bar fill", &plain, &got, 2);
    // A nine-slice fill keeps the node as its region too.
    try m.draw(&.{.{ .nine_slice = .{ .texture = 1, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .dst = sheen_node, .border = 1, .dst_border = 10, .tint = sheen_gray, .fill = .{ .amount = 0.7, .kind = .from_start }, .material = 1 } }}, &.{}, &.{}, &materials, &got);
    _ = try expectLitMatch("nine-slice fill", &plain, &got, 2);
}

test "a text's material draws every glyph with the text node as its region, and a shader without glyph variants draws it plain" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, rig.device, .{ .linear = true, .bitmap = .{ .width = 8, .height = 8, .layers = 1 } });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const sheen = try registerSheen(&drawer);
    const old = try drawer.registerMaterial(.{ .name = "sheen-old", .fragment = host.shaders.sheen, .fragment_array = host.shaders.sheen_array, .fragment_straight = host.shaders.sheen_straight, .fragment_straight_array = host.shaders.sheen_straight_array, .abi = gpu.material_abi, .samplers = 1 });
    const materials = [_]gpu.Material{ gpu.Material.custom(sheen, SheenParams{}, 0, null), gpu.Material.custom(old, SheenParams{}, 0, null) };
    var font: Font = .{};
    const full: [64]u8 = @splat(255);
    const uploads = [_]api.Upload{.{ .atlas = Font.atlas_id, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &full }};
    const textures = [_]?gpu.Texture{rig.solid};
    const Draw = struct {
        fn frame(d: *gpu.Drawer, r: *MaskRig, f: *Font, up: []const api.Upload, commands: []const ui.draw.Command, table: []const gpu.Material, tex: []const ?gpu.Texture, out: *[mask_size * mask_size * 4]u8) !void {
            _ = try d.render(r.target, .{ .clear = mask_black, .text = .{ .engine = f.engine(), .uploads = up }, .layers = &.{.{ .ui = .{ .commands = commands, .materials = table, .textures = tex } }} });
            try r.target.readRgba(out);
        }
    };
    var plain: [mask_size * mask_size * 4]u8 = undefined;
    var got: [mask_size * mask_size * 4]u8 = undefined;
    try Draw.frame(&drawer, &rig, &font, &uploads, &.{.{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = sheen_node, .tint = sheen_gray, .material = 1 } }}, &materials, &textures, &plain);
    // Two solid glyphs that tile the node: the band runs across both as across the sprite.
    const left: ui.draw.Glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = .{ .x = 16, .y = 32, .w = 48, .h = 40 }, .tint = sheen_gray, .material = 1, .node = sheen_node };
    var right = left;
    right.dst.x = 64;
    try Draw.frame(&drawer, &rig, &font, &uploads, &.{ .{ .glyph = left }, .{ .glyph = right } }, &materials, &textures, &got);
    try std.testing.expect(maxDifference(&plain, &got) <= 2);
    try std.testing.expect(drawer.material_glyphs_ready);
    // A shader compiled before the glyph variants: the text draws plain, logged once.
    var plain_left = left;
    plain_left.material = 2;
    try Draw.frame(&drawer, &rig, &font, &uploads, &.{.{ .glyph = plain_left }}, &materials, &textures, &got);
    try std.testing.expect(drawer.logged_glyph_material);
    try std.testing.expectEqual(@as(u8, 110), got[(52 * mask_size + 40) * 4]);
}

test "a text material shader that gains its glyph variants in a live reload draws text with them, masked or not" {
    if (comptime !host.shader_reload.enabled) return error.SkipZigTest;
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, rig.device, .{ .linear = true, .bitmap = .{ .width = 8, .height = 8, .layers = 1 } });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const full: gpu.MaterialDesc = .{
        .name = "sheen",
        .fragment = host.shaders.sheen,
        .fragment_array = host.shaders.sheen_array,
        .fragment_straight = host.shaders.sheen_straight,
        .fragment_straight_array = host.shaders.sheen_straight_array,
        .fragment_masked_straight = host.shaders.sheen_masked_straight,
        .fragment_masked_straight_array = host.shaders.sheen_masked_straight_array,
        .fragment_glyph = host.shaders.sheen_glyph,
        .fragment_glyph_masked = host.shaders.sheen_glyph_masked,
        .abi = gpu.material_abi,
        .samplers = 1,
    };
    var old = full;
    old.fragment_glyph = null;
    old.fragment_glyph_masked = null;
    const sheen = try drawer.registerMaterial(old);
    const materials = [_]gpu.Material{gpu.Material.custom(sheen, SheenParams{}, 0, null)};
    var font: Font = .{};
    const coverage: [64]u8 = @splat(255);
    const uploads = [_]api.Upload{.{ .atlas = Font.atlas_id, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &coverage }};
    const textures = [_]?gpu.Texture{rig.solid};
    const everything = [_]ui.draw.MaskEntry{rectMask(0, 0, mask_size, mask_size)};
    const Draw = struct {
        fn frame(d: *gpu.Drawer, r: *MaskRig, f: *Font, up: []const api.Upload, commands: []const ui.draw.Command, masks: []const ui.draw.MaskEntry, table: []const gpu.Material, tex: []const ?gpu.Texture, out: *[mask_size * mask_size * 4]u8) !void {
            _ = try d.render(r.target, .{ .clear = mask_black, .text = .{ .engine = f.engine(), .uploads = up }, .layers = &.{.{ .ui = .{ .commands = commands, .mask_table = masks, .materials = table, .textures = tex } }} });
            try r.target.readRgba(out);
        }
    };
    var plain: [mask_size * mask_size * 4]u8 = undefined;
    var got: [mask_size * mask_size * 4]u8 = undefined;
    try Draw.frame(&drawer, &rig, &font, &uploads, &.{.{ .quad = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .dst = sheen_node, .tint = sheen_gray, .material = 1 } }}, &.{}, &materials, &textures, &plain);
    const glyph: ui.draw.Command = .{ .glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = sheen_node, .tint = sheen_gray, .material = 1, .node = sheen_node } };
    var masked = glyph;
    masked.glyph.mask = .{ 1, 0 };
    // Before the reload the text pipelines exist but the shader has none: the text draws plain, masked or not.
    try Draw.frame(&drawer, &rig, &font, &uploads, &.{glyph}, &.{}, &materials, &textures, &got);
    try std.testing.expect(drawer.material_glyphs_ready);
    try std.testing.expectEqual(@as(u8, 110), got[(52 * mask_size + 64) * 4]);
    try Draw.frame(&drawer, &rig, &font, &.{}, &.{masked}, &everything, &materials, &textures, &got);
    try std.testing.expectEqual(@as(u8, 110), got[(52 * mask_size + 64) * 4]);
    // The reload brings the variants, and the reloaded slot gets its text pipelines: the sheen shows on the text.
    try drawer.reloadMaterial(sheen, full);
    try std.testing.expect(drawer.pipelines.materials[1].glyph[0] != null and drawer.pipelines.materials[1].glyph[1] != null);
    try Draw.frame(&drawer, &rig, &font, &.{}, &.{glyph}, &.{}, &materials, &textures, &got);
    try std.testing.expect(maxDifference(&plain, &got) <= 2);
    try Draw.frame(&drawer, &rig, &font, &.{}, &.{masked}, &everything, &materials, &textures, &got);
    try std.testing.expect(maxDifference(&plain, &got) <= 2);
}

test "a glowing glyph reads only its own atlas cell: a neighbour in the atlas gives no stray halo" {
    var rig: MaskRig = undefined;
    try rig.init();
    defer rig.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, rig.device, .{ .linear = true, .bitmap = .{ .width = 16, .height = 8, .layers = 1 } });
    defer drawer.deinit();
    try drawer.enableMaterials();
    // A 16 x 8 page: the glyph drawn is the empty left cell, its neighbour on the right is solid.
    var page: [16 * 8]u8 = @splat(0);
    for (0..8) |y| @memset(page[y * 16 + 8 ..][0..8], 255);
    var font: Font = .{ .atlas_width = 16 };
    const uploads = [_]api.Upload{.{ .atlas = Font.atlas_id, .x = 0, .y = 0, .w = 16, .h = 8, .pixels = &page }};
    const materials = [_]gpu.Material{gpu.Material.glow(mat_orange, 2, 4, 1)};
    // The text node is three glyphs wide, so its region covers the neighbour's texels: only the glyph's cell keeps them out.
    const empty: ui.draw.Glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = .{ .x = 16, .y = 32, .w = 32, .h = 32 }, .tint = mask_white, .material = 1, .node = .{ .x = 16, .y = 32, .w = 96, .h = 32 } };
    _ = try drawer.render(rig.target, .{ .clear = mask_black, .text = .{ .engine = font.engine(), .uploads = &uploads }, .layers = &.{.{ .ui = .{ .commands = &.{.{ .glyph = empty }}, .materials = &materials } }} });
    try rig.target.readRgba(&rig.pixels);
    for (0..mask_size) |y| for (0..mask_size) |x| {
        if (lit(&rig.pixels, x, y)) {
            std.debug.print("stray halo at ({d}, {d})\n", .{ x, y });
            return error.TestUnexpectedResult;
        }
    };
    // The solid neighbour itself glows where it is drawn.
    var solid = empty;
    solid.src.x = 8;
    _ = try drawer.render(rig.target, .{ .clear = mask_black, .layers = &.{.{ .ui = .{ .commands = &.{.{ .glyph = solid }}, .materials = &materials } }} });
    try rig.target.readRgba(&rig.pixels);
    try std.testing.expect(lit(&rig.pixels, 32, 48));
}

test "a UI layer with more distinct materials than a frame holds draws the rest plain instead of failing" {
    const count = gpu.max_frame_materials + 44;
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 2 * count });
    defer headless.deinit();
    try headless.inner.enableMaterials();
    const tex = headless.texture(8, 8);
    const textures = [_]?gpu.Texture{ tex, tex, tex };
    var commands: [count]ui.draw.Command = undefined;
    var materials: [count]gpu.Material = undefined;
    for (&commands, &materials, 0..) |*c, *m, i| {
        c.* = matQuad(@intCast(i + 1), .{ 0, 0 }, 0);
        m.* = .grayscale(@as(f32, @floatFromInt(i)) / count);
    }
    const stats = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .materials = &materials, .textures = &textures } }} });
    // The table holds 255 materials, each starting a run; the 45 past them share one run of the plain sprite.
    try std.testing.expectEqual(@as(usize, gpu.max_frame_materials), stats.draws);
    try std.testing.expect(headless.inner.material_overflow_logged);
    // The warning stays logged while every frame overflows, and is armed again after a frame that fits.
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .materials = &materials, .textures = &textures } }} });
    try std.testing.expect(headless.inner.material_overflow_logged and headless.inner.material_overflow_frame);
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = commands[0..1], .materials = &materials, .textures = &textures } }} });
    try std.testing.expect(headless.inner.material_overflow_logged and !headless.inner.material_overflow_frame);
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = commands[0..1], .materials = &materials, .textures = &textures } }} });
    try std.testing.expect(!headless.inner.material_overflow_logged);
}

test "a UI material layer leaves other frames alone: same digest with an unused table, and warm frames allocate nothing" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.inner.enableMaterials();
    const tex = headless.texture(8, 8);
    const textures = [_]?gpu.Texture{ tex, tex, tex };
    const table = [_]ui.draw.MaskEntry{rectMask(0, 0, 100, 100)};
    const commands = [_]ui.draw.Command{ matQuad(0, .{ 1, 0 }, 0), matQuad(0, .{ 0, 0 }, 0) };
    const materials = [_]gpu.Material{gpu.Material.glow(mat_orange, 1, 3, 1)};
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .mask_table = &table, .textures = &textures } }} });
    const without = headless.digest();
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .mask_table = &table, .materials = &materials, .textures = &textures } }} });
    try std.testing.expectEqual(without, headless.digest());
    // A node with the material is a run of its own with the material in the digest.
    const glowing = [_]ui.draw.Command{ matQuad(0, .{ 1, 0 }, 0), matQuad(1, .{ 1, 0 }, 0), matQuad(0, .{ 1, 0 }, 0) };
    const stats = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &glowing, .mask_table = &table, .materials = &materials, .textures = &textures } }} });
    try std.testing.expectEqual(@as(usize, 3), stats.draws);
    try std.testing.expect(headless.digest() != without);
}

test "patching the cached first layer with a material slot and no table is an error, not a crash" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.inner.enableMaterials();
    const tex = headless.texture(8, 8);
    const textures = [_]?gpu.Texture{ tex, tex, tex };
    var commands = [_]ui.draw.Command{ matQuad(0, .{ 0, 0 }, 0), matQuad(0, .{ 0, 0 }, 0) };
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .revision = 1 } }} });
    commands[1] = matQuad(1, .{ 0, 0 }, 0);
    try std.testing.expectError(error.BadMaterialRef, headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .revision = 2, .patched = .{ .begin = 1, .end = 2 } } }} }));
    // A default-material slot in the table is the plain sprite, also in a patch.
    const table = [_]gpu.Material{.default};
    _ = try headless.prepare(128, 128, .{ .layers = &.{.{ .ui = .{ .commands = &commands, .materials = &table, .textures = &textures, .revision = 3 } }} });
}

test "warm frames with a material under moving masks allocate nothing, on either allocator" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counts.allocator(), device, .{ .linear = true });
    defer drawer.deinit();
    try drawer.enableMaterials();
    var target = try gpu.Offscreen.init(device, mask_size, mask_size);
    defer target.deinit();
    const solid = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(solid);
    const shape = try drawer.loadRgba(&.{ 255, 255, 255, 255, 255, 255, 255, 90 }, 2, 1, 8);
    defer drawer.releaseTexture(shape);
    const blob = try drawer.loadRgba(&mat_blob_px, 8, 8, 32);
    defer drawer.releaseTexture(blob);
    const textures = [_]?gpu.Texture{ solid, shape, blob };
    var outer: ui.draw.MaskEntry = .{ .texture = 1, .edges = .{ .{ 8, 8, 100, 100 }, .{ 8, 8, 100, 100 } }, .texels = .{ .{ 0, 0, 2, 2 }, .{ 0, 0, 1, 1 } }, .slot = 1 };
    const inner = rectMask(20, 20, 60, 60);
    const commands = [_]ui.draw.Command{ matQuad(1, .{ 1, 2 }, 1), matQuad(2, .{ 1, 0 }, 0), matQuad(0, .{ 1, 0 }, 1) };
    var materials = [_]gpu.Material{ gpu.Material.glow(mat_orange, 1, 3, 1), gpu.Material.tint(mask_white, .multiply) };
    var paints = [_]ui.draw.PaintEntry{ .{}, matPose(0) };
    // Warm the command buffer pool (see the masked test above): SDL grows a pooled buffer's tracking arrays on its first big frame.
    try drawer.warm(.{ .target = target, .frame = .{ .clear = mask_black, .layers = &.{.{ .ui = .{
        .commands = &commands,
        .mask_table = &.{ outer, inner },
        .paint_table = &paints,
        .materials = &materials,
        .textures = &textures,
        .revision = 1,
    } }} } });
    var calls: usize = 0;
    var bytes: usize = 0;
    var zig_calls: usize = 0;
    for (0..24) |frame| {
        if (frame == 8) {
            try drawer.wait();
            calls = Memory.calls.load(.monotonic);
            bytes = Memory.bytes.load(.monotonic);
            zig_calls = counts.alloc_index + counts.resize_index;
        }
        paints[1] = matPose(@floatFromInt(frame * 7));
        outer.alpha = if (frame % 2 == 0) 1 else 0.75;
        materials[0] = gpu.Material.glow(mat_orange, 1, 3, @as(f32, @floatFromInt(frame % 4)) / 4);
        _ = try drawer.render(target, .{ .clear = mask_black, .layers = &.{.{ .ui = .{
            .commands = &commands,
            .mask_table = &.{ outer, inner },
            .paint_table = &paints,
            .materials = &materials,
            .textures = &textures,
        } }} });
    }
    try drawer.wait();
    try std.testing.expectEqual(calls, Memory.calls.load(.monotonic));
    try std.testing.expectEqual(bytes, Memory.bytes.load(.monotonic));
    try std.testing.expectEqual(zig_calls, counts.alloc_index + counts.resize_index);
}

// UI particle runs (docs/host.md "UI particles"): a `.particles` command draws its node's instances at its place in draw
// order, under the clip, the soft masks and the paint pose of the command.

const up_size = 96;
const up_pixels = up_size * up_size * 4;
const up_red: ui.draw.Color = .{ .r = 255, .g = 0, .b = 0, .a = 255 };

const UiParticleRig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    sheet: gpu.SpriteSheet,

    fn init(rig: *UiParticleRig) !void {
        rig.device = try materialDevice();
        errdefer sdl.SDL_Quit();
        errdefer rig.device.deinit();
        rig.drawer = try gpu.Drawer.init(std.testing.allocator, rig.device, .{});
        errdefer rig.drawer.deinit();
        const fixture: SheetFixture = .{};
        rig.sheet = try rig.drawer.loadSpriteSheet(fixture, &SheetFixture.pngs, .{});
        errdefer rig.drawer.releaseSpriteSheet(rig.sheet);
        rig.target = try gpu.Offscreen.init(rig.device, up_size, up_size);
    }

    fn deinit(rig: *UiParticleRig) void {
        rig.target.deinit();
        rig.drawer.releaseSpriteSheet(rig.sheet);
        rig.drawer.deinit();
        rig.device.deinit();
        sdl.SDL_Quit();
    }

    /// One 48 x 64 sprite (region 4, pivot at the bottom centre) at the node's centre, `scale` times its size.
    fn lists(rig: *const UiParticleRig, storage: *[1]gpu.UiParticles, scale: f32, blend: gpu.Blend) []const gpu.UiParticles {
        const one = [1]gpu.ParticleInstance{.{ .x = 0, .y = 0, .scale = scale, .region = 4 }};
        // The instance is copied into static storage: the list outlives this call.
        const keep = struct {
            var instances: [1]gpu.ParticleInstance = undefined;
        };
        keep.instances = one;
        storage[0] = .{ .node = 7, .sheet = rig.sheet, .blend = blend, .filter = .point, .instances = &keep.instances };
        return storage;
    }

    const Out = struct { pixels: [up_pixels]u8 = undefined, draws: usize = 0 };

    fn draw(rig: *UiParticleRig, out: *Out, commands: []const ui.draw.Command, lists_: ?[]const gpu.UiParticles, masks: []const ui.draw.MaskEntry, paints: []const ui.draw.PaintEntry) !void {
        const stats = try rig.drawer.render(rig.target, .{ .clear = particle_clear, .layers = &.{.{ .ui = .{
            .commands = commands,
            .mask_table = masks,
            .paint_table = paints,
            .particles = lists_,
        } }} });
        out.draws = stats.draws;
        try rig.target.readRgba(&out.pixels);
    }
};

fn upAt(pixels: *const [up_pixels]u8, x: usize, y: usize) [4]u8 {
    return pixels[(y * up_size + x) * 4 ..][0..4].*;
}

fn upIsClear(p: [4]u8) bool {
    return std.mem.eql(u8, &p, &.{ particle_clear.r, particle_clear.g, particle_clear.b, particle_clear.a });
}

/// Pixels inside `x0..x1` x `y0..y1` that differ from the clear colour.
fn upCovered(pixels: *const [up_pixels]u8, x0: usize, y0: usize, x1: usize, y1: usize) usize {
    var n: usize = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        if (!upIsClear(upAt(pixels, x, y))) n += 1;
    };
    return n;
}

fn upParticles(affine: ui.draw.Affine, slot: u16, refs: ui.draw.MaskRefs) ui.draw.Command {
    return .{ .particles = .{ .node = 7, .affine = affine, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .paint_slot = slot, .mask = refs } };
}

/// The node's centre at (48, 80): the sprite fills 24..72 x 16..80.
const up_pose: ui.draw.Affine = .{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 48, .dy = 80 };

fn upExpectSame(a: *const [up_pixels]u8, b: *const [up_pixels]u8, delta: u8, label: []const u8) !void {
    var bad: usize = 0;
    for (a, b) |x, y| {
        if ((if (x > y) x - y else y - x) > delta) bad += 1;
    }
    if (bad != 0) {
        std.debug.print("ui particle pixels differ ({s}): {d} bytes over {d}\n", .{ label, bad, delta });
        return error.PixelMismatch;
    }
}

test "UI particles draw at their place in draw order, and break runs like any other command" {
    var rig: UiParticleRig = undefined;
    try rig.init();
    defer rig.deinit();
    var storage: [1]gpu.UiParticles = undefined;
    const lists = rig.lists(&storage, 1, .premultiplied_alpha);
    const cover = solidQuadColor(24, 16, 48, 64, up_red);
    var alone: UiParticleRig.Out = .{};
    try rig.draw(&alone, &.{upParticles(up_pose, 0, ui.draw.no_masks)}, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 1), alone.draws);
    // The sprite must be there at all (a blank frame would pass every comparison below).
    try std.testing.expect(upCovered(&alone.pixels, 24, 16, 72, 80) > 500);
    try std.testing.expectEqual(@as(usize, 0), upCovered(&alone.pixels, 0, 0, 24, 96));
    try std.testing.expectEqual(@as(usize, 0), upCovered(&alone.pixels, 72, 0, 96, 96));

    // A later sibling covers it; an earlier one is drawn over by it.
    var over: UiParticleRig.Out = .{};
    try rig.draw(&over, &.{ upParticles(up_pose, 0, ui.draw.no_masks), cover }, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), over.draws);
    var not_red: usize = 0;
    for (16..80) |y| for (24..72) |x| {
        if (!std.mem.eql(u8, upAt(&over.pixels, x, y)[0..3], &.{ 255, 0, 0 })) not_red += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), not_red);
    var under: UiParticleRig.Out = .{};
    try rig.draw(&under, &.{ cover, upParticles(up_pose, 0, ui.draw.no_masks) }, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), under.draws);
    not_red = 0;
    for (16..80) |y| for (24..72) |x| {
        if (!std.mem.eql(u8, upAt(&under.pixels, x, y)[0..3], &.{ 255, 0, 0 })) not_red += 1;
    };
    try std.testing.expect(not_red > 500);

    // Between two solids the particles are a run of their own; solids on one side merge as before.
    var three: UiParticleRig.Out = .{};
    try rig.draw(&three, &.{ cover, upParticles(up_pose, 0, ui.draw.no_masks), cover }, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 3), three.draws);
    try rig.draw(&three, &.{ cover, cover, upParticles(up_pose, 0, ui.draw.no_masks) }, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), three.draws);
    // Each particle command is its own run, even with the same node, pose and masks.
    try rig.draw(&three, &.{ upParticles(up_pose, 0, ui.draw.no_masks), upParticles(up_pose, 0, ui.draw.no_masks) }, lists, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 2), three.draws);

    // No list (an effect that is idle, or a model drawn without the runtime): nothing is drawn and nothing fails.
    try rig.draw(&three, &.{upParticles(up_pose, 0, ui.draw.no_masks)}, null, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), three.draws);
    try std.testing.expectEqual(@as(usize, 0), upCovered(&three.pixels, 0, 0, 96, 96));
    var other = storage;
    other[0].node = 9;
    try rig.draw(&three, &.{upParticles(up_pose, 0, ui.draw.no_masks)}, &other, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), three.draws);
    // A paint slot past the table is an error, not a stale read.
    try std.testing.expectError(error.BadPaintSlot, rig.draw(&three, &.{upParticles(up_pose, 3, ui.draw.no_masks)}, lists, &.{}, &.{}));
}

test "an empty particle list keeps the first-layer cache, a populated one prepares fresh, and the masked particle pipelines are lazy" {
    var rig: UiParticleRig = undefined;
    try rig.init();
    defer rig.deinit();
    var storage: [1]gpu.UiParticles = undefined;
    const lists = rig.lists(&storage, 1, .premultiplied_alpha);
    const commands = [_]ui.draw.Command{solidQuadColor(4, 4, 8, 8, up_red)};
    var layer: [1]gpu.Layer = undefined;
    const frame = struct {
        fn make(layer_: *[1]gpu.Layer, commands_: []const ui.draw.Command, particles: ?[]const gpu.UiParticles, masks: []const ui.draw.MaskEntry) gpu.Frame {
            layer_[0] = .{ .ui = .{ .commands = commands_, .mask_table = masks, .revision = 1, .particles = particles } };
            return .{ .clear = particle_clear, .layers = layer_ };
        }
    }.make;
    _ = try rig.drawer.render(rig.target, frame(&layer, &commands, &.{}, &.{}));
    try std.testing.expect(rig.drawer.prefix != null);
    _ = try rig.drawer.render(rig.target, frame(&layer, &commands, null, &.{}));
    try std.testing.expect(rig.drawer.prefix != null);
    _ = try rig.drawer.render(rig.target, frame(&layer, &commands, lists, &.{}));
    try std.testing.expect(rig.drawer.prefix == null);

    // Masks without particles: the masked sprite pipelines only. A masked layer that lists particles adds theirs.
    const keep_left = rectMask(0, 0, 48, 96);
    try std.testing.expect(!rig.drawer.masks_ready);
    _ = try rig.drawer.render(rig.target, frame(&layer, &commands, &.{}, &.{keep_left}));
    try std.testing.expect(rig.drawer.masks_ready);
    try std.testing.expect(!rig.drawer.mask_particles_ready);
    try std.testing.expect(rig.drawer.pipelines.masked[0] != null and rig.drawer.pipelines.masked[3] == null);
    const masked_cmds = [_]ui.draw.Command{upParticles(up_pose, 0, .{ 1, 0 })};
    _ = try rig.drawer.render(rig.target, frame(&layer, &masked_cmds, lists, &.{keep_left}));
    try std.testing.expect(rig.drawer.mask_particles_ready);
    try std.testing.expect(rig.drawer.pipelines.masked[3] != null and rig.drawer.pipelines.masked[4] != null);
}

fn solidQuadColor(x: f32, y: f32, w: f32, h: f32, color: ui.draw.Color) ui.draw.Command {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = color } };
}

test "UI particles follow the scissor and the soft masks, on both blend pipelines" {
    var rig: UiParticleRig = undefined;
    try rig.init();
    defer rig.deinit();
    var storage: [1]gpu.UiParticles = undefined;
    for ([_]gpu.Blend{ .premultiplied_alpha, .straight_alpha, .additive }) |blend| {
        const lists = rig.lists(&storage, 1, blend);
        var plain: UiParticleRig.Out = .{};
        try rig.draw(&plain, &.{upParticles(up_pose, 0, ui.draw.no_masks)}, lists, &.{}, &.{});
        try std.testing.expect(upCovered(&plain.pixels, 24, 16, 72, 80) > 500);

        // A scissor keeps the left half; the right half stays clear and the left is what the unclipped frame drew.
        var clipped: UiParticleRig.Out = .{};
        try rig.draw(&clipped, &.{
            .{ .scissor_push = .{ .x = 0, .y = 0, .w = 48, .h = 96 } },
            upParticles(up_pose, 0, ui.draw.no_masks),
            .scissor_pop,
        }, lists, &.{}, &.{});
        try std.testing.expectEqual(@as(usize, 0), upCovered(&clipped.pixels, 48, 0, 96, 96));
        for (0..96) |y| for (0..48) |x| {
            try std.testing.expectEqualSlices(u8, &upAt(&plain.pixels, x, y), &upAt(&clipped.pixels, x, y));
        };
        // The scissor is a run break: particles inside and outside it do not merge with each other.
        try rig.draw(&clipped, &.{
            upParticles(up_pose, 0, ui.draw.no_masks),
            .{ .scissor_push = .{ .x = 0, .y = 0, .w = 48, .h = 96 } },
            upParticles(up_pose, 0, ui.draw.no_masks),
            .scissor_pop,
        }, lists, &.{}, &.{});
        try std.testing.expectEqual(@as(usize, 2), clipped.draws);

        // A rectangle mask over the left half does the same through the shader's mask path.
        const keep_left = rectMask(0, 0, 48, 96);
        var masked: UiParticleRig.Out = .{};
        try rig.draw(&masked, &.{upParticles(up_pose, 0, .{ 1, 0 })}, lists, &.{keep_left}, &.{});
        try std.testing.expectEqual(@as(usize, 0), upCovered(&masked.pixels, 48, 0, 96, 96));
        try std.testing.expect(upCovered(&masked.pixels, 0, 0, 48, 96) > 200);
        // Inside the mask the sprite is what the unmasked frame drew, to rounding.
        var worst: u8 = 0;
        for (0..96) |y| for (0..46) |x| {
            const p = upAt(&plain.pixels, x, y);
            const m = upAt(&masked.pixels, x, y);
            for (p, m) |a, b| worst = @max(worst, if (a > b) a - b else b - a);
        };
        try std.testing.expect(worst <= 2);

        // Half-strength mask: what shows is dimmer than the unmasked sprite and still not the clear colour.
        var half = rectMask(0, 0, 96, 96);
        half.alpha = 0.5;
        try rig.draw(&masked, &.{upParticles(up_pose, 0, .{ 1, 0 })}, lists, &.{half}, &.{});
        var dimmer: usize = 0;
        var changed: usize = 0;
        for (16..80) |y| for (24..72) |x| {
            const p = upAt(&plain.pixels, x, y);
            const m = upAt(&masked.pixels, x, y);
            if (upIsClear(p)) continue;
            if (!std.mem.eql(u8, &p, &m)) dimmer += 1;
            if (!upIsClear(m)) changed += 1;
        };
        try std.testing.expect(dimmer > 300);
        try std.testing.expect(changed > 300);
        // A different mask on the next command breaks the run.
        try rig.draw(&masked, &.{ upParticles(up_pose, 0, .{ 1, 0 }), upParticles(up_pose, 0, .{ 2, 0 }) }, lists, &.{ keep_left, half }, &.{});
        try std.testing.expectEqual(@as(usize, 2), masked.draws);
    }
}

test "UI particles take the paint slot's pose: moved, scaled and rotated like the node's quads" {
    var rig: UiParticleRig = undefined;
    try rig.init();
    defer rig.deinit();
    var storage: [1]gpu.UiParticles = undefined;
    const lists = rig.lists(&storage, 1, .premultiplied_alpha);
    var base: UiParticleRig.Out = .{};
    try rig.draw(&base, &.{upParticles(up_pose, 0, ui.draw.no_masks)}, lists, &.{}, &.{});

    // Translation by the slot equals translating the emit-time affine.
    const shifted: [2]ui.draw.PaintEntry = .{ .{}, .{ .x = .{ 1, 0, 20, 1 }, .y = .{ 0, 1, 10, 0 } } };
    var moved: UiParticleRig.Out = .{};
    try rig.draw(&moved, &.{upParticles(up_pose, 1, ui.draw.no_masks)}, lists, &.{}, &shifted);
    var by_affine: UiParticleRig.Out = .{};
    var moved_pose = up_pose;
    moved_pose.dx += 20;
    moved_pose.dy += 10;
    try rig.draw(&by_affine, &.{upParticles(moved_pose, 0, ui.draw.no_masks)}, lists, &.{}, &.{});
    try upExpectSame(&moved.pixels, &by_affine.pixels, 1, "translation");
    try std.testing.expect(upCovered(&moved.pixels, 44, 26, 92, 90) > 500);
    try std.testing.expectEqual(@as(usize, 0), upCovered(&moved.pixels, 0, 0, 44, 96));

    // A doubling slot (about the canvas origin) also doubles the sprite: the centre (24, 40) lands at (48, 80).
    const doubled: [2]ui.draw.PaintEntry = .{ .{}, .{ .x = .{ 2, 0, 0, 2 }, .y = .{ 0, 2, 0, 0 } } };
    var half_pose = up_pose;
    half_pose.dx = 24;
    half_pose.dy = 40;
    var scaled: UiParticleRig.Out = .{};
    try rig.draw(&scaled, &.{upParticles(half_pose, 1, ui.draw.no_masks)}, lists, &.{}, &doubled);
    var by_scale: UiParticleRig.Out = .{};
    try rig.draw(&by_scale, &.{upParticles(.{ .xx = 2, .xy = 0, .yx = 0, .yy = 2, .dx = 48, .dy = 80 }, 0, ui.draw.no_masks)}, lists, &.{}, &.{});
    try upExpectSame(&scaled.pixels, &by_scale.pixels, 1, "scale");
    // The doubled sprite is 96 x 128 about (48, 80): about four times the pixels of the plain one, cut by the frame.
    try std.testing.expect(upCovered(&scaled.pixels, 0, 0, 96, 96) > 2 * upCovered(&base.pixels, 0, 0, 96, 96));

    // A quarter turn clockwise by the slot, about the node's centre: the slot maps (x, y) to (-y, x), so a node emitted
    // centred at (70, -30) lands centred at (30, 70), and its sprite is the upright one turned about that point.
    const turned: [2]ui.draw.PaintEntry = .{ .{}, .{ .x = .{ 0, -1, 0, 1 }, .y = .{ 1, 0, 0, 0 } } };
    var upright: UiParticleRig.Out = .{};
    try rig.draw(&upright, &.{upParticles(.{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 30, .dy = 70 }, 0, ui.draw.no_masks)}, lists, &.{}, &.{});
    var rotated: UiParticleRig.Out = .{};
    try rig.draw(&rotated, &.{upParticles(.{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 70, .dy = -30 }, 1, ui.draw.no_masks)}, lists, &.{}, &turned);
    try expectQuarterTurn(&upright.pixels, &rotated.pixels, 30, 70, "paint slot rotation");
}

test "UI particles, plain and under a soft mask, draw inside an HDR post bracket like the RGBA8 one" {
    var rig: UiParticleRig = undefined;
    try rig.init();
    defer rig.deinit();
    var storage: [1]gpu.UiParticles = undefined;
    const lists = rig.lists(&storage, 1, .premultiplied_alpha);
    const keep_left = rectMask(0, 0, 48, 96);
    const commands = [_]ui.draw.Command{ upParticles(up_pose, 0, ui.draw.no_masks), upParticles(.{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 20, .dy = 40 }, 0, .{ 1, 0 }) };
    var out: [2][up_pixels]u8 = undefined;
    for ([_]bool{ false, true }, 0..) |hdr, i| {
        const config: gpu.PostConfig = .{ .quality = .medium, .hdr = hdr };
        if (i == 0) try rig.drawer.enablePost(config) else try rig.drawer.setPostConfig(config);
        try rig.drawer.warm(.{ .target = rig.target });
        const layers = [_]gpu.Layer{
            .post_world,
            .{ .ui = .{ .commands = &commands, .mask_table = &.{keep_left}, .particles = lists } },
            .{ .post = .{ .tonemap = .none } },
        };
        // Twice: the first frame builds the masked pipelines at its boundary, the second must create nothing.
        for (0..2) |_| _ = try rig.drawer.render(rig.target, .{ .clear = particle_clear, .layers = &layers });
        try std.testing.expectEqual(hdr, rig.drawer.hdrActive());
        try std.testing.expect(rig.drawer.mask_particles_ready);
        if (hdr) try std.testing.expect(rig.drawer.hdr_pipelines.masked[3] != null and rig.drawer.hdr_pipelines.masked[4] != null);
        const created = gpu.gpu_counters.violations;
        _ = try rig.drawer.render(rig.target, .{ .clear = particle_clear, .layers = &layers });
        try std.testing.expectEqual(created, gpu.gpu_counters.violations);
        try rig.target.readRgba(&out[i]);
    }
    try std.testing.expect(upCovered(&out[1], 24, 16, 72, 80) > 500);
    var worst: u8 = 0;
    for (0..up_size * up_size) |px| for (0..3) |c| {
        const a = out[0][px * 4 + c];
        const b = out[1][px * 4 + c];
        worst = @max(worst, if (a > b) a - b else b - a);
    };
    try std.testing.expect(worst <= 3);
}

const RectsFuzzCounting = struct {
    child: std.mem.Allocator,
    allocs: usize = 0,

    fn allocator(c: *RectsFuzzCounting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(p: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *RectsFuzzCounting = @ptrCast(@alignCast(p));
        c.allocs += 1;
        return c.child.rawAlloc(len, al, ra);
    }
    fn resize(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *RectsFuzzCounting = @ptrCast(@alignCast(p));
        if (n > m.len) c.allocs += 1;
        return c.child.rawResize(m, al, n, ra);
    }
    fn remap(p: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *RectsFuzzCounting = @ptrCast(@alignCast(p));
        if (n > m.len) c.allocs += 1;
        return c.child.rawRemap(m, al, n, ra);
    }
    fn free(p: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *RectsFuzzCounting = @ptrCast(@alignCast(p));
        c.child.rawFree(m, al, ra);
    }
};

test "fuzz: patched rect lists match a rebuild vertex for vertex" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = gpu.Device.init() catch return error.SkipZigTest;
    defer device.deinit();
    // Small chunks: lists straddle chunk boundaries, so one list spans several cached runs.
    const opts: gpu.Options = .{ .max_quads = 8 };
    var counting: RectsFuzzCounting = .{ .child = std.testing.allocator };
    var cached = try gpu.Drawer.init(counting.allocator(), device, opts);
    defer cached.deinit();
    var reference = try gpu.Drawer.init(std.testing.allocator, device, opts);
    defer reference.deinit();
    var ct = try gpu.Offscreen.init(device, 64, 64);
    defer ct.deinit();
    var rt = try gpu.Offscreen.init(device, 64, 64);
    defer rt.deinit();

    const N = 4;
    var bufs: [N][24]ui.draw.RectFill = undefined;
    var lens = [N]usize{ 24, 20, 12, 16 };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rng = prng.random();
    for (&bufs) |*b| for (b) |*item| {
        item.* = .{ .rect = .{ .x = @floatFromInt(rng.uintLessThan(u8, 30)), .y = @floatFromInt(rng.uintLessThan(u8, 30)), .w = 3, .h = 4 }, .tint = .{ .r = rng.int(u8), .g = rng.int(u8), .b = rng.int(u8), .a = 255 } };
    };
    const cos: f32 = @cos(@as(f32, 0.4));
    const sin: f32 = @sin(@as(f32, 0.4));
    var commands = [_]ui.draw.Command{
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .tint = .{ .r = 20, .g = 20, .b = 60, .a = 255 } } },
        .{ .rects = .{ .items = bufs[0][0..lens[0]], .node = .{ .x = 2, .y = 2, .w = 40, .h = 30 }, .k = .{ 1, 1 }, .b = .{ 0, 0 }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 200 } } },
        .{ .solid = .{ .dst = .{ .x = 30, .y = 30, .w = 6, .h = 6 }, .tint = .{ .r = 255, .g = 255, .b = 0, .a = 255 } } },
        .{ .scissor_push = .{ .x = 10, .y = 10, .w = 30, .h = 30 } },
        .{ .rects = .{ .items = bufs[1][0..lens[1]], .node = .{ .x = 5, .y = 20, .w = 50, .h = 40 }, .k = .{ 1, 1 }, .b = .{ 0.3, 0 } } },
        .{ .scissor_pop = {} },
        .{ .rects = .{ .items = bufs[2][0..lens[2]], .node = .{ .x = 0, .y = 0, .w = 20, .h = 20 }, .k = .{ 1.5, 1 }, .b = .{ 0, 0 }, .local = true, .affine = .{ .xx = cos, .xy = -sin, .yx = sin, .yy = cos, .dx = 30, .dy = 20 } } },
        .{ .rects = .{ .items = bufs[3][0..lens[3]], .node = .{ .x = 4, .y = 34, .w = 30, .h = 24 }, .k = .{ -1, 1 }, .b = .{ 64, 0 }, .affine = .{ .xx = -1, .xy = 0, .yx = 0, .yy = 1, .dx = 0, .dy = 0, .snapped = true } } },
        .{ .solid = .{ .dst = .{ .x = 50, .y = 2, .w = 10, .h = 10 }, .tint = .{ .r = 0, .g = 255, .b = 0, .a = 128 } } },
    };
    const list_cmd = [N]usize{ 1, 4, 6, 7 };
    var layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands, .revision = 1 } }};

    var patched_frames: usize = 0;
    var swap_patches: usize = 0;
    var warm_allocs: ?usize = null;
    var patch_upload: usize = 0;
    var build_upload: usize = 0;
    var builds_seen: usize = 0;
    var frame: usize = 0;
    errdefer std.debug.print("review fuzz frame {d}\n", .{frame});
    while (frame < 3000) : (frame += 1) {
        var lo: usize = commands.len;
        var hi: usize = 0;
        var swapped = false;
        const changes = 1 + rng.uintLessThan(usize, 2);
        for (0..changes) |_| {
            const l = rng.uintLessThan(usize, N);
            const items = bufs[l][0..lens[l]];
            const mode = rng.uintLessThan(u8, 20);
            if (mode < 12) {
                // Jitter positions and tints (may cross the node edge or a scissor).
                for (items) |*item| {
                    if (!std.math.isFinite(item.rect.x)) continue;
                    if (item.rect.x > 500) continue;
                    item.rect.x = @max(-2, @min(45, item.rect.x + @as(f32, @floatFromInt(rng.intRangeAtMost(i8, -2, 2))) * 0.5));
                    item.rect.y = @max(-2, @min(45, item.rect.y + @as(f32, @floatFromInt(rng.intRangeAtMost(i8, -2, 2))) * 0.5));
                    item.rect.h = @floatFromInt(1 + rng.uintLessThan(u8, 8));
                    item.tint = .{ .r = rng.int(u8), .g = rng.int(u8), .b = rng.int(u8), .a = if (rng.uintLessThan(u8, 10) == 0) 0 else rng.int(u8) };
                }
            } else if (mode < 17) {
                // Swap: one drawn item leaves the node, one hidden item comes in (same drawn count).
                if (items.len >= 2) {
                    const i = rng.uintLessThan(usize, items.len);
                    var j = rng.uintLessThan(usize, items.len);
                    if (j == i) j = (i + 1) % items.len;
                    const out_kind = rng.uintLessThan(u8, 3);
                    const saved = items[i].rect;
                    switch (out_kind) {
                        0 => items[i].rect.x = 1000,
                        1 => items[i].rect.x = std.math.nan(f32),
                        else => items[i].rect.w = 0,
                    }
                    items[j].rect = .{ .x = saved.x, .y = saved.y, .w = 3, .h = saved.h };
                    if (!std.math.isFinite(items[j].rect.x) or items[j].rect.x > 500) items[j].rect.x = 7;
                    if (!(items[j].rect.h > 0)) items[j].rect.h = 3;
                    swapped = true;
                }
            } else if (mode < 19) {
                for (items) |*item| if (rng.uintLessThan(u8, 6) == 0) {
                    item.rect = .{ .x = @floatFromInt(rng.uintLessThan(u8, 30)), .y = @floatFromInt(rng.uintLessThan(u8, 30)), .w = @floatFromInt(rng.uintLessThan(u8, 5)), .h = 3 };
                };
            } else {
                lens[l] = 1 + rng.uintLessThan(usize, 24);
                commands[list_cmd[l]].rects.items = bufs[l][0..lens[l]];
            }
            lo = @min(lo, list_cmd[l]);
            hi = @max(hi, list_cmd[l] + 1);
        }
        layers[0].ui.revision.? += 1;
        // The emitter's span is a node's commands; widen it now and then over neighbours, scissors included.
        if (rng.uintLessThan(u8, 5) == 0) {
            lo -|= rng.uintLessThan(usize, 2);
            hi = @min(commands.len, hi + rng.uintLessThan(usize, 2));
        }
        layers[0].ui.patched = if (rng.uintLessThan(u8, 40) == 0) null else .{ .begin = @intCast(lo), .end = @intCast(hi) };
        const before_patches = cached.prefix_patches;
        const before_builds = cached.prefix_builds;
        var ref_layers = layers;
        ref_layers[0].ui.revision = null;
        const allocs_before = counting.allocs;
        const sa = try cached.render(ct, .{ .layers = &layers });
        const allocs_after = counting.allocs;
        const sb = try reference.render(rt, .{ .layers = &ref_layers });
        try std.testing.expectEqual(sb.quads, sa.quads);
        try std.testing.expectEqual(sb.draws, sa.draws);
        try std.testing.expectEqual(reference.batch.used, cached.batch.used);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(reference.batch.vertices[0..reference.batch.used]), std.mem.sliceAsBytes(cached.batch.vertices[0..cached.batch.used]));
        var pa: [64 * 64 * 4]u8 = undefined;
        var pb: [64 * 64 * 4]u8 = undefined;
        try ct.readRgba(&pa);
        try rt.readRgba(&pb);
        try std.testing.expectEqualSlices(u8, &pb, &pa);
        if (cached.prefix_patches != before_patches) {
            patched_frames += 1;
            if (swapped) swap_patches += 1;
            patch_upload += sa.vertex_upload_bytes;
            if (frame > 50) {
                if (warm_allocs == null) warm_allocs = 0;
                warm_allocs.? += allocs_after - allocs_before;
            }
        } else if (cached.prefix_builds != before_builds) {
            builds_seen += 1;
            build_upload += sa.vertex_upload_bytes;
        }
    }
    std.debug.print("review fuzz: patched {d} (swap {d}), builds {d}, avg upload patch {d} B build {d} B, allocs on warm patched frames {?d}\n", .{
        patched_frames, swap_patches, builds_seen, patch_upload / @max(1, patched_frames), build_upload / @max(1, builds_seen), warm_allocs,
    });
    try std.testing.expect(patched_frames > 300);
    try std.testing.expect(swap_patches > 20);
    try std.testing.expectEqual(@as(?usize, 0), warm_allocs);
}

const tile_w = 4;
const tile_h = 2;

fn tileTexel(x: usize, y: usize) [4]u8 {
    return .{ @intCast(40 + x * 50), @intCast(30 + y * 120), @intCast(200 - x * 40 - y * 20), 255 };
}

fn tileAtlas() [tile_w * tile_h * 4]u8 {
    var pixels: [tile_w * tile_h * 4]u8 = undefined;
    for (0..tile_h) |y| for (0..tile_w) |x| {
        pixels[(y * tile_w + x) * 4 ..][0..4].* = tileTexel(x, y);
    };
    return pixels;
}

const tile_out = 16;

/// A 16 x 16 target drawn with one tiled sprite filling it, 4 x 2 texels repeated twice across and four times down, so each
/// texel is two pixels wide and one pixel tall.
fn drawTiled(drawer: *gpu.Drawer, target: *gpu.Offscreen, tex: gpu.Texture, tile: gpu.Tile, filter: gpu.Filter, pixels: *[tile_out * tile_out * 4]u8) !void {
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h },
        .dst = .{ .x = 0, .y = 0, .w = tile_out, .h = tile_out },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .replace,
        .filter = filter,
        .tile = tile,
    };
    _ = try drawer.render(target.*, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    try target.readRgba(pixels);
}

fn expectTiled(pixels: *const [tile_out * tile_out * 4]u8, shift: [2]usize) !void {
    for (0..tile_out) |y| for (0..tile_out) |x| {
        // 2 pixels per texel across (8 per tile), 1 pixel down (2 per tile); the pattern moved right and down by the shift.
        const tx = (x / 2 + tile_w * 4 - shift[0]) % tile_w;
        const ty = (y + tile_h * 8 - shift[1]) % tile_h;
        try std.testing.expectEqualSlices(u8, &tileTexel(tx, ty), pixels[(y * tile_out + x) * 4 ..][0..4]);
    };
}

test "a tiled sprite repeats its texture, scrolls by whole and fractional tiles, and wraps" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, tile_out, tile_out);
    defer target.deinit();
    var pixels: [tile_out * tile_out * 4]u8 = undefined;

    const repeat: [2]f32 = .{ 2, 8 };
    try drawTiled(&drawer, &target, tex, .{ .repeat = repeat }, .point, &pixels);
    try expectTiled(&pixels, .{ 0, 0 });
    // A quarter tile is one texel across and half a tile (one texel) down: the pattern moves right and down.
    try drawTiled(&drawer, &target, tex, .{ .repeat = repeat, .scroll = .{ 0.25, 0.5 } }, .point, &pixels);
    try expectTiled(&pixels, .{ 1, 1 });
    // Whole tiles do nothing, and a negative scroll wraps: -0.75 is +0.25.
    try drawTiled(&drawer, &target, tex, .{ .repeat = repeat, .scroll = .{ 3.25, 2.5 } }, .point, &pixels);
    try expectTiled(&pixels, .{ 1, 1 });
    try drawTiled(&drawer, &target, tex, .{ .repeat = repeat, .scroll = .{ -0.75, -0.5 } }, .point, &pixels);
    try expectTiled(&pixels, .{ 1, 1 });
    // Sharp has no shader that wraps, so it draws nearest.
    try drawer.enableSharp();
    try drawTiled(&drawer, &target, tex, .{ .repeat = repeat, .scroll = .{ 0.5, 0 } }, .sharp, &pixels);
    try expectTiled(&pixels, .{ 2, 0 });

    // No tile is the plain sprite: one stretch of the texture.
    try drawTiled(&drawer, &target, tex, .{}, .point, &pixels);
    for (0..tile_out) |y| for (0..tile_out) |x| {
        try std.testing.expectEqualSlices(u8, &tileTexel(x * tile_w / tile_out, y * tile_h / tile_out), pixels[(y * tile_out + x) * 4 ..][0..4]);
    };
    // A mirrored repeat count mirrors the pattern.
    try drawTiled(&drawer, &target, tex, .{ .repeat = .{ -2, 8 } }, .point, &pixels);
    for (0..tile_out) |y| for (0..tile_out) |x| {
        try std.testing.expectEqualSlices(u8, &tileTexel(tile_w - 1 - (x / 2) % tile_w, y % tile_h), pixels[(y * tile_out + x) * 4 ..][0..4]);
    };
}

test "a sprite that is not tiled still clamps at the texture edge with a linear filter" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, tile_out, tile_out);
    defer target.deinit();
    var pixels: [tile_out * tile_out * 4]u8 = undefined;
    try drawTiled(&drawer, &target, tex, .{}, .linear, &pixels);
    // The corners hold their own texel: a repeating sampler would blend in the opposite edge there.
    try std.testing.expectEqualSlices(u8, &tileTexel(0, 0), pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &tileTexel(tile_w - 1, tile_h - 1), pixels[((tile_out - 1) * tile_out + tile_out - 1) * 4 ..][0..4]);
}

test "a tile needs a whole texture, no material and finite numbers" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, tile_out, tile_out);
    defer target.deinit();
    const base: gpu.Sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h },
        .dst = .{ .x = 0, .y = 0, .w = tile_out, .h = tile_out },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .tile = .{ .repeat = .{ 2, 2 } },
    };
    var region = base;
    region.src.w = 2;
    var nan = base;
    nan.tile.scroll = .{ std.math.nan(f32), 0 };
    const flash = gpu.Material.flash(.{ .r = 255, .g = 255, .b = 255, .a = 255 }, 0.5);
    var material = base;
    material.material = &flash;
    for ([_]gpu.Sprite{ region, nan, material }) |bad|
        try std.testing.expectError(error.InvalidSpriteTile, drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = bad }} }} }));
    // The default material is no material, and a mirrored whole source is whole.
    const plain: gpu.Material = .default;
    var fine = base;
    fine.material = &plain;
    fine.src = .{ .x = tile_w, .y = tile_h, .w = -tile_w, .h = -tile_h };
    _ = try drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = fine }} }} });
}

fn drawTinted(drawer: *gpu.Drawer, target: *gpu.Offscreen, tex: gpu.Texture, m: *const gpu.Material, src: ui.draw.Rect, tint_alpha: u8, pixels: *[mat_size * mat_size * 4]u8) !void {
    const sprite: gpu.Sprite = .{
        .texture = tex,
        .src = src,
        .dst = .{ .x = mat_origin, .y = mat_origin, .w = src.w, .h = src.h },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = tint_alpha },
        .blend = .straight_alpha,
        .filter = .point,
        .material = m,
    };
    _ = try drawer.render(target.*, .{ .clear = mat_clear, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    try target.readRgba(pixels);
}

test "a glow fades with a translucent tint, body included" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    const glow = gpu.Material.glow(.{ .r = 255, .g = 154, .b = 60, .a = 255 }, 2, 5, 1);
    var full: [mat_size * mat_size * 4]u8 = undefined;
    var half: [mat_size * mat_size * 4]u8 = undefined;
    const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    try drawTinted(&drawer, &target, tex, &glow, src, 255, &full);
    try drawTinted(&drawer, &target, tex, &glow, src, 128, &half);
    const bg = [3]f32{ mat_clear.r, mat_clear.g, mat_clear.b };
    var glowing: usize = 0;
    for (0..mat_size * mat_size) |i| {
        for (0..3) |k| {
            // Straight-over blending is linear in coverage: half the alpha is half the distance from the background.
            const want = bg[k] + (@as(f32, @floatFromInt(full[i * 4 + k])) - bg[k]) * (128.0 / 255.0);
            try std.testing.expectApproxEqAbs(want, @as(f32, @floatFromInt(half[i * 4 + k])), 3);
        }
        // Glow, not body: the sprite's opaque patch is 5 x 4 texels, so most changed pixels are glow.
        if (@abs(@as(i32, full[i * 4 + 1]) - mat_clear.g) > 20) glowing += 1;
    }
    try std.testing.expect(glowing > 60);
}

test "cracks sit on the texel grid for a region of odd size" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    const atlas = materialAtlas();
    const tex = try drawer.loadRgba(&atlas, 16, 8, 64);
    defer drawer.releaseTexture(tex);
    const crack_pixels = crackPixels();
    const crack = try drawer.loadRgba(&crack_pixels, 8, 8, 32);
    defer drawer.releaseTexture(crack);
    var target = try gpu.Offscreen.init(device, mat_size, mat_size);
    defer target.deinit();
    var pixels: [mat_size * mat_size * 4]u8 = undefined;
    // The 7 x 7 region has its centre at 3.5, and the 8 x 8 pattern at 4: both round down, so texel (x, y) reads the pattern at (x + 1, y + 1).
    const m = gpu.Material.cracks(crack, 0.75, crack_ink, crack_edge, .{ 0, 0 });
    try drawTinted(&drawer, &target, tex, &m, .{ .x = 0, .y = 0, .w = 7, .h = 7 }, 255, &pixels);
    const ink = byteColor(crack_ink);
    const edge = byteColor(crack_edge);
    var inked: usize = 0;
    for (0..7) |y| for (0..7) |x| {
        const c = refSource(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
        if (c[3] == 0) continue;
        const local = [2]f32{ @as(f32, @floatFromInt(x)) + 1.5, @as(f32, @floatFromInt(y)) + 1.5 };
        var want = c;
        if (crackShows(local, 0.75)) {
            for (0..3) |i| want[i] = mix(c[i], ink[i] * c[3], ink[3]);
            inked += 1;
        } else if (crackShows(.{ local[0] - 1, local[1] - 1 }, 0.75)) {
            for (0..3) |i| want[i] = mix(c[i], edge[i] * c[3], edge[3]);
        }
        const expected = overClear(want);
        const got = pixels[((mat_origin + y) * mat_size + mat_origin + x) * 4 ..][0..3];
        for (expected, got) |e, g| try std.testing.expect(@abs(@as(i32, e) - g) <= 2);
    };
    try std.testing.expect(inked > 3);
}

// UI nodes: fill, filter and tile on a command (docs/ui-stack.md, "Fill, filter, tile and paint pivot").

const node_out = 16;
const NodePixels = [node_out * node_out * 4]u8;

fn nodeQuad() ui.draw.Quad {
    return .{
        .texture = 0,
        .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h },
        .dst = .{ .x = 0, .y = 0, .w = node_out, .h = node_out },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
}

fn renderNode(drawer: *gpu.Drawer, target: *gpu.Offscreen, tex: gpu.Texture, command: ui.draw.Command, filters: []const ?gpu.Filter, pixels: *NodePixels) !void {
    const textures = [_]?gpu.Texture{tex};
    const commands = [_]ui.draw.Command{command};
    _ = try drawer.render(target.*, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .filters = filters } }} });
    try target.readRgba(pixels);
}

fn litPixels(pixels: *const NodePixels, x0: usize, y0: usize, x1: usize, y1: usize) usize {
    var n: usize = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        n += @intFromBool(pixels[(y * node_out + x) * 4] != 0 or pixels[(y * node_out + x) * 4 + 1] != 0 or pixels[(y * node_out + x) * 4 + 2] != 0);
    };
    return n;
}

test "a UI fill of 1 draws the unfilled sprite, and a smaller amount cuts a bar or a sweep" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, node_out, node_out);
    defer target.deinit();

    var plain: NodePixels = undefined;
    try renderNode(&drawer, &target, tex, .{ .quad = nodeQuad() }, &.{}, &plain);
    try std.testing.expectEqual(node_out * node_out, litPixels(&plain, 0, 0, node_out, node_out));
    var q = nodeQuad();
    var got: NodePixels = undefined;
    for ([_]ui.schema.Fill.Shape{ .radial, .from_start, .from_end, .from_top, .from_bottom }) |kind| {
        q.fill = .{ .amount = 1, .kind = kind };
        try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
        try std.testing.expectEqualSlices(u8, &plain, &got);
        q.fill = .{ .amount = 0, .kind = kind };
        try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
        try std.testing.expectEqual(0, litPixels(&got, 0, 0, node_out, node_out));
    }
    // A bar from the start keeps the left 6 columns, with the texels the plain sprite has there.
    q.fill = .{ .amount = 0.375, .kind = .from_start };
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqual(6 * node_out, litPixels(&got, 0, 0, node_out, node_out));
    for (0..node_out) |y| for (0..6) |x|
        try std.testing.expectEqualSlices(u8, plain[(y * node_out + x) * 4 ..][0..4], got[(y * node_out + x) * 4 ..][0..4]);
    // A clockwise sweep of a quarter from the top covers the top right quadrant and nothing of the left half.
    q.fill = .{ .amount = 0.25, .kind = .radial };
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqual(0, litPixels(&got, 0, 0, 7, node_out));
    try std.testing.expectEqual(0, litPixels(&got, 0, 9, node_out, node_out));
    try std.testing.expect(litPixels(&got, 9, 0, node_out, 7) > 40);
    // A nine-slice fills the same way, and its full amount is the unfilled nine-slice.
    var nine: ui.draw.NineSlice = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h }, .dst = .{ .x = 0, .y = 0, .w = node_out, .h = node_out }, .border = 0.5, .dst_border = 4, .tint = q.tint };
    try renderNode(&drawer, &target, tex, .{ .nine_slice = nine }, &.{}, &plain);
    nine.fill = .{ .amount = 1 };
    try renderNode(&drawer, &target, tex, .{ .nine_slice = nine }, &.{}, &got);
    try std.testing.expectEqualSlices(u8, &plain, &got);
    nine.fill = .{ .amount = 0.5, .kind = .from_start };
    try renderNode(&drawer, &target, tex, .{ .nine_slice = nine }, &.{}, &got);
    try std.testing.expectEqual(8 * node_out, litPixels(&got, 0, 0, node_out, node_out));
}

test "a patched UI fill keeps its quad count and matches a fresh build, and a new fill rebuilds" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var cached = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer cached.deinit();
    var fresh = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer fresh.deinit();
    const atlas = tileAtlas();
    const tex = try cached.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer cached.releaseTexture(tex);
    const textures = [_]?gpu.Texture{tex};
    var target = try gpu.Offscreen.init(device, node_out, node_out);
    defer target.deinit();
    var q = nodeQuad();
    q.fill = .{ .amount = 0.2, .kind = .radial };
    var commands = [_]ui.draw.Command{.{ .quad = q }};
    var revision: u64 = 1;
    var got: NodePixels = undefined;
    var want: NodePixels = undefined;
    const clear: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    for (0..6) |i| {
        commands[0].quad.fill.?.amount = 0.2 + 0.15 * @as(f32, @floatFromInt(i));
        const stats = try cached.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .revision = revision, .patched = if (i == 0) null else .{ .begin = 0, .end = 1 } } }} });
        try std.testing.expectEqual(4, stats.quads);
        try target.readRgba(&got);
        _ = try fresh.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures } }} });
        try target.readRgba(&want);
        try std.testing.expectEqualSlices(u8, &want, &got);
        revision += 1;
    }
    try std.testing.expectEqual(1, cached.prefix_builds);
    try std.testing.expectEqual(5, cached.prefix_patches);
    // The same command without a fill has one quad instead of four: the patch gives up and the layer is rebuilt.
    commands[0].quad.fill = null;
    _ = try cached.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .revision = revision, .patched = .{ .begin = 0, .end = 1 } } }} });
    try std.testing.expectEqual(2, cached.prefix_builds);
}

test "a UI tile repeats through the repeating sampler, seams included, and sharp draws it nearest" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    try drawer.enableSharp();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, node_out, node_out);
    defer target.deinit();
    var q = nodeQuad();
    q.tiled = true;
    // A window of 2 x 8 tiles over the 16 pixel node: each texel is 2 pixels wide and 1 tall.
    q.src = .{ .x = 0, .y = 0, .w = tile_w * 2, .h = tile_h * 8 };
    var got: NodePixels = undefined;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try expectTiled(&got, .{ 0, 0 });
    // The window moved by a quarter tile across and half a tile down: the pattern moves left and up.
    q.src.x = 1;
    q.src.y = 1;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try expectTiled(&got, .{ 3, 1 });
    // The same tile through the world sprite's own tile is the same pixels.
    var world: NodePixels = undefined;
    const sprite: gpu.Sprite = .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h }, .dst = .{ .x = 0, .y = 0, .w = node_out, .h = node_out }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .filter = .point, .tile = .{ .repeat = .{ 2, 8 }, .scroll = .{ 0.75, 0.5 } } };
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .world = &.{.{ .sprite = sprite }} }} });
    try target.readRgba(&world);
    try std.testing.expectEqualSlices(u8, &world, &got);
    // Linear blends across the seam: the first column reads a quarter of the last texel of the row, not a clamped edge.
    q.src.x = 0;
    q.src.y = 0;
    q.filter = .linear;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    const first = tileTexel(0, 0);
    const last = tileTexel(tile_w - 1, 0);
    for (0..3) |c| {
        const want = 0.75 * @as(f32, @floatFromInt(first[c])) + 0.25 * @as(f32, @floatFromInt(last[c]));
        try std.testing.expect(@abs(@as(f32, @floatFromInt(got[c])) - want) <= 2);
    }
    // Point and sharp draw the same pixels, because no sharp shader repeats.
    var point: NodePixels = undefined;
    q.filter = .point;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &point);
    q.filter = .sharp;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqualSlices(u8, &point, &got);
    // A tile window that is not finite fails the frame.
    q.src.w = std.math.nan(f32);
    try std.testing.expectError(error.InvalidSpriteTile, renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got));
}

test "a node filter beats the default, the layer's entry beats the node, and a node's sharp before enableSharp draws point" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer drawer.deinit();
    const atlas = tileAtlas();
    const tex = try drawer.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, node_out, node_out);
    defer target.deinit();
    // 4 x 2 texels over 10 x 5 pixels: 2.5 pixels a texel, so point and linear and sharp all differ.
    var q = nodeQuad();
    q.dst = .{ .x = 0, .y = 0, .w = 10, .h = 5 };
    var point: NodePixels = undefined;
    var linear: NodePixels = undefined;
    var got: NodePixels = undefined;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{.point}, &point);
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{.linear}, &linear);
    try std.testing.expect(!std.mem.eql(u8, &point, &linear));
    // The default is point (`Options.linear` is off); the node's own filter changes it.
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqualSlices(u8, &point, &got);
    q.filter = .linear;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqualSlices(u8, &linear, &got);
    // An entry of the layer's filter list wins over the node's.
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{.point}, &got);
    try std.testing.expectEqualSlices(u8, &point, &got);
    // A null entry leaves the node's own.
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{null}, &got);
    try std.testing.expectEqualSlices(u8, &linear, &got);
    // The node asks for sharp before `enableSharp`: it draws point, while the layer's explicit entry is an error.
    q.filter = .sharp;
    try renderNode(&drawer, &target, tex, .{ .quad = q }, &.{}, &got);
    try std.testing.expectEqualSlices(u8, &point, &got);
    try std.testing.expectError(error.SharpNotEnabled, renderNode(&drawer, &target, tex, .{ .quad = q }, &.{.sharp}, &got));
    // After `enableSharp` the same node draws sharp, even through a cached prefix built before it.
    const textures = [_]?gpu.Texture{tex};
    const commands = [_]ui.draw.Command{.{ .quad = q }};
    const layer: gpu.UiLayer = .{ .commands = &commands, .textures = &textures, .revision = 1 };
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .ui = layer }} });
    try target.readRgba(&got);
    try std.testing.expectEqualSlices(u8, &point, &got);
    try drawer.enableSharp();
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .ui = layer }} });
    try target.readRgba(&got);
    try std.testing.expect(!std.mem.eql(u8, &point, &got));
    // The filter of a node never reaches a glyph or a solid: a nine-slice takes it like a quad.
    var nine: ui.draw.NineSlice = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h }, .dst = .{ .x = 0, .y = 0, .w = 10, .h = 5 }, .border = 0.5, .dst_border = 2, .tint = q.tint, .filter = .linear };
    var nine_linear: NodePixels = undefined;
    try renderNode(&drawer, &target, tex, .{ .nine_slice = nine }, &.{}, &nine_linear);
    nine.filter = null;
    try renderNode(&drawer, &target, tex, .{ .nine_slice = nine }, &.{.linear}, &got);
    try std.testing.expectEqualSlices(u8, &nine_linear, &got);
}

test "glyph uploads taken for a frame that skips the present reach the next frame that draws" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .bitmap = .{ .width = 8, .height = 8, .layers = 1 } });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 8, 8);
    defer target.deinit();
    var font: Font = .{};
    const glyph: ui.draw.Glyph = .{ .atlas = Font.atlas_id, .mode = .bitmap, .src = Font.glyph_size, .dst = Font.glyph_size, .tint = .white };
    const commands = [_]ui.draw.Command{.{ .glyph = glyph }};
    // The engine has staged the page's pixels; `capture` (what the ui plugin does in `draw`) takes them.
    font.first = .{.{ .atlas = Font.atlas_id, .x = 0, .y = 0, .w = 8, .h = 8, .pixels = &font.coverage }};
    font.pending = true;
    const skipped: gpu.Text = .capture(font.engine());
    try std.testing.expectEqual(1, skipped.uploads.len);
    // The frame skipped its present: the engine will not hand the uploads out again, so the drawer keeps them.
    try drawer.holdText(skipped);
    // The next frame's capture is empty, and the glyph still draws.
    const next: gpu.Text = .capture(font.engine());
    try std.testing.expectEqual(0, next.uploads.len);
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .ui_commands = &commands, .text = next });
    var pixels: [8 * 8 * 4]u8 = undefined;
    try target.readRgba(&pixels);
    for (0..64) |i| try std.testing.expect(pixels[i * 4] > 200);
    // A held upload is applied once: the frame after it starts with nothing held.
    _ = try drawer.render(target, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .ui_commands = &commands, .text = next });
    try target.readRgba(&pixels);
    for (0..64) |i| try std.testing.expect(pixels[i * 4] > 200);
}

test "a tile of exactly one repeat stays a tile as it scrolls: one patched command, no rebuild" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var cached = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer cached.deinit();
    var fresh = try gpu.Drawer.init(std.testing.allocator, device, .{});
    defer fresh.deinit();
    try cached.enableSharp();
    try fresh.enableSharp();
    const atlas = tileAtlas();
    const tex = try cached.loadRgba(&atlas, tile_w, tile_h, tile_w * 4);
    defer cached.releaseTexture(tex);
    const textures = [_]?gpu.Texture{tex};
    var target = try gpu.Offscreen.init(device, node_out, node_out);
    defer target.deinit();
    const clear: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    for ([_]gpu.Filter{ .point, .sharp }) |filter| {
        var q = nodeQuad();
        q.tiled = true;
        q.filter = filter;
        var commands = [_]ui.draw.Command{.{ .quad = q }};
        var got: NodePixels = undefined;
        var want: NodePixels = undefined;
        const builds = cached.prefix_builds;
        const patches = cached.prefix_patches;
        // The window is one repeat across and down at offset 0, then moves an eighth of a tile across and a quarter of one down a frame, through a whole tile.
        for (0..10) |i| {
            commands[0].quad.src.x = @as(f32, @floatFromInt(i)) * 0.5;
            commands[0].quad.src.y = @as(f32, @floatFromInt(i)) * 0.25;
            const stats = try cached.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .revision = 100 + i, .patched = if (i == 0) null else .{ .begin = 0, .end = 1 } } }} });
            try std.testing.expectEqual(1, stats.quads);
            try target.readRgba(&got);
            _ = try fresh.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures } }} });
            try target.readRgba(&want);
            try std.testing.expectEqualSlices(u8, &want, &got);
        }
        try std.testing.expectEqual(builds + 1, cached.prefix_builds);
        try std.testing.expectEqual(patches + 9, cached.prefix_patches);
        // At offset 0 the one repeat is the texture across the node, and it repeats at the seam: linear blends in the far edge.
        commands[0].quad.src = .{ .x = 0, .y = 0, .w = tile_w, .h = tile_h };
        commands[0].quad.filter = .linear;
        _ = try fresh.render(target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures } }} });
        try target.readRgba(&want);
        const first = tileTexel(0, 0);
        const last = tileTexel(tile_w - 1, 0);
        // Only red, which does not change down the texture, so the rows blending at the top edge do not matter.
        const blend = 0.625 * @as(f32, @floatFromInt(first[0])) + 0.375 * @as(f32, @floatFromInt(last[0]));
        try std.testing.expect(@abs(@as(f32, @floatFromInt(want[0])) - blend) <= 2);
    }
}

/// A text engine with one page of 8 x 16 texels whose rows the test fills, for the held-upload tests.
const BandFont = struct {
    const atlas_id = 3;
    const page_w = 8;
    const page_h = 16;
    pixels: [page_w * page_h]u8 = @splat(0),
    staged: [1]api.Upload = undefined,
    pending: bool = false,

    fn style(_: *anyopaque, _: []const u8) api.Error!api.StyleId {
        return 0;
    }
    fn layout(_: *anyopaque, _: *const api.Request) api.Error!api.Layout {
        return .{ .id = @fromBackingInt(@intCast(0)), .metrics = .{ .w = page_w, .h = page_h, .baseline = page_h, .lines = 1 } };
    }
    fn glyphs(_: *anyopaque, _: api.LayoutId) []const api.Glyph {
        return &.{};
    }
    fn release(_: *anyopaque, _: api.LayoutId) void {}
    fn atlasInfo(_: *anyopaque, _: u16) api.AtlasInfo {
        return .{ .w = page_w, .h = page_h, .mode = .bitmap };
    }
    fn takeUploads(ptr: *anyopaque) []const api.Upload {
        const f: *BandFont = @ptrCast(@alignCast(ptr));
        if (!f.pending) return &.{};
        f.pending = false;
        return &f.staged;
    }
    fn engine(font: *BandFont) api.Engine {
        return .{ .ptr = font, .vtable = &.{ .style = style, .layout = layout, .glyphs = glyphs, .release = release, .atlasInfo = atlasInfo, .takeUploads = takeUploads } };
    }

    /// The engine writes `value` into rows `top` to `end` of its page and stages them as one upload, then the caller takes it.
    fn write(font: *BandFont, top: u32, end: u32, value: u8) gpu.Text {
        @memset(font.pixels[top * page_w .. end * page_w], value);
        font.staged = .{.{ .atlas = atlas_id, .x = 0, .y = top, .w = page_w, .h = end - top, .pixels = font.pixels[top * page_w .. end * page_w] }};
        font.pending = true;
        return .capture(font.engine());
    }
};

fn bandGlyph() ui.draw.Command {
    const src: api.Rect = .{ .x = 0, .y = 0, .w = BandFont.page_w, .h = BandFont.page_h };
    return .{ .glyph = .{ .atlas = BandFont.atlas_id, .mode = .bitmap, .src = src, .dst = src, .tint = .white } };
}

test "held glyph uploads of many skipped frames stay one page, and the next frame draws the newest rows" {
    var device = try materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counts.allocator(), device, .{ .bitmap = .{ .width = 8, .height = 16, .layers = 1 } });
    defer drawer.deinit();
    var reference = try gpu.Drawer.init(std.testing.allocator, device, .{ .bitmap = .{ .width = 8, .height = 16, .layers = 1 } });
    defer reference.deinit();
    var target = try gpu.Offscreen.init(device, 8, 16);
    defer target.deinit();
    var font: BandFont = .{};
    var ref_font: BandFont = .{};
    const commands = [_]ui.draw.Command{bandGlyph()};
    const clear: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    // Two thousand skipped frames, each rewriting a band that overlaps or touches the last one: they join into one.
    var warm_allocs: usize = 0;
    for (0..2000) |i| {
        if (i == 100) warm_allocs = counts.alloc_index + counts.resize_index;
        const top: u32 = @intCast((i * 3) % 12);
        try drawer.holdText(font.write(top, top + 4, @intCast(40 + i % 200)));
        try std.testing.expect(drawer.queued.items.len <= 2);
        try std.testing.expect(drawer.upload_pixels.items.len <= BandFont.page_w * BandFont.page_h);
    }
    // Once the first hundred frames have grown the buffers, a skipped frame allocates nothing.
    try std.testing.expectEqual(warm_allocs, counts.alloc_index + counts.resize_index);
    drawer.queued.clearRetainingCapacity();
    drawer.upload_pixels.clearRetainingCapacity();
    font.pixels = @splat(0);
    // Bands that overlap join with the newer rows on top; a band apart stays apart until one touches both.
    try drawer.holdText(font.write(0, 6, 10));
    try drawer.holdText(font.write(4, 10, 20));
    try std.testing.expectEqual(1, drawer.queued.items.len);
    try drawer.holdText(font.write(12, 16, 30));
    try std.testing.expectEqual(2, drawer.queued.items.len);
    try drawer.holdText(font.write(10, 12, 40));
    try std.testing.expectEqual(1, drawer.queued.items.len);
    try std.testing.expectEqual(BandFont.page_w * BandFont.page_h, drawer.upload_pixels.items.len);
    // The frame that draws takes nothing new, and shows rows 0..3 as 10, 4..9 as 20, 10..11 as 40 and 12..15 as 30.
    _ = try drawer.render(target, .{ .clear = clear, .ui_commands = &commands, .text = .capture(font.engine()) });
    var got: [8 * 16 * 4]u8 = undefined;
    try target.readRgba(&got);
    // The same page uploaded whole on one frame is the picture it must give.
    ref_font.pixels = font.pixels;
    ref_font.staged = .{.{ .atlas = BandFont.atlas_id, .x = 0, .y = 0, .w = BandFont.page_w, .h = BandFont.page_h, .pixels = &ref_font.pixels }};
    ref_font.pending = true;
    _ = try reference.render(target, .{ .clear = clear, .ui_commands = &commands, .text = .capture(ref_font.engine()) });
    var want: [8 * 16 * 4]u8 = undefined;
    try target.readRgba(&want);
    try std.testing.expectEqualSlices(u8, &want, &got);
    // And the rows really are the four values: brighter further down the list 10 < 20 < 40, with 30 in between.
    const red = struct {
        fn row(pixels: *const [8 * 16 * 4]u8, y: usize) u8 {
            return pixels[y * 8 * 4];
        }
    };
    try std.testing.expect(red.row(&got, 0) < red.row(&got, 5));
    try std.testing.expect(red.row(&got, 5) < red.row(&got, 13));
    try std.testing.expect(red.row(&got, 13) < red.row(&got, 10));
}
