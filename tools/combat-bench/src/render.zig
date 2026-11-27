//! The two ways to run a frame through GabKit's SDL host drawer: headless (the CPU half only, no GPU or window) and
//! offscreen on a real adapter (fence-timed, 600 x 960).
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const graphics = @import("draw.zig");
const Allocator = std.mem.Allocator;

/// `quads`, `draws` and `vertices` mean the same on both paths: quads and vertices the batch holds plus instances,
/// and the draw calls issued (or, headless, the ones the host would issue).
pub const Stats = gpu.Stats;

pub const Adapter = struct {
    name: [:0]const u8,
    /// llvmpipe and lavapipe: correct, but their timing says nothing about a phone or desktop GPU.
    software: bool,
};

pub const Renderer = struct {
    a: Allocator,
    io: std.Io,
    /// Exactly one of `fake` (headless) and `live` is set.
    fake: ?gpu.HeadlessDrawer = null,
    live: ?Live = null,
    owned: std.ArrayList(gpu.Texture) = .empty,

    const Live = struct { device: gpu.Device, drawer: gpu.Drawer, target: gpu.Offscreen, owns_device: bool = true };

    /// Heap allocated: the loaders handed out below point back at it.
    pub fn headless(a: Allocator, io: std.Io) !*Renderer {
        const self = try a.create(Renderer);
        errdefer a.destroy(self);
        self.* = .{ .a = a, .io = io, .fake = try gpu.HeadlessDrawer.init(a, options) };
        return self;
    }

    /// Opens the default adapter with no window. The renderer owns the device.
    pub fn offscreen(a: Allocator, io: std.Io) !*Renderer {
        _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
        if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
        var device = try gpu.Device.init();
        errdefer device.deinit();
        const self = try onDevice(a, io, device);
        self.live.?.owns_device = true;
        return self;
    }

    /// A drawer and a 600 x 960 canvas on a device owned elsewhere: the window's device for the interactive modes
    /// (where `present` letterboxes the canvas), or the one `offscreen` opened for a second game.
    pub fn onDevice(a: Allocator, io: std.Io, device: gpu.Device) !*Renderer {
        const self = try a.create(Renderer);
        errdefer a.destroy(self);
        var drawer = try gpu.Drawer.init(a, device, options);
        errdefer drawer.deinit();
        const target = try gpu.Offscreen.init(device, graphics.width, graphics.height);
        self.* = .{ .a = a, .io = io, .live = .{ .device = device, .drawer = drawer, .target = target, .owns_device = false } };
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        const a = self.a;
        if (self.live) |*live| {
            live.drawer.wait() catch {};
            for (self.owned.items) |texture| live.drawer.releaseTexture(texture);
            live.target.deinit();
        }
        self.owned.deinit(a);
        if (self.fake) |*fake| fake.deinit();
        if (self.live) |*live| {
            live.drawer.deinit();
            if (live.owns_device) live.device.deinit();
        }
        a.destroy(self);
    }

    const options: gpu.Options = .{ .linear = true };

    pub fn adapter(self: *const Renderer) ?Adapter {
        const live = self.live orelse return null;
        const name = std.mem.span(live.device.name());
        return .{ .name = name, .software = isSoftware(name) };
    }

    /// Turns on sprite materials (pipelines are built here, before any frame).
    pub fn enableMaterials(self: *Renderer) !void {
        if (self.live) |*live| try live.drawer.enableMaterials() else try self.fake.?.enableMaterials();
    }

    /// Turns on post-processing at a tier (pipelines are built here, before any frame; the targets follow with the
    /// first frame).
    pub fn enablePost(self: *Renderer, quality: gpu.PostQuality) !void {
        if (self.live) |*live| try live.drawer.enablePost(.{ .quality = quality }) else try self.fake.?.enablePost(.{ .quality = quality });
    }

    /// Turns on 2D lighting at a tier (the light target follows with the first frame). Without `enablePost` the frame's
    /// post bracket then has a world target and a composite that applies no effect.
    pub fn enableLighting(self: *Renderer, quality: gpu.LightQuality) !void {
        if (self.live) |*live| try live.drawer.enableLighting(.{ .quality = quality }) else try self.fake.?.enableLighting(.{ .quality = quality });
    }

    /// Texture for raw RGBA pixels. Headless, only the size is kept.
    pub fn loadRgba(self: *Renderer, pixels: []const u8, w: u32, h: u32) !gpu.Texture {
        const texture = if (self.live) |*live| try live.drawer.loadRgba(pixels, w, h, w * 4) else self.fake.?.texture(w, h);
        try self.owned.append(self.a, texture);
        return texture;
    }

    /// Texture for a PNG on disk. Headless, only the size is read.
    pub fn load(self: *Renderer, path: []const u8) !gpu.Texture {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(64 * 1024 * 1024));
        defer self.a.free(bytes);
        const texture = if (self.live) |*live| try live.drawer.loadImage(bytes, .{}) else blk: {
            const size = try pngSize(bytes);
            break :blk self.fake.?.texture(size[0], size[1]);
        };
        try self.owned.append(self.a, texture);
        return texture;
    }

    /// Loads `assets/hud/<path>`, where the baked HUD keeps its textures.
    pub fn hudTextures(self: *Renderer) HudTextures {
        return .{ .renderer = self };
    }

    pub const HudTextures = struct {
        renderer: *Renderer,

        pub fn load(self: HudTextures, path: []const u8) !gpu.Texture {
            var buffer: [256]u8 = undefined;
            return self.renderer.load(try std.fmt.bufPrint(&buffer, "assets/hud/{s}", .{path}));
        }
    };

    /// One frame. Offscreen it returns after the GPU has finished it, so the caller's clock covers CPU and GPU.
    pub fn render(self: *Renderer, frame: gpu.Frame) !Stats {
        if (self.live) |*live| {
            const stats = try live.drawer.render(live.target, frame);
            try live.drawer.wait();
            return stats;
        }
        return self.fake.?.prepare(graphics.width, graphics.height, frame);
    }

    /// Digest of the frame `render` last prepared, the same function on both paths (`Drawer.frameDigest`).
    pub fn frameDigest(self: *const Renderer) u64 {
        if (self.live) |*live| return live.drawer.frameDigest();
        return self.fake.?.digest();
    }

    /// Draws the canvas into the window, letterboxed and scaled to fit.
    pub fn present(self: *Renderer, win: *sdl.SDL_Window, size: [2]f32, frame: gpu.Frame) !void {
        const live = &(self.live orelse return error.NoGpu);
        _ = try live.drawer.render(live.target, frame);
        const fit = Fit.of(size);
        const full = graphics.rect(0, 0, graphics.width, graphics.height);
        const canvas = [_]gpu.World{.{ .sprite = .{
            .texture = live.target.asTexture(),
            .src = full,
            .dst = graphics.rect(fit.ox, fit.oy, graphics.width * fit.scale, graphics.height * fit.scale),
            .tint = graphics.white,
            .blend = .replace,
            .filter = .linear,
        } }};
        const layers = [_]gpu.Layer{.{ .world = &canvas }};
        _ = try live.drawer.present(win, .{ .layers = &layers });
    }

    /// Writes the last rendered frame. Offscreen only.
    pub fn shot(self: *Renderer, path: [:0]const u8) !void {
        const live = &(self.live orelse return error.NoGpu);
        try live.target.writePng(self.a, path);
    }
};

/// The letterbox of the canvas in a window of this many pixels.
pub const Fit = struct {
    scale: f32,
    ox: f32,
    oy: f32,

    pub fn of(size: [2]f32) Fit {
        const scale = @min(size[0] / graphics.width, size[1] / graphics.height);
        return .{ .scale = scale, .ox = (size[0] - graphics.width * scale) / 2, .oy = (size[1] - graphics.height * scale) / 2 };
    }

    pub fn canvas(self: Fit, x: f32, y: f32) [2]f32 {
        return .{ (x - self.ox) / self.scale, (y - self.oy) / self.scale };
    }
};

fn isSoftware(name: []const u8) bool {
    for ([_][]const u8{ "llvmpipe", "lavapipe", "SwiftShader", "Software" }) |needle| {
        if (std.ascii.findIgnoreCase(name, needle) != null) return true;
    }
    return false;
}

fn pngSize(bytes: []const u8) !struct { u32, u32 } {
    const signature = "\x89PNG\r\n\x1a\n";
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], signature) or !std.mem.eql(u8, bytes[12..16], "IHDR")) return error.NotPng;
    return .{ std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big) };
}

test "the letterbox maps window points back to the canvas" {
    const fit = Fit.of(.{ 1200, 1920 });
    try std.testing.expectEqual(@as(f32, 2), fit.scale);
    const p = fit.canvas(600, 960);
    try std.testing.expectEqual(@as(f32, 300), p[0]);
    try std.testing.expectEqual(@as(f32, 480), p[1]);
    const wide = Fit.of(.{ 1600, 960 });
    try std.testing.expectEqual(@as(f32, 500), wide.ox);
}

test "png size comes from the header" {
    const bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x02\x58\x00\x00\x03\xc0";
    const size = try pngSize(bytes);
    try std.testing.expectEqual(@as(u32, 600), size[0]);
    try std.testing.expectEqual(@as(u32, 960), size[1]);
}

test "software adapters are recognised by name" {
    try std.testing.expect(isSoftware("llvmpipe (LLVM 19.1.7, 256 bits)"));
    try std.testing.expect(!isSoftware("NVIDIA GeForce RTX 3060"));
}
