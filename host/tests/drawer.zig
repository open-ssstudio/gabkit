const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const api = ui.text_api;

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
        count(size);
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

    fn atlasInfo(_: *anyopaque, _: u16) api.AtlasInfo {
        return .{ .w = 8, .h = 8, .mode = .bitmap };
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
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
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
    try std.testing.expectError(error.BadScissor, drawer.render(target, .{
        .ui_commands = &.{.scissor_pop},
        .text = .{ .engine = engine, .uploads = uploads },
    }));
    @memset(&font.coverage, 0);
    try std.testing.expectEqual(0, engine.takeUploads().len);
    _ = try drawer.render(target, .{ .ui_commands = original });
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
        .ui_commands = &growth_commands,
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

    try checkWarmShapedFrames(device, target);
}

fn checkWarmShapedFrames(device: gpu.Device, target: gpu.Offscreen) !void {
    var ui_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var engine_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer_counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(drawer_counts.allocator(), device, .{});
    defer drawer.deinit();
    var shaped = try host.text.Engine.init(engine_counts.allocator(), .failing, .{});
    defer shaped.deinit();
    _ = try shaped.addStyle(.{ .name = "fixture", .fonts = host.text.bundled_fonts[0..1], .size = 12, .mode = .bitmap });
    const engine = shaped.apiEngine();
    const view: ui.tree.Tree.View = .{ .reference = .{ 32, 32 }, .pixels = .{ 32, 32 } };
    var tree = try ui.tree.Tree.init(ui_counts.allocator(), scroll_model, "Screen", engine);
    defer tree.deinit();
    var cache = ui.emit.Cache.init(ui_counts.allocator());
    defer cache.deinit();
    const scroll = tree.find("Scroll").?;
    const label = tree.find("Scroll/Label").?;
    const below: gpu.World = .{ .solid = .{ .dst = .{ .x = 30, .y = 30, .w = 2, .h = 2 }, .tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } };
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
                try tree.set(scroll, .y, if (i % 2 == 0) 1 else 2);
                if (rich) {
                    const styles: []const ui.text_api.RichStyle = if (i % 2 == 0)
                        &.{.{ .bold = true, .underline = true, .link = 1 }}
                    else
                        &.{.{ .italic = true, .underline = true, .link = 1, .tint = .{ 255, 192, 64, 255 } }};
                    try tree.setRich(label, .{
                        .text = if (i % 2 == 0) "B" else "A",
                        .attrs = .{ .runs = &.{.{ .cp_start = 0, .cp_end = 1, .style_id = 0 }}, .styles = styles },
                        .links = &.{"details"},
                        .slots = &.{},
                    });
                } else {
                    try tree.set(label, .text, .{ .literal = if (i % 2 == 0) "B" else "A" });
                }
                _ = try ui.layout.ensure(&tree, view);
                const emitted = (try cache.get(&tree)).list;
                const update = engine.takeUploads();
                uploads_seen += update.len;
                const stats = try drawer.render(target, .{
                    .below_ui = &.{below},
                    .ui_commands = emitted.commands,
                    .text = .{ .engine = engine, .uploads = update },
                });
                try std.testing.expectEqual(if (rich) @as(usize, 3) else 2, stats.quads);
                try std.testing.expectEqual(if (rich) @as(usize, 3) else 2, stats.draws);
            }
            try drawer.wait();
            if (phase == 0) {
                try std.testing.expect(uploads_seen > 0);
            } else {
                try std.testing.expectEqual(0, uploads_seen);
                const actual_engine_bytes = engine_counts.allocated_bytes - engine_bytes;
                const actual_ui_bytes = ui_counts.allocated_bytes - ui_bytes;
                const actual_drawer_bytes = drawer_counts.allocated_bytes - drawer_bytes;
                const allocs = Memory.calls.load(.monotonic) - sdl_calls;
                const bytes = Memory.bytes.load(.monotonic) - sdl_bytes;
                std.debug.print("{s} text and scroll, {d} measured frames: UI {d} B, text engine {d} B, drawer {d} B, SDL {d} allocation calls and {d} requested bytes\n", .{ if (rich) "Rich" else "Plain", frames, actual_ui_bytes, actual_engine_bytes, actual_drawer_bytes, allocs, bytes });
                try std.testing.expectEqual(0, actual_ui_bytes);
                try std.testing.expectEqual(0, actual_engine_bytes);
                try std.testing.expectEqual(0, actual_drawer_bytes);
                try std.testing.expectEqual(0, allocs);
            }
        }
    }
}
