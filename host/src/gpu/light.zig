//! 2D lighting: quality tiers, light descriptions and the low-resolution light target.
//! The drawer owns the target and the passes (docs/host.md, "2D lighting"); a game sets a `Config` once, hands the drawer a
//! `Layer.lights` inside a `post_world` ... `post` bracket (layers before it are lit, layers after it emissive), and fills the light arrays each frame.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const draw = host.ui.draw;
const batch = @import("batch.zig");
const dev = @import("device.zig");
const materials = @import("materials.zig");
const post = @import("post.zig");
const hooklight = @import("hooklight.zig");

pub const Texture = batch.Texture;

/// A lighting tier: the light target's size relative to the world target, how many lights draw, and whether normal-mapped
/// materials are allowed. The table is in docs/host.md and is provisional until it is measured on a low-end device.
pub const Quality = enum {
    /// No lighting: `Layer.lights` is a no-op, no target or pass exists, output is unchanged.
    off,
    low,
    medium,
    high,
};

/// A tier with optional overrides.
pub const Config = struct {
    quality: Quality = .medium,
    /// Light target size as a fraction of the world target (0.125 to 1). Null takes the tier's.
    scale: ?f32 = null,
    /// Lights drawn per frame (point and sprite together); the rest are dropped and counted. Null takes the tier's.
    max_lights: ?u16 = null,
    /// Whether the normal-mapped material may be used (`Drawer.normalMapsOn`). Null takes the tier's.
    normal_maps: ?bool = null,

    pub const Resolved = struct { scale: f32, max_lights: u16, normal_maps: bool };

    /// The most lights any tier or override allows (one run and four vertices each in the drawer's batch).
    pub const hard_max_lights: u16 = 1024;

    pub fn resolve(config: Config) Resolved {
        var out: Resolved = switch (config.quality) {
            .off => .{ .scale = 1, .max_lights = 0, .normal_maps = false },
            .low => .{ .scale = 0.25, .max_lights = 32, .normal_maps = false },
            .medium => .{ .scale = 0.5, .max_lights = 64, .normal_maps = false },
            .high => .{ .scale = 0.5, .max_lights = 128, .normal_maps = true },
        };
        if (config.scale) |scale| out.scale = if (std.math.isNan(scale)) out.scale else std.math.clamp(scale, 0.125, 1);
        if (config.max_lights) |n| out.max_lights = @min(n, hard_max_lights);
        if (config.normal_maps) |on| out.normal_maps = on;
        if (config.quality == .off) out.max_lights = 0;
        return out;
    }

    pub fn active(config: Config) bool {
        return config.quality != .off;
    }
};

/// The tier a game gets without choosing one: the post tier for this GPU name (`post.pickQuality`), so a software
/// rasterizer and the older Mali and Adreno parts get `low`, current mobile GPUs `medium`, desktop GPUs `high`.
/// **Provisional**: no device has priced a lighting pass yet.
pub fn pickQuality(gpu_name: []const u8) Quality {
    return switch (post.pickQuality(gpu_name)) {
        .off => .off,
        .low => .low,
        .medium => .medium,
        .high => .high,
    };
}

/// A radial light: additive colour that falls from `colour * intensity` at the centre to nothing at `radius`.
pub const PointLight = struct {
    pub const tune = .{
        .pos = .skip,
        .radius = .skip,
        .color = .color,
        .intensity = .{ .min = 0, .max = 32, .step = 0.05 },
        .falloff = .{ .min = 0, .max = 16, .step = 0.1 },
    };

    /// Centre and radius in layer units (`LightLayer.origin` and `scale` map them to target pixels).
    pos: [2]f32,
    radius: f32,
    color: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    /// Multiplies the colour before it is added; the light target is RGBA8, so the sum of all lights clamps at 1, unless the world is HDR (post `Config.hdr`): then the target is RGBA16F and a sum above 1 brightens.
    intensity: f32 = 1,
    /// Exponent of the falloff `(1 - d / radius) ^ falloff`: 0 is a flat disc, 1 a cone, 2 (default) a soft glow, larger
    /// values a tight hot core.
    falloff: f32 = 2,
};

/// Any texture or sprite region drawn additively into the light target: a cookie (a window's shaft, a lantern shape, a
/// beam). Rotation turns it about its centre.
pub const SpriteLight = struct {
    texture: Texture,
    /// Page of an array texture, like `Sprite.layer`.
    layer: u16 = 0,
    /// Source rectangle in texels.
    src: draw.Rect,
    /// Centre and size in layer units.
    pos: [2]f32,
    size: [2]f32,
    rotation: f32 = 0,
    /// Only `color.rgb` and `intensity` scale a sprite light, as for a point light; `color.a` is ignored and the cookie's own
    /// alpha is its mask (the texel's rgb times its alpha), or, with `premultiplied`, its rgb alone.
    color: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    intensity: f32 = 1,
    /// The cookie's texels are premultiplied by their alpha.
    premultiplied: bool = false,
};

/// The lights of one post bracket. Plain data: the game fills the arrays each frame (the drawer copies what it needs
/// while the frame is prepared and keeps no reference).
pub const Layer = struct {
    pub const tune = .{
        .ambient = .color,
        .point = .skip,
        .sprites = .skip,
        .contributors = .skip,
        .origin = .skip,
        .scale = .skip,
    };

    /// The light target is cleared to this each frame: the light that reaches everything. Black is full darkness, white
    /// leaves the world as it is.
    ambient: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    point: []const PointLight = &.{},
    sprites: []const SpriteLight = &.{},
    contributors: []const hooklight.LightContributor = &.{},
    /// Layer units to target pixels: pixel = origin + p * scale, the camera of `SpriteLayer` and `ParticleLayer`.
    origin: [2]f32 = .{ 0, 0 },
    scale: f32 = 1,
};

/// What the drawer recorded about the frame's lights: the stats and the digest read it.
pub const Frame = struct {
    ambient: draw.Color,
    /// Lights that drew (on screen and valid), and lights over the tier's cap that were dropped.
    point: u32,
    sprites: u32,
    dropped: u32,
};

/// Layout of the 64-byte parameter block of `shaders/custom/lit-normal.frag` (the normal-mapped material).
pub const NormalLights = extern struct {
    /// Up to three lights: x, y in target pixels, z radius in whole target pixels plus falloff / 16 (falloff in quarter
    /// steps), w weight (intensity times luminance).
    light: [3][4]f32 = @splat(.{ 0, 0, 1, 0 }),
    /// x unused, y: ambient weight (ambient luminance), z: strength of the normal (0 flat, 1 full), w unused.
    shape: [4]f32 = .{ 2, 0, 1, 0 },
};

comptime {
    std.debug.assert(@sizeOf(NormalLights) == 64);
}

fn luminance(c: draw.Color) f32 {
    const r: f32 = @floatFromInt(c.r);
    const g: f32 = @floatFromInt(c.g);
    const b: f32 = @floatFromInt(c.b);
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
}

/// The three lights of `layer` that reach `at` (layer units: the sprite's position) most strongly, strongest first, as the
/// normal-mapped material's parameters. Pick them before the frame is drawn (they are plain data in a `Material`). The
/// lights are carried to world-target pixels exactly as the drawer does (`layer.origin` and `layer.scale`), since the
/// shader compares them with `gl_FragCoord`; that equals the layer's pixels while the post world target has scale 1 (the
/// default at every tier; a `post` `Config.scale` below 1 or an offscreen target changes the space and is not handled).
/// Each light keeps its own falloff: radius (whole pixels, up to 4095) and falloff (quarter steps up to 15.75) share one
/// float, `radius + falloff / 16`, so the block stays 64 bytes.
pub fn nearestLights(layer: Layer, at: [2]f32, strength: f32) NormalLights {
    var out: NormalLights = .{};
    var best: [3]f32 = @splat(0);
    for (layer.point) |l| {
        if (!(l.radius > 0) or !std.math.isFinite(l.radius) or !std.math.isFinite(l.pos[0]) or !std.math.isFinite(l.pos[1])) continue;
        const dx = l.pos[0] - at[0];
        const dy = l.pos[1] - at[1];
        const d = @sqrt(dx * dx + dy * dy);
        if (d >= l.radius) continue;
        const falloff = std.math.clamp(l.falloff, 0, 15.75);
        const weight = std.math.pow(f32, 1 - d / l.radius, falloff) * l.intensity * luminance(l.color);
        // Insert into the sorted top three.
        var slot: usize = 3;
        for (best, 0..) |b, i| if (weight > b) {
            slot = i;
            break;
        };
        if (slot == 3) continue;
        var i: usize = 2;
        while (i > slot) : (i -= 1) {
            best[i] = best[i - 1];
            out.light[i] = out.light[i - 1];
        }
        best[slot] = weight;
        const radius = std.math.clamp(@round(l.radius * layer.scale), 1, 4095);
        const quarter = @round(falloff * 4);
        out.light[slot] = .{
            layer.origin[0] + l.pos[0] * layer.scale,
            layer.origin[1] + l.pos[1] * layer.scale,
            radius + quarter / 64,
            l.intensity * luminance(l.color),
        };
    }
    out.shape = .{ 0, luminance(layer.ambient), std.math.clamp(strength, 0, 1), 0 };
    return out;
}

/// The material of a normal-mapped sprite (registered with `Drawer.registerMaterial` from `host.shaders.lit_normal`; a game draws the default material
/// when `Drawer.normalMapsOn` is false).
pub fn normalMaterial(id: materials.MaterialId, lights: NormalLights, normal_map: Texture) materials.Material {
    return materials.Material.custom(id, lights, 0, normal_map);
}

/// The size of the light target for a world target of `w` x `h`.
pub fn targetSize(config: Config, w: u32, h: u32) [2]u32 {
    const scale = config.resolve().scale;
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    return .{ @max(1, @as(u32, @intFromFloat(@round(fw * scale)))), @max(1, @as(u32, @intFromFloat(@round(fh * scale)))) };
}

/// The drawer's lighting state: the configuration and the light target, created and resized only at a frame boundary
/// (`Drawer.ensurePost`).
pub const State = struct {
    enabled: bool = false,
    config: Config = .{},
    target: ?*sdl.SDL_GPUTexture = null,
    width: u32 = 0,
    height: u32 = 0,
    /// The target is RGBA16F (the world target is: the sum of the lights is not clamped at 1, so lights brighten).
    hdr: bool = false,
    /// Targets created over the drawer's life (a resize or a tier change shows here).
    created: u32 = 0,

    pub fn on(state: State) bool {
        return state.enabled and state.config.active();
    }

    pub fn release(state: *State, device: dev.Device) void {
        if (state.target) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        state.target = null;
        state.width = 0;
        state.height = 0;
        state.hdr = false;
    }

    /// Makes the target match the config for a world target of `world_w` x `world_h`; does nothing when it already does.
    /// Creates a texture: call it outside the compose window or inside a `Boundary`.
    pub fn ensure(state: *State, device: dev.Device, world_w: u32, world_h: u32, hdr: bool) !void {
        const size = targetSize(state.config, world_w, world_h);
        if (state.target != null and state.width == size[0] and state.height == size[1] and state.hdr == hdr) return;
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        const next = try device.image(size[0], size[1], 1, State.format(hdr), usage, false);
        state.release(device);
        state.target = next;
        state.width = size[0];
        state.height = size[1];
        state.hdr = hdr;
        state.created += 1;
    }

    /// The light target's format: RGBA16F with an HDR world, else RGBA8.
    pub fn format(hdr: bool) sdl.SDL_GPUTextureFormat {
        return if (hdr) post.hdr_format else dev.rgba;
    }

    /// GPU memory of the target now.
    pub fn bytes(state: State) u64 {
        if (state.target == null) return 0;
        return dev.textureBytes(state.width, state.height, 1, 1, State.format(state.hdr));
    }
};

test "tier resolution" {
    const off = (Config{ .quality = .off }).resolve();
    try std.testing.expectEqual(@as(u16, 0), off.max_lights);
    const low = (Config{ .quality = .low }).resolve();
    try std.testing.expectEqual(@as(f32, 0.25), low.scale);
    try std.testing.expectEqual(@as(u16, 32), low.max_lights);
    try std.testing.expect(!low.normal_maps);
    const medium = (Config{ .quality = .medium }).resolve();
    try std.testing.expectEqual(@as(f32, 0.5), medium.scale);
    try std.testing.expectEqual(@as(u16, 64), medium.max_lights);
    try std.testing.expect(!medium.normal_maps);
    const high = (Config{ .quality = .high }).resolve();
    try std.testing.expectEqual(@as(u16, 128), high.max_lights);
    try std.testing.expect(high.normal_maps);
    const custom = (Config{ .quality = .low, .scale = 5, .max_lights = 60000, .normal_maps = true }).resolve();
    try std.testing.expectEqual(@as(f32, 1), custom.scale);
    try std.testing.expectEqual(Config.hard_max_lights, custom.max_lights);
    try std.testing.expect(custom.normal_maps);
    try std.testing.expectEqual(@as(f32, 0.125), (Config{ .scale = 0 }).resolve().scale);
    // Off stays off whatever the overrides say.
    try std.testing.expectEqual(@as(u16, 0), (Config{ .quality = .off, .max_lights = 9 }).resolve().max_lights);
}

test "target sizes" {
    try std.testing.expectEqual([2]u32{ 270, 600 }, targetSize(.{ .quality = .low }, 1080, 2400));
    try std.testing.expectEqual([2]u32{ 540, 1200 }, targetSize(.{ .quality = .medium }, 1080, 2400));
    try std.testing.expectEqual([2]u32{ 1, 1 }, targetSize(.{ .quality = .low }, 1, 1));
    try std.testing.expectEqual(@as(u64, 270 * 600 * 4), (State{ .target = @ptrFromInt(1), .width = 270, .height = 600 }).bytes());
}

test "default tier follows the post pick" {
    try std.testing.expectEqual(Quality.low, pickQuality("llvmpipe (LLVM 19.1.7, 256 bits)"));
    try std.testing.expectEqual(Quality.low, pickQuality("Mali-G52 MC2"));
    try std.testing.expectEqual(Quality.medium, pickQuality("Mali-G610 MC6"));
    try std.testing.expectEqual(Quality.medium, pickQuality("Adreno (TM) 740"));
    try std.testing.expectEqual(Quality.high, pickQuality("NVIDIA GeForce RTX 3060"));
    try std.testing.expectEqual(Quality.medium, pickQuality("Mystery GPU"));
}

test "the nearest three lights fill the normal material's block, strongest first, in target pixels" {
    const white: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const lights = [_]PointLight{
        .{ .pos = .{ 100, 0 }, .radius = 50 },
        .{ .pos = .{ 10, 0 }, .radius = 50, .intensity = 0.5 },
        .{ .pos = .{ 20, 0 }, .radius = 50, .falloff = 1.5 },
        .{ .pos = .{ 5, 0 }, .radius = 50 },
        .{ .pos = .{ 400, 0 }, .radius = 10 },
    };
    const block = nearestLights(.{ .ambient = white, .point = &lights }, .{ 0, 0 }, 1);
    try std.testing.expectEqual(@as(f32, 5), block.light[0][0]);
    try std.testing.expectEqual(@as(f32, 20), block.light[1][0]);
    try std.testing.expectEqual(@as(f32, 10), block.light[2][0]);
    try std.testing.expectEqual(@as(f32, 0.5), block.light[2][3]);
    try std.testing.expectEqual(@as(f32, 1), block.shape[1]);
    // Each light's own radius and falloff are packed together.
    try std.testing.expectEqual(@as(f32, 50 + 8.0 / 64.0), block.light[0][2]);
    try std.testing.expectEqual(@as(f32, 50 + 6.0 / 64.0), block.light[1][2]);
    // The layer's camera carries them to target pixels.
    const moved = nearestLights(.{ .ambient = white, .point = &lights, .origin = .{ 7, 3 }, .scale = 2 }, .{ 0, 0 }, 1);
    try std.testing.expectEqual(@as(f32, 17), moved.light[0][0]);
    try std.testing.expectEqual(@as(f32, 3), moved.light[0][1]);
    try std.testing.expectEqual(@as(f32, 100 + 8.0 / 64.0), moved.light[0][2]);
}
