//! Post-processing: quality tiers, effect parameters, the world render target and the bloom chain's textures.
//! The drawer owns all of it (docs/host.md, "Render targets and post-processing"); a game sets a `Config` once, hands
//! the drawer `Layer.post_world` / `Layer.post` around its world layers and fills a `Params` each frame.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const draw = host.ui.draw;
const batch = @import("batch.zig");
const dev = @import("device.zig");
const hookpost = @import("hookpost.zig");
const bloom_effect = @import("defaults/bloom.zig");
const hostlog = @import("../log.zig");

pub const Texture = batch.Texture;

/// Levels the built-in bloom can have at most.
pub const max_mips = bloom_effect.max_mips;
/// Size of bloom level `i` for a world target of `w` x `h`: half per level, rounded up, at least 1.
pub const mipSize = bloom_effect.mipSize;

/// A quality tier: bloom depth and which effects run (the world target is the drawable's size at every tier; `Config.scale`
/// changes that). The table is in docs/host.md and is provisional until it is measured on a low-end device.
pub const Quality = enum {
    /// No post at all: `post_world` and `post` are no-ops, no pass or target exists, output is unchanged.
    off,
    low,
    medium,
    high,
};

/// Which effects run. `grain`, `posterize` and `tonemap` (exposure and the tonemap) default to on because they are neutral
/// until the frame's `Params` ask for them; the first four default to off like they always did.
pub const Effects = packed struct {
    bloom: bool = false,
    grade: bool = false,
    vignette: bool = false,
    flash: bool = false,
    grain: bool = true,
    posterize: bool = true,
    tonemap: bool = true,
};

/// A tier with optional overrides.
pub const Config = struct {
    quality: Quality = .medium,
    /// World target size as a fraction of the drawable (0.25 to 1). Null takes the tier's.
    scale: ?f32 = null,
    /// Bloom levels, 0 to `max_mips`; 0 turns bloom off. Null takes the tier's.
    bloom_mips: ?u8 = null,
    /// Null takes the tier's.
    effects: ?Effects = null,
    /// HDR (docs/host.md "HDR"): the world target and the bloom levels are RGBA16F, so values above 1 (lights that brighten,
    /// stacked additive sprites) survive until the tonemap. Only the `medium` and `high` tiers run it (`low` drops it, like it
    /// drops bloom); a GPU that cannot render to and sample RGBA16F falls back to RGBA8 (`Drawer.hdrActive`). Off: the RGBA8
    /// path, byte-identical to before.
    hdr: bool = false,
    /// Pixel-art mode: the world target is this many pixels tall (the width follows the drawable's aspect) and an extra
    /// resolve pass runs the chain at that size before a sharp-bilinear upscale. 0 is off; 16 to 8192. Needs
    /// `scale` unset, and does nothing when the drawable is not taller than this (`pixelArt`).
    pixel_height: u32 = 0,

    pub const Resolved = struct { scale: f32, mips: u8, effects: Effects, hdr: bool = false, pixel_height: u32 = 0 };

    pub const min_pixel_height: u32 = 16;
    pub const max_pixel_height: u32 = 8192;

    /// `error.InvalidPostConfig` for a pixel height out of range or given together with `scale`.
    pub fn validate(config: Config) !void {
        if (config.pixel_height == 0) return;
        if (config.pixel_height < min_pixel_height or config.pixel_height > max_pixel_height) return error.InvalidPostConfig;
        if (config.scale != null) return error.InvalidPostConfig;
    }

    pub fn resolve(config: Config) Resolved {
        const tier: Resolved = switch (config.quality) {
            .off => .{ .scale = 1, .mips = 0, .effects = .{ .grain = false, .posterize = false, .tonemap = false } },
            // Every tier draws the world at the drawable's size: a smaller target makes sprite worlds visibly soft. A
            // game that wants one sets `Config.scale` or `pixel_height`.
            .low => .{ .scale = 1, .mips = 0, .effects = .{ .grade = true, .vignette = true, .flash = true, .grain = false } },
            .medium => .{ .scale = 1, .mips = 3, .effects = .{ .bloom = true, .grade = true, .vignette = true, .flash = true } },
            .high => .{ .scale = 1, .mips = 5, .effects = .{ .bloom = true, .grade = true, .vignette = true, .flash = true } },
        };
        var out = tier;
        if (config.scale) |scale| out.scale = std.math.clamp(scale, 0.25, 1);
        if (config.bloom_mips) |mips| out.mips = @min(mips, max_mips);
        if (config.effects) |effects| out.effects = effects;
        if (out.mips == 0) out.effects.bloom = false;
        out.hdr = config.hdr and (config.quality == .medium or config.quality == .high);
        out.pixel_height = if (config.quality == .off) 0 else config.pixel_height;
        return out;
    }

    pub fn active(config: Config) bool {
        return config.quality != .off;
    }
};

/// The first run of decimal digits at or after `from` in `text`, as a number; null if there is none.
fn numberFrom(text: []const u8, from: usize) ?u32 {
    var i = from;
    while (i < text.len and !std.ascii.isDigit(text[i])) i += 1;
    if (i == text.len) return null;
    var value: u32 = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) value = value *| 10 +| (text[i] - '0');
    return value;
}

/// The tier a game gets without choosing one. SDL exposes no GPU memory or tier query, so this reads the device name
/// and parses model numbers; **the mapping is provisional** until it is checked against measured devices:
///
/// - software rasterizers (llvmpipe, lavapipe, SwiftShader): `low`;
/// - Mali: `Mali-Gnn` medium from G76 up (G76 to G79) and from G610 up (G610, G710, G715, G720, ...), `low` before
///   that (G31, G51, G52, G57, G68, G71, G72, G510, the T and 400 series); Immortalis: `medium`;
/// - Adreno: 7xx from 720 up and 8xx medium; 6xx, 5xx and the entry 7xx parts (700 to 719: 702, 710, ...) `low`;
/// - PowerVR and VideoCore: `low`;
/// - NVIDIA, Radeon, Apple and Intel Arc: `high`;
/// - anything else, `medium`.
///
/// A game can override it with `Drawer.setPostConfig`; nothing switches tiers by itself during a run.
pub fn pickQuality(gpu_name: []const u8) Quality {
    var buffer: [96]u8 = undefined;
    const n = @min(buffer.len, gpu_name.len);
    const name = std.ascii.lowerString(buffer[0..n], gpu_name[0..n]);
    const has = struct {
        fn f(haystack: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, haystack, needle) != null;
        }
    }.f;
    if (has(name, "llvmpipe") or has(name, "lavapipe") or has(name, "swiftshader") or has(name, "software")) return .low;
    if (has(name, "immortalis")) return .medium;
    if (std.mem.indexOf(u8, name, "mali")) |at| {
        // "mali-g52 mc2": the model is the digits after "g"; the T and 400 series have no "g" and are old.
        const after = name[at + "mali".len ..];
        const g = std.mem.indexOf(u8, after, "g") orelse return .low;
        const model = numberFrom(after, g) orelse return .low;
        return if ((model >= 76 and model < 100) or model >= 610) .medium else .low;
    }
    if (std.mem.indexOf(u8, name, "adreno")) |at| {
        const model = numberFrom(name, at + "adreno".len) orelse return .medium;
        return if (model >= 720) .medium else .low;
    }
    if (has(name, "powervr") or has(name, "videocore")) return .low;
    if (has(name, "nvidia") or has(name, "geforce") or has(name, "radeon") or has(name, "apple") or has(name, "intel(r) arc")) return .high;
    return .medium;
}

pub const Bloom = struct {
    pub const tune = .{
        .threshold = .{ .min = 0, .max = 4, .step = 0.01, .doc = "Highlights exceeding this value feed bloom." },
        .knee = .{ .min = 0, .max = 1, .step = 0.01, .doc = "Soft transition below the threshold." },
        .intensity = .{ .min = 0, .max = 4, .step = 0.01, .doc = "Zero skips bloom. One adds highlights at full strength." },
        .scatter = .{ .min = 0, .max = 1, .step = 0.01, .doc = "Weight of smaller bloom levels." },
    };

    /// Brightest-channel level (0 to 1) above which a pixel feeds the bloom.
    threshold: f32 = 0.8,
    /// Width of the soft knee below the threshold (0 to 1).
    knee: f32 = 0.3,
    /// 0 turns the chain off (no bloom passes run), 1 adds the blurred highlights at full strength.
    intensity: f32 = 0,
    /// Weight of each smaller level when it is added into the next larger one.
    scatter: f32 = 0.7,
};

pub const Grade = struct {
    pub const tune = .{
        .lut = .skip,
        .strength = .{ .min = 0, .max = 1, .step = 0.01, .doc = "Blend the game's colour-grading LUT into the image." },
        .dither = .{ .min = 0, .max = 1, .step = 0.01, .doc = "Dither amplitude when nearest-cell grading is on." },
    };

    /// A strip LUT (N * N wide, N high: 256 x 16 or 1024 x 32): N slices of N x N, slice index = blue, then green
    /// downwards, red across. Null or strength 0 skips the grade.
    lut: ?Texture = null,
    strength: f32 = 0,
    /// Palette snapping: look up the nearest lattice cell instead of blending the eight around it, so a LUT authored as
    /// "nearest palette colour" maps every pixel to exactly one palette entry (the grade runs after the tonemap, in display space).
    nearest: bool = false,
    /// With `nearest`: amplitude (0 to 1 of one cell step) of an 8 x 8 Bayer offset added before the lookup, which dithers
    /// between palette entries. `Posterize.origin` anchors the pattern.
    dither: f32 = 0,
};

pub const Vignette = struct {
    /// 0 is off, 1 reaches the full colour at the edge.
    intensity: f32 = 0,
    /// Distance from the centre (0 at the centre, 1 at the corners) where the darkening starts.
    radius: f32 = 0.55,
    /// Distance over which it reaches full strength.
    softness: f32 = 0.45,
    color: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
};

pub const Flash = struct {
    color: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    amount: f32 = 0,
};

/// The tonemap that brings HDR values to the display range (docs/host.md "HDR"). Both run on linear light (the encoded
/// world value decoded with gamma 2.2) and encode the result again.
pub const Tonemap = enum(u8) {
    /// `neutral_2d` when the world target is HDR, `none` otherwise.
    auto,
    /// A clamp to 0..1: the legacy behaviour.
    none,
    /// Khronos PBR Neutral: colours below 0.76 stay (almost) as they are, brighter ones roll off towards white.
    pbr_neutral,
    /// AgX: a filmic S-curve over 16.5 stops; desaturates the highlights, lifts the shadows a little.
    agx,
    /// AgX with the "punchy" look (power 1.35, saturation 1.4).
    agx_punchy,
    /// Khronos PBR Neutral without its toe offset (the 0.04 Fresnel term of PBR specular, which sprite art has no use for):
    /// the identity below the shoulder start (0.76 in linear light, 0.88 as an encoded value) and only the highlights roll
    /// off. What `auto` means under HDR; `pbr_neutral` stays the exact Khronos curve for 3D.
    neutral_2d,
};

/// Posterize: quantize each channel to `levels` values, optionally with an 8 x 8 Bayer ordered dither.
pub const Posterize = struct {
    /// Levels per channel, 2 to 256; below 2 is off.
    levels: u16 = 0,
    /// 0 to 1: how much of the Bayer pattern offsets the rounding (0 plain rounding, 1 full ordered dither).
    dither: f32 = 0,
    /// The pattern is stable in pixels of the pass it runs in (the screen, or the low-res target in pixel-art mode), so it never
    /// moves with the camera sub-pixel offset. Add the camera's whole low-res position here (mod 8 is enough) to lock it to the world instead.
    origin: [2]i32 = .{ 0, 0 },
};

/// Film grain: uniform noise added before the posterize, hashed from the pixel and `seed` (pass the frame index), so a frame
/// is exactly reproducible.
pub const Grain = struct {
    /// Peak-to-peak amplitude in 0 to 1 colour units; 0 is off.
    strength: f32 = 0,
    seed: u32 = 0,
};

/// Per-frame parameters of `Layer.post`. Every effect is neutral at its defaults, so `.{}` is a plain copy of the world
/// target to the screen. Plain data: filling it allocates nothing.
pub const Params = struct {
    bloom: Bloom = .{},
    grade: Grade = .{},
    vignette: Vignette = .{},
    flash: Flash = .{},
    /// Exposure in stops (EV): the world and the bloom are scaled by 2^exposure_ev before the tonemap. 0 is neutral.
    exposure_ev: f32 = 0,
    tonemap: Tonemap = .auto,
    posterize: Posterize = .{},
    grain: Grain = .{},
    /// Pixel-art mode: the camera's fractional offset in low-res pixels, `camera - snapped_camera` (the world was drawn with
    /// the camera snapped to the low-res grid), 0 to 1 (clamped: the target has one overscan texel to slide into view). The upscale slides the image by it:
    /// positive moves the picture left and up.
    subpixel: [2]f32 = .{ 0, 0 },
    /// Post effects of the frame's bracket (docs/host.md "Post-processing hooks"): fullscreen passes of a game or module, run by stage, then
    /// `order`, then list position, around the composite. Empty: nothing changes, byte for byte, and no pass or target exists. The slice and
    /// the settings its effects point to are read during the `render` or `present` call that takes the layers (while composing) and not
    /// after, like `Scene3d.effects`: they need to outlive that call only.
    effects: []const hookpost.PostEffect = &.{},
    /// A composite override of the bracket (docs/host.md "Replace the composite"): replaces the fused composite's draw, in the pass the renderer
    /// opens for it; null draws the renderer's own, byte for byte as without the hook. Read while composing, like `effects`; with post off it is ignored.
    composite: ?hookpost.Composite = null,

    /// A parameter of the HDR and look additions is set (the digest then covers them; frames without them keep their golden).
    pub fn extended(p: Params) bool {
        return p.exposure_ev != 0 or p.tonemap != .auto or p.posterize.levels >= 2 or p.grain.strength != 0 or
            p.subpixel[0] != 0 or p.subpixel[1] != 0 or p.grade.nearest or p.grade.dither != 0;
    }
};

pub const Pass = union(enum) {
    none,
    /// The world pass: draws the world layers into the world target.
    world,
    /// Pixel-art mode: the chain (exposure to posterize) at the world target's size into the RGBA8 look target; the primary
    /// pass then only upscales it.
    resolve,
    /// The light pass (docs/host.md "2D lighting"): draws the frame's lights into the light target, cleared to the ambient
    /// colour. It runs before the world pass, which multiplies the target onto the world at its end.
    light,
    /// A post effect (`PostParams.effects`, or the built-in bloom and depth of field): the index into the frame's accepted effects, which the
    /// drawer lists in run order.
    fx: u32,
    /// After the `ldr` effects, before the `final` ones: the picture scaled to the drawable's size (the pixel-art upscale, or a copy of a
    /// scaled world target) into the first of the `final` targets. Only a frame with a `final` effect has it.
    final_in,

    /// A pass the shader draws alone (a fullscreen triangle, no runs): the resolve and the effects.
    pub fn isChain(pass: Pass) bool {
        return switch (pass) {
            .resolve, .fx, .final_in => true,
            else => false,
        };
    }
};

/// Layout of the `Params` block in post-composite.frag.
pub const CompositeUniform = extern struct {
    flash: [4]f32,
    vignette: [4]f32,
    shape: [4]f32,
    grade: [4]f32,
    look: [4]f32,
    fx: [4]f32,
};

/// Layout of the `Params` block in post-upscale.frag.
pub const UpscaleUniform = extern struct {
    size: [4]f32,
    shift: [4]f32,
};

fn unit(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}

fn clamp01(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1);
}

/// The shader's tonemap code for `tonemap` over a world target that is (`hdr`) or is not HDR.
pub fn tonemapMode(tonemap: Tonemap, hdr: bool) f32 {
    return switch (tonemap) {
        .auto => if (hdr) 4 else 0,
        .none => 0,
        .pbr_neutral => 1,
        .agx => 2,
        .agx_punchy => 3,
        .neutral_2d => 4,
    };
}

/// The composite pass's uniform block for `params` under `effects`. `bloom` says the chain ran and its level 0 is
/// bound; `lut_size` is the LUT's N, or 0 when there is none; `hdr` says the world target is RGBA16F (it picks the
/// tonemap of `Tonemap.auto`). An effect that is off or at zero gets a neutral value, which the shader skips with a branch. `bloom` says a bloom
/// slot is filled (the built-in bloom ran, or an effect published one): the caller puts its intensity in `params.bloom.intensity`.
pub fn compositeUniform(params: Params, effects: Effects, bloom: bool, lut_size: u32, hdr: bool) CompositeUniform {
    const v = params.vignette;
    const f = params.flash;
    const grade_on = effects.grade and lut_size >= 2 and params.grade.lut != null;
    const end = @max(v.radius + @max(v.softness, 0.0001), v.radius + 0.0001);
    const ev = if (std.math.isFinite(params.exposure_ev)) std.math.clamp(params.exposure_ev, -16, 16) else 0;
    const levels: u16 = @min(params.posterize.levels, 256);
    const origin = params.posterize.origin;
    return .{
        .flash = .{ unit(f.color.r), unit(f.color.g), unit(f.color.b), if (effects.flash) clamp01(f.amount) else 0 },
        .vignette = .{ unit(v.color.r), unit(v.color.g), unit(v.color.b), if (effects.vignette) clamp01(v.intensity) else 0 },
        .shape = .{
            v.radius,
            end,
            if (bloom) @max(params.bloom.intensity, 0) else 0,
            if (grade_on) clamp01(params.grade.strength) else 0,
        },
        .grade = .{ @floatFromInt(lut_size), if (params.grade.nearest) 1 else 0, clamp01(params.grade.dither), if (hdr) 1 else 0 },
        .look = .{
            if (effects.tonemap and ev != 0) std.math.exp2(ev) else 1,
            if (effects.tonemap) tonemapMode(params.tonemap, hdr) else 0,
            if (effects.posterize and levels >= 2) @floatFromInt(levels - 1) else 0,
            clamp01(params.posterize.dither),
        },
        .fx = .{
            if (effects.grain and std.math.isFinite(params.grain.strength)) @max(params.grain.strength, 0) else 0,
            @floatFromInt(params.grain.seed & 0xffffff),
            @floatFromInt(@mod(origin[0], 8)),
            @floatFromInt(@mod(origin[1], 8)),
        },
    };
}

/// The upscale pass's uniform block: the look target's size, the screen pixels per look texel, and the camera's sub-pixel shift.
pub fn upscaleUniform(look_w: u32, look_h: u32, out_w: u32, out_h: u32, logical: [2]u32, subpixel: [2]f32) UpscaleUniform {
    const w: f32 = @floatFromInt(look_w);
    const h: f32 = @floatFromInt(look_h);
    const px = @as(f32, @floatFromInt(logical[0])) / w;
    const py = @as(f32, @floatFromInt(logical[1])) / h;
    const sx = if (std.math.isFinite(subpixel[0])) std.math.clamp(subpixel[0], 0, 1) else 0;
    const sy = if (std.math.isFinite(subpixel[1])) std.math.clamp(subpixel[1], 0, 1) else 0;
    return .{
        .size = .{ @as(f32, @floatFromInt(out_w)) / px, @as(f32, @floatFromInt(out_h)) / py, px, py },
        .shift = .{ sx, sy, w, h },
    };
}

/// The N of a strip LUT texture, or null when it is not a plain 2D texture of N * N by N with 2 <= N <= 64. Pass the
/// live texture (`Drawer.textureInfo`): a reloaded LUT may have a different N from the game's copy.
pub fn lutSize(texture: Texture) ?u32 {
    const n = texture.height;
    if (texture.layers != 0 or n < 2 or n > 64 or texture.width != n * n) return null;
    return n;
}

/// Whether pixel-art mode runs for a drawable `out_h` tall: a pixel height is set and the drawable is taller than it.
pub fn pixelArt(config: Config, out_h: u32) bool {
    const height = config.resolve().pixel_height;
    return height != 0 and height < out_h;
}

/// Pixel-art mode's visible world size in low-res pixels: `pixel_height` tall, as wide as the drawable's aspect needs to
/// cover it (rounded up, so the upscale never runs out of picture).
fn pixelVisible(config: Config, out_w: u32, out_h: u32) [2]u32 {
    const height = config.resolve().pixel_height;
    const wide = (@as(u64, out_w) * height + out_h - 1) / out_h;
    return .{ @intCast(@max(1, wide)), height };
}

/// The world target's size for a drawable of `out_w` x `out_h`: the drawable times the tier's scale, or in pixel-art mode
/// the visible low-res size plus one texel of overscan on the right and bottom, which the sub-pixel shift of the upscale
/// slides into view (the picture moves left and up by `Params.subpixel`, so the edge never repeats).
pub fn physicalSize(config: Config, out_w: u32, out_h: u32) [2]u32 {
    if (pixelArt(config, out_h)) {
        const vis = pixelVisible(config, out_w, out_h);
        return .{ vis[0] + 1, vis[1] + 1 };
    }
    const scale = config.resolve().scale;
    const w: f32 = @floatFromInt(out_w);
    const h: f32 = @floatFromInt(out_h);
    return .{ @max(1, @as(u32, @intFromFloat(@round(w * scale)))), @max(1, @as(u32, @intFromFloat(@round(h * scale)))) };
}

/// The logical size the world and light passes draw in (layer units, which are drawable pixels): the drawable, or in
/// pixel-art mode the drawable plus the overscan texel's width and height, so a layer unit stays a drawable pixel.
pub fn logicalSize(config: Config, out_w: u32, out_h: u32) [2]u32 {
    if (!pixelArt(config, out_h)) return .{ out_w, out_h };
    const vis = pixelVisible(config, out_w, out_h);
    return .{ out_w + (out_w + vis[0] - 1) / vis[0], out_h + (out_h + vis[1] - 1) / vis[1] };
}

/// Pixel-art mode: layer units (the drawable's pixels) per low-res pixel, per axis (`logicalSize / physicalSize`, a little
/// off `out / visible` when that is not a whole number). A game snaps its camera to a multiple of this and passes the
/// remainder, in low-res pixels, as `Params.subpixel`. Null when the mode is off.
pub fn pixelScale(config: Config, out_w: u32, out_h: u32) ?[2]f32 {
    if (!pixelArt(config, out_h)) return null;
    const size = physicalSize(config, out_w, out_h);
    const logical = logicalSize(config, out_w, out_h);
    return .{ @as(f32, @floatFromInt(logical[0])) / @as(f32, @floatFromInt(size[0])), @as(f32, @floatFromInt(logical[1])) / @as(f32, @floatFromInt(size[1])) };
}

/// The format of the world target (and the bloom levels and the light target).
pub const WorldFormat = enum { rgba8, rgba16f };

pub const hdr_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;

/// What the GPU says about RGBA16F. Vulkan makes linear filtering and blending of RGBA16F mandatory and Metal always has
/// them, so render-target and sampler support (the two things `SDL_GPUTextureSupportsFormat` can tell) is the whole check.
pub const FormatSupport = struct {
    color_target: bool = true,
    sampled: bool = true,
};

pub fn queryHdrSupport(device: *sdl.SDL_GPUDevice) FormatSupport {
    return .{
        .color_target = sdl.SDL_GPUTextureSupportsFormat(device, hdr_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER),
        .sampled = sdl.SDL_GPUTextureSupportsFormat(device, hdr_format, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER),
    };
}

/// The world format a request gets: RGBA16F when asked for and the GPU can render to it and sample it, else the RGBA8 fallback
/// (values clamp at 1, lights only multiply, the tonemap `auto` is `none`).
pub fn worldFormat(hdr_requested: bool, support: FormatSupport) WorldFormat {
    return if (hdr_requested and support.color_target and support.sampled) .rgba16f else .rgba8;
}

pub fn formatOf(world: WorldFormat) sdl.SDL_GPUTextureFormat {
    return switch (world) {
        .rgba8 => dev.rgba,
        .rgba16f => hdr_format,
    };
}

/// Bloom levels that run for a world target of `w` x `h`: the tier's, but never below one texel.
pub fn mipCount(config: Config, w: u32, h: u32) u8 {
    const resolved = config.resolve();
    if (!resolved.effects.bloom) return 0;
    const limit = std.math.log2_int(u32, @max(1, @min(w, h)));
    return @intCast(@min(@as(u32, resolved.mips), limit));
}

/// The stages a frame's (or a prepared) post effects use. What targets that needs depends on the mode (`FxWant.of`).
pub const FxStages = packed struct {
    hdr: bool = false,
    ldr: bool = false,
    final: bool = false,

    pub fn merge(a: FxStages, b: FxStages) FxStages {
        return @bitCast(@as(u3, @bitCast(a)) | @as(u3, @bitCast(b)));
    }

    pub fn any(a: FxStages) bool {
        return @as(u3, @bitCast(a)) != 0;
    }

    pub fn of(stage: hookpost.Stage) FxStages {
        return switch (stage) {
            .hdr_scene, .hdr_pre_composite => .{ .hdr = true },
            .ldr => .{ .ldr = true },
            .final => .{ .final = true },
            // The frame stage has targets of its own (`framefx.State`), not the post chain's.
            .frame => .{},
        };
    }
};

/// Which targets of the post effects the stages need in a mode: `hdr` the second world-format target (the world pair's partner), `look` the
/// RGBA8 look target outside pixel-art mode (at the drawable's size, so the composite runs as it does without effects), `ldr` its RGBA8
/// partner, `final` the two drawable-sized RGBA8 targets, which only pixel-art mode needs (outside it `final` runs on the look pair, already
/// at the drawable's size, and no scaling pass runs).
pub const FxWant = packed struct {
    hdr: bool = false,
    look: bool = false,
    ldr: bool = false,
    final: bool = false,

    pub fn of(stages: FxStages, pixel: bool) FxWant {
        return .{
            .hdr = stages.hdr,
            .look = stages.ldr or stages.final,
            .ldr = stages.ldr or (stages.final and !pixel),
            .final = stages.final and pixel,
        };
    }
};

/// The targets of the post effects. `hdr` is the world target's partner (same size and format); `ldr` the look target's (RGBA8, the look
/// target's size); `final` two RGBA8 targets of the drawable's size.
pub const Fx = struct {
    hdr: ?*sdl.SDL_GPUTexture = null,
    ldr: ?*sdl.SDL_GPUTexture = null,
    final: [2]?*sdl.SDL_GPUTexture = @splat(null),
    final_size: [2]u32 = .{ 0, 0 },

    fn release(fx: *Fx, device: dev.Device) void {
        if (fx.hdr) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        if (fx.ldr) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        for (fx.final) |t| if (t) |texture| sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        fx.* = .{};
    }
};

/// The drawer's post state: the configuration and the GPU targets, created and resized only at a frame boundary
/// (`Drawer.ensurePost`).
pub const State = struct {
    enabled: bool = false,
    config: Config = .{},
    world: ?*sdl.SDL_GPUTexture = null,
    /// Pixel-art mode's RGBA8 look target (the chain's result at the world target's size); null otherwise. A frame with a post effect after the
    /// composite makes it outside pixel-art mode too (`look_fx`): the composite then draws into it and the primary pass copies it.
    look: ?*sdl.SDL_GPUTexture = null,
    look_fx: bool = false,
    /// The look target's size: the world target's in pixel-art mode, the drawable's when it is there for effects.
    look_w: u32 = 0,
    look_h: u32 = 0,
    /// The post effects' targets (`Fx`), made only for the stages a prepared or drawn effect uses, and the mode (pixel-art or not) they were
    /// last sized for: a change of it releases the targets the new mode does not use.
    fx: Fx = .{},
    fx_pixel: ?bool = null,
    /// What the frame being prepared needs (`Drawer.finishPost` sets it) and what `Drawer.preparePostEffect` asked for. Nothing set: no target.
    fx_frame: FxStages = .{},
    fx_sticky: FxStages = .{},
    /// The world target and the bloom levels are RGBA16F (the request was granted: `worldFormat`).
    hdr: bool = false,
    /// What the GPU can do with RGBA16F; `Drawer.enablePost` queries it. A test sets it to force the RGBA8 fallback.
    support: FormatSupport = .{},
    /// The drawable the targets were made for, and the world target's size.
    out_w: u32 = 0,
    out_h: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Targets created over the drawer's life (resizes and tier changes show here).
    created: u32 = 0,
    /// `ensure` calls (one per post frame), the last one that created targets, how many in a row did, and whether the
    /// recreation warning was logged. One target set follows one output size: alternating outputs recreate it every frame.
    calls: u64 = 0,
    last_made: u64 = 0,
    streak: u32 = 0,
    warned: bool = false,

    pub fn on(state: State) bool {
        return state.enabled and state.config.active();
    }

    /// The config the targets and passes follow: the game's when post is on, and the `off` tier when only a lit bracket
    /// needs the world target (a bracket with a `scene3d` layer; a plain lit bracket draws straight to the output).
    pub fn effective(state: State) Config {
        return if (state.on()) state.config else .{ .quality = .off };
    }

    pub fn release(state: *State, device: dev.Device) void {
        if (state.world) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        if (state.look) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        state.look = null;
        state.look_fx = false;
        state.look_w = 0;
        state.look_h = 0;
        state.fx.release(device);
        state.fx_pixel = null;
        state.hdr = false;
        state.world = null;
        state.width = 0;
        state.height = 0;
        state.out_w = 0;
        state.out_h = 0;
    }

    /// A lit frame with post off draws straight to the output and makes no world target: keeps the drawable's size (what `logicalSize` and
    /// the light target read) and drops an RGBA16F world left by an HDR frame, since the light target is then RGBA8. A world target of
    /// another frame in the same session stays, so frames that alternate with a world pass do not recreate it.
    pub fn sizeDirect(state: *State, device: dev.Device, out_w: u32, out_h: u32) void {
        if (state.hdr) state.release(device);
        state.out_w = out_w;
        state.out_h = out_h;
    }

    /// Makes the targets match `config` for a drawable of `out_w` x `out_h`; does nothing when they already do.
    /// Creates textures: call it outside the compose window or inside a `Boundary`.
    pub fn ensure(state: *State, device: dev.Device, out_w: u32, out_h: u32) !void {
        state.calls += 1;
        const config = state.effective();
        const size = physicalSize(config, out_w, out_h);
        const hdr = state.wantsHdr();
        const pixel = pixelArt(config, out_h);
        // A post effect after the composite needs the look target outside pixel-art mode too; once made it stays, so an effect that comes and goes does not rebuild the world.
        const stages = state.fx_frame.merge(state.fx_sticky);
        const look_fx = !pixel and (stages.ldr or stages.final or state.look_fx);
        const look_size: [2]u32 = if (look_fx) .{ out_w, out_h } else size;
        const look_same = state.look == null or (state.look_w == look_size[0] and state.look_h == look_size[1]);
        if (state.world != null and state.width == size[0] and state.height == size[1] and state.hdr == hdr and (state.look != null) == (pixel or look_fx) and state.look_fx == look_fx and look_same) {
            state.out_w = out_w;
            state.out_h = out_h;
            return;
        }
        var next: State = .{ .enabled = state.enabled, .config = state.config, .support = state.support, .created = state.created, .calls = state.calls, .last_made = state.last_made, .streak = state.streak, .warned = state.warned, .fx_frame = state.fx_frame, .fx_sticky = state.fx_sticky };
        errdefer next.release(device);
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        const format = formatOf(if (hdr) .rgba16f else .rgba8);
        next.world = try device.image(size[0], size[1], 1, format, usage, false);
        next.created += 1;
        next.hdr = hdr;
        if (pixel or look_fx) {
            next.look = try device.image(look_size[0], look_size[1], 1, dev.rgba, usage, false);
            next.look_fx = look_fx;
            next.look_w = look_size[0];
            next.look_h = look_size[1];
            next.created += 1;
        }
        next.width = size[0];
        next.height = size[1];
        next.out_w = out_w;
        next.out_h = out_h;
        next.streak = if (state.last_made != 0 and state.last_made + 1 == state.calls) state.streak + 1 else 1;
        next.last_made = state.calls;
        if (next.streak == 3 and !next.warned) {
            next.warned = true;
            hostlog.line(.info, "GabKit post targets were recreated on 3 frames in a row: post follows one output size, so alternating between outputs of different sizes recreates them every frame", .{});
        }
        state.release(device);
        state.* = next;
    }

    /// Makes the post effects' targets the frame (or a prepared effect) needs, after `ensure` (they follow its size and format), and releases
    /// the ones a change of mode made unneeded (pixel-art mode toggled) while some stage is in use. With no stage in use the targets made earlier
    /// are kept, so an effect that comes and goes does not rebuild them. Creates textures: frame boundary only.
    pub fn ensureFx(state: *State, device: dev.Device) !void {
        const stages = state.fx_frame.merge(state.fx_sticky);
        if (state.world == null or !stages.any()) return;
        const pixel = state.pixelMode();
        const want = FxWant.of(stages, pixel);
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        // Only a change of mode releases what the new mode does not use; an unprepared effect that comes and goes keeps its targets.
        if (state.fx_pixel) |was| if (was != pixel) {
            if (!want.hdr) if (state.fx.hdr) |t| {
                sdl.SDL_ReleaseGPUTexture(device.handle, t);
                state.fx.hdr = null;
            };
            if (!want.ldr) if (state.fx.ldr) |t| {
                sdl.SDL_ReleaseGPUTexture(device.handle, t);
                state.fx.ldr = null;
            };
            if (!want.final) for (&state.fx.final) |*t| if (t.*) |old| {
                sdl.SDL_ReleaseGPUTexture(device.handle, old);
                t.* = null;
            };
        };
        state.fx_pixel = pixel;
        if (want.hdr and state.fx.hdr == null) {
            state.fx.hdr = try device.image(state.width, state.height, 1, state.worldTargetFormat(), usage, false);
            state.created += 1;
        }
        if (want.ldr and state.fx.ldr == null) {
            state.fx.ldr = try device.image(state.look_w, state.look_h, 1, dev.rgba, usage, false);
            state.created += 1;
        }
        if (want.final) {
            if (state.fx.final[0] != null and (state.fx.final_size[0] != state.out_w or state.fx.final_size[1] != state.out_h)) {
                for (&state.fx.final) |*t| {
                    if (t.*) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
                    t.* = null;
                }
            }
            if (state.fx.final[0] == null) {
                var made: [2]?*sdl.SDL_GPUTexture = @splat(null);
                errdefer for (made) |t| if (t) |texture| sdl.SDL_ReleaseGPUTexture(device.handle, texture);
                for (&made) |*t| t.* = try device.image(state.out_w, state.out_h, 1, dev.rgba, usage, false);
                state.fx.final = made;
                state.fx.final_size = .{ state.out_w, state.out_h };
                state.created += 2;
            }
        }
    }

    /// Pixel-art mode is on for the targets made (the look target exists for it rather than for effects).
    pub fn pixelMode(state: State) bool {
        return state.look != null and !state.look_fx;
    }

    /// GPU memory of the targets now.
    pub fn bytes(state: State) u64 {
        if (state.world == null) return 0;
        const format = formatOf(if (state.hdr) .rgba16f else .rgba8);
        var total = dev.textureBytes(state.width, state.height, 1, 1, format);
        if (state.look != null) total += dev.textureBytes(state.look_w, state.look_h, 1, 1, dev.rgba);
        if (state.fx.hdr != null) total += dev.textureBytes(state.width, state.height, 1, 1, format);
        if (state.fx.ldr != null) total += dev.textureBytes(state.look_w, state.look_h, 1, 1, dev.rgba);
        if (state.fx.final[0] != null) total += 2 * dev.textureBytes(state.fx.final_size[0], state.fx.final_size[1], 1, 1, dev.rgba);
        return total;
    }

    /// The effective config asks for HDR and the GPU can do it.
    pub fn wantsHdr(state: State) bool {
        return worldFormat(state.effective().resolve().hdr, state.support) == .rgba16f;
    }

    /// The world target's format now (or the one the next `ensure` makes).
    pub fn worldTargetFormat(state: State) sdl.SDL_GPUTextureFormat {
        return formatOf(if (state.hdr) .rgba16f else .rgba8);
    }
};

/// CPU versions of the composite shader's maths, for tests and for a game that wants the same numbers (a thumbnail, a
/// replay check). The shader (`shaders/post-composite.frag`) is the reference they are tested against.
pub const reference = struct {
    pub fn toLinear(c: [3]f32) [3]f32 {
        return .{ std.math.pow(f32, @max(c[0], 0), 2.2), std.math.pow(f32, @max(c[1], 0), 2.2), std.math.pow(f32, @max(c[2], 0), 2.2) };
    }

    pub fn toDisplay(c: [3]f32) [3]f32 {
        return .{ std.math.pow(f32, @max(c[0], 0), 1.0 / 2.2), std.math.pow(f32, @max(c[1], 0), 1.0 / 2.2), std.math.pow(f32, @max(c[2], 0), 1.0 / 2.2) };
    }

    /// Khronos PBR Neutral on linear light (the published formula); `toe` false leaves out the offset (Neutral 2D).
    pub fn pbrNeutral(in: [3]f32, toe: bool) [3]f32 {
        const start = 0.8 - 0.04;
        const desaturation = 0.15;
        var c = in;
        const x = @min(c[0], @min(c[1], c[2]));
        const offset: f32 = if (!toe) 0 else if (x < 0.08) x - 6.25 * x * x else 0.04;
        for (&c) |*v| v.* -= offset;
        const peak = @max(c[0], @max(c[1], c[2]));
        if (peak < start) return c;
        const d = 1 - start;
        const new_peak = 1 - d * d / (peak + d - start);
        for (&c) |*v| v.* *= new_peak / peak;
        const g = 1 - 1 / (desaturation * (peak - new_peak) + 1);
        for (&c) |*v| v.* = v.* + (new_peak - v.*) * g;
        return c;
    }

    const agx_inset = [3][3]f32{
        .{ 0.842479062, 0.0784336, 0.079223745 },
        .{ 0.042328242, 0.878468636, 0.079166127 },
        .{ 0.042375655, 0.0784336, 0.879142974 },
    };
    const agx_outset = [3][3]f32{
        .{ 1.196879005, -0.098020881, -0.099029744 },
        .{ -0.052896852, 1.15190313, -0.098961177 },
        .{ -0.052971636, -0.09804345, 1.151073673 },
    };

    fn mul3(m: [3][3]f32, v: [3]f32) [3]f32 {
        return .{
            m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
            m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
            m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
        };
    }

    fn agxCurve(x: f32) f32 {
        const x0: f32 = 0.606060606;
        if (x < x0) return 0.5 * std.math.pow(f32, x / x0, 2.06);
        return 1 - 0.5 * std.math.pow(f32, (1 - x) / (1 - x0), 1.34);
    }

    /// AgX (inset, log2 encode, our S-curve, optional punchy look, outset) on linear light; the result is display-encoded.
    pub fn agx(in: [3]f32, punchy: bool) [3]f32 {
        var c = mul3(agx_inset, in);
        for (&c) |*v| v.* = std.math.clamp((@log2(@max(v.*, 1e-10)) + 12.47393) / 16.5, 0, 1);
        for (&c) |*v| v.* = agxCurve(v.*);
        if (punchy) {
            for (&c) |*v| v.* = std.math.pow(f32, v.*, 1.35);
            const luma = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
            for (&c) |*v| v.* = luma + 1.4 * (v.* - luma);
        }
        c = mul3(agx_outset, c);
        for (&c) |*v| v.* = std.math.clamp(v.*, 0, 1);
        return c;
    }

    /// The whole tonemap step on an encoded colour, as the composite does it (`mode` is `tonemapMode`).
    pub fn tonemap(c: [3]f32, mode: u8) [3]f32 {
        return switch (mode) {
            0 => c,
            1 => toDisplay(pbrNeutral(toLinear(c), true)),
            4 => toDisplay(pbrNeutral(toLinear(c), false)),
            else => agx(toLinear(c), mode == 3),
        };
    }

    /// The Bayer threshold of pixel (x, y) in (0, 1), by the recursive definition M(2n) = [[4M, 4M + 2], [4M + 3, 4M + 1]].
    pub fn bayer8(x: i32, y: i32) f32 {
        const m2 = [2][2]u32{ .{ 0, 2 }, .{ 3, 1 } };
        const px: u32 = @intCast(@mod(x, 8));
        const py: u32 = @intCast(@mod(y, 8));
        const m4 = struct {
            fn at(a: u32, b: u32, m: [2][2]u32) u32 {
                return 4 * m[(b >> 0) & 1][(a >> 0) & 1] + m[(b >> 1) & 1][(a >> 1) & 1];
            }
        }.at;
        // M8[y][x] = 4 * M4[y mod 4][x mod 4] + M2[(y div 4)][(x div 4)], with M4 from M2 the same way.
        const low = m4(px & 3, py & 3, m2);
        const v = 4 * low + m2[(py >> 2) & 1][(px >> 2) & 1];
        return (@as(f32, @floatFromInt(v)) + 0.5) / 64.0;
    }

    /// The grain hash (lowbias32, keyed by pixel and seed): a value in [0, 1).
    pub fn hash01(x: u32, y: u32, seed: u32) f32 {
        var h: u32 = (x *% 1597334677) ^ (y *% 3812015801) ^ (seed *% 2654435761);
        h ^= h >> 16;
        h *%= 0x7feb352d;
        h ^= h >> 15;
        h *%= 0x846ca68b;
        h ^= h >> 16;
        return @as(f32, @floatFromInt(h >> 8)) * (1.0 / 16777216.0);
    }

    /// Posterize one channel to `levels` values with the Bayer threshold `t` (0.5 is plain rounding).
    pub fn posterize(v: f32, levels: u32, dither: f32, bayer: f32) f32 {
        const steps: f32 = @floatFromInt(levels - 1);
        const t = 0.5 + (bayer - 0.5) * dither;
        return @floor(std.math.clamp(v, 0, 1) * steps + t) / steps;
    }

    /// Sharp-bilinear: the source position (in texels, sample centres at +0.5) the upscale reads for the texel position
    /// `texel` (output position scaled to the source, plus the sub-pixel shift) at `scale` output pixels per texel.
    pub fn sharpBilinear(texel: f32, scale: f32) f32 {
        const s = @max(scale, 1);
        const base = @floor(texel);
        const range = 0.5 - 0.5 / s;
        const d = (texel - base) - 0.5;
        return base + (d - std.math.clamp(d, -range, range)) * s + 0.5;
    }
};

test "tier resolution" {
    const low = (Config{ .quality = .low }).resolve();
    try std.testing.expectEqual(@as(f32, 1), low.scale);
    try std.testing.expect(!low.effects.bloom and low.effects.grade and low.effects.vignette and low.effects.flash);
    try std.testing.expectEqual(@as(u8, 0), low.mips);
    const medium = (Config{ .quality = .medium }).resolve();
    try std.testing.expectEqual(@as(f32, 1), medium.scale);
    try std.testing.expectEqual(@as(u8, 3), medium.mips);
    const high = (Config{ .quality = .high }).resolve();
    try std.testing.expectEqual(@as(f32, 1), high.scale);
    try std.testing.expectEqual(@as(u8, 5), high.mips);
    const custom = (Config{ .quality = .high, .scale = 0.1, .bloom_mips = 0 }).resolve();
    try std.testing.expectEqual(@as(f32, 0.25), custom.scale);
    try std.testing.expect(!custom.effects.bloom);
    try std.testing.expectEqual(@as(u8, 3), mipCount(.{ .quality = .medium }, 800, 600));
    try std.testing.expectEqual(@as(u8, 2), mipCount(.{ .quality = .high, .bloom_mips = 5 }, 4, 4));
}

test "bloom levels halve rounding up" {
    try std.testing.expectEqual([2]u32{ 540, 1200 }, mipSize(1080, 2400, 0));
    try std.testing.expectEqual([2]u32{ 68, 150 }, mipSize(1080, 2400, 3));
    try std.testing.expectEqual([2]u32{ 34, 75 }, mipSize(1080, 2400, 4));
    try std.testing.expectEqual([2]u32{ 3, 2 }, mipSize(5, 3, 0));
    try std.testing.expectEqual([2]u32{ 2, 1 }, mipSize(5, 3, 1));
    try std.testing.expectEqual([2]u32{ 1, 1 }, mipSize(1, 1, 4));
}

test "strip LUTs are plain 2D textures of N * N by N" {
    var lut: Texture = undefined;
    lut.layers = 0;
    lut.width = 256;
    lut.height = 16;
    try std.testing.expectEqual(@as(?u32, 16), lutSize(lut));
    lut.width = 1024;
    lut.height = 32;
    try std.testing.expectEqual(@as(?u32, 32), lutSize(lut));
    lut.layers = 4;
    try std.testing.expectEqual(@as(?u32, null), lutSize(lut));
    lut.layers = 0;
    lut.width = 250;
    try std.testing.expectEqual(@as(?u32, null), lutSize(lut));
    lut.width = 1;
    lut.height = 1;
    try std.testing.expectEqual(@as(?u32, null), lutSize(lut));
}

test "default tier by device name" {
    const cases = [_]struct { []const u8, Quality }{
        .{ "llvmpipe (LLVM 19.1.7, 256 bits)", .low },
        .{ "SwiftShader Device (Subzero)", .low },
        .{ "Mali-G31", .low },
        .{ "Mali-G52 MC2", .low },
        .{ "Mali-G57 MC2", .low },
        .{ "Mali-G68 MP5", .low },
        .{ "Mali-G72 MP3", .low },
        .{ "Mali-G510 MC2", .low },
        .{ "Mali-T880 MP4", .low },
        .{ "Mali-G76 MC4", .medium },
        .{ "Mali-G77 MC9", .medium },
        .{ "Mali-G78 MP14", .medium },
        .{ "Mali-G610 MC6", .medium },
        .{ "Mali-G710 MC10", .medium },
        .{ "Mali-G715", .medium },
        .{ "Immortalis-G720 MC12", .medium },
        .{ "Adreno (TM) 619", .low },
        .{ "Adreno (TM) 650", .low },
        .{ "Adreno (TM) 660", .low },
        .{ "Adreno (TM) 702", .low },
        .{ "Adreno (TM) 710", .low },
        .{ "Adreno (TM) 720", .medium },
        .{ "Adreno (TM) 740", .medium },
        .{ "Adreno (TM) 830", .medium },
        .{ "Adreno 750", .medium },
        .{ "PowerVR Rogue GE8320", .low },
        .{ "Broadcom V3D 7.1 (VideoCore VII)", .low },
        .{ "NVIDIA GeForce RTX 3060", .high },
        .{ "AMD Radeon RX 6600 (RADV NAVI23)", .high },
        .{ "Apple M2", .high },
        .{ "Intel(R) Arc(tm) A380 Graphics (DG2)", .high },
        .{ "Mystery GPU", .medium },
        .{ "", .medium },
    };
    for (cases) |case| {
        std.testing.expectEqual(case[1], pickQuality(case[0])) catch |err| {
            std.debug.print("pickQuality(\"{s}\")\n", .{case[0]});
            return err;
        };
    }
}

test "HDR and pixel-art config: validation, tier gating, sizes" {
    try (Config{}).validate();
    try (Config{ .pixel_height = 360 }).validate();
    try std.testing.expectError(error.InvalidPostConfig, (Config{ .pixel_height = 8 }).validate());
    try std.testing.expectError(error.InvalidPostConfig, (Config{ .pixel_height = 9000 }).validate());
    try std.testing.expectError(error.InvalidPostConfig, (Config{ .pixel_height = 360, .scale = 0.5 }).validate());
    // HDR runs at medium and high only; the default is off.
    try std.testing.expect(!(Config{ .quality = .medium }).resolve().hdr);
    try std.testing.expect((Config{ .quality = .medium, .hdr = true }).resolve().hdr);
    try std.testing.expect((Config{ .quality = .high, .hdr = true }).resolve().hdr);
    try std.testing.expect(!(Config{ .quality = .low, .hdr = true }).resolve().hdr);
    try std.testing.expect(!(Config{ .quality = .off, .hdr = true, .pixel_height = 360 }).resolve().hdr);
    try std.testing.expectEqual(@as(u32, 0), (Config{ .quality = .off, .pixel_height = 360 }).resolve().pixel_height);
    // Grain is off on the low tier; posterize and the tonemap stay.
    try std.testing.expect(!(Config{ .quality = .low }).resolve().effects.grain);
    try std.testing.expect((Config{ .quality = .low }).resolve().effects.posterize);
    try std.testing.expect((Config{ .quality = .medium }).resolve().effects.grain);
    // 1080 x 2400 portrait at 360 tall: 162 visible texels wide (rounded up), 6.667 px per texel, plus one overscan texel.
    const pixel: Config = .{ .quality = .medium, .pixel_height = 360 };
    try std.testing.expectEqual([2]u32{ 163, 361 }, physicalSize(pixel, 1080, 2400));
    try std.testing.expectEqual([2]u32{ 641, 361 }, physicalSize(pixel, 1920, 1080));
    try std.testing.expectEqual([2]u32{ 801, 361 }, physicalSize(pixel, 2400, 1080));
    try std.testing.expectEqual([2]u32{ 1923, 1083 }, logicalSize(pixel, 1920, 1080));
    try std.testing.expectEqual([2]u32{ 1087, 2407 }, logicalSize(pixel, 1080, 2400));
    const scale = pixelScale(pixel, 1920, 1080).?;
    try std.testing.expectEqual(@as(f32, 3), scale[0]);
    try std.testing.expectEqual(@as(f32, 3), scale[1]);
    // The logical size is a whole number of texels per axis only when the scale is: portrait is a hair off 6.667.
    const portrait = pixelScale(pixel, 1080, 2400).?;
    try std.testing.expect(@abs(portrait[0] - 6.667) < 0.01 and @abs(portrait[1] - 6.667) < 0.01);
    // The drawable is not taller than the pixel height: the mode is off and the world is the drawable's size.
    try std.testing.expect(pixelScale(pixel, 400, 300) == null);
    try std.testing.expectEqual([2]u32{ 400, 300 }, physicalSize(pixel, 400, 300));
    try std.testing.expectEqual([2]u32{ 1280, 720 }, physicalSize(.{ .quality = .medium }, 1280, 720));
    try std.testing.expectEqual([2]u32{ 1280, 720 }, logicalSize(.{ .quality = .medium }, 1280, 720));
}

test "the RGBA16F format fallback" {
    try std.testing.expectEqual(WorldFormat.rgba16f, worldFormat(true, .{}));
    try std.testing.expectEqual(WorldFormat.rgba8, worldFormat(false, .{}));
    try std.testing.expectEqual(WorldFormat.rgba8, worldFormat(true, .{ .color_target = false }));
    try std.testing.expectEqual(WorldFormat.rgba8, worldFormat(true, .{ .sampled = false }));
    var state: State = .{ .enabled = true, .config = .{ .quality = .medium, .hdr = true } };
    try std.testing.expect(state.wantsHdr());
    state.support = .{ .color_target = false };
    try std.testing.expect(!state.wantsHdr());
    state.support = .{};
    state.config.quality = .low;
    try std.testing.expect(!state.wantsHdr());
    // Resident bytes follow the format: RGBA16F is twice RGBA8.
    var hdr: State = .{ .world = @ptrFromInt(1), .width = 100, .height = 50, .hdr = true };
    var ldr = hdr;
    ldr.hdr = false;
    try std.testing.expectEqual(@as(u64, 100 * 50 * 8), hdr.bytes());
    try std.testing.expectEqual(@as(u64, 100 * 50 * 4), ldr.bytes());
    hdr.look = @ptrFromInt(2);
    hdr.look_w = 100;
    hdr.look_h = 50;
    try std.testing.expectEqual(@as(u64, 100 * 50 * 12), hdr.bytes());
}

test "composite uniform: neutral by default, HDR picks the tonemap, look settings are packed" {
    const neutral = compositeUniform(.{}, (Config{ .quality = .medium }).resolve().effects, false, 0, false);
    try std.testing.expectEqual([4]f32{ 1, 0, 0, 0 }, neutral.look);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, neutral.fx);
    const effects = (Config{ .quality = .medium }).resolve().effects;
    try std.testing.expectEqual(@as(f32, 4), compositeUniform(.{}, effects, false, 0, true).look[1]);
    try std.testing.expectEqual(@as(f32, 1), compositeUniform(.{ .tonemap = .pbr_neutral }, effects, false, 0, true).look[1]);
    try std.testing.expectEqual(@as(f32, 0), compositeUniform(.{ .tonemap = .none }, effects, false, 0, true).look[1]);
    try std.testing.expectEqual(@as(f32, 3), compositeUniform(.{ .tonemap = .agx_punchy }, effects, false, 0, false).look[1]);
    const u = compositeUniform(.{ .exposure_ev = 1, .posterize = .{ .levels = 8, .dither = 2, .origin = .{ -1, 10 } }, .grain = .{ .strength = 0.1, .seed = 7 } }, effects, false, 0, false);
    try std.testing.expectEqual(@as(f32, 2), u.look[0]);
    try std.testing.expectEqual(@as(f32, 7), u.look[2]);
    try std.testing.expectEqual(@as(f32, 1), u.look[3]);
    try std.testing.expectEqual([4]f32{ 0.1, 7, 7, 2 }, u.fx);
    // An effect the tier turned off is neutral whatever the frame asks for.
    const off = compositeUniform(.{ .exposure_ev = 1, .tonemap = .agx, .posterize = .{ .levels = 8 }, .grain = .{ .strength = 1 } }, (Config{ .quality = .off }).resolve().effects, false, 0, true);
    try std.testing.expectEqual([4]f32{ 1, 0, 0, 0 }, off.look);
    try std.testing.expectEqual(@as(f32, 0), off.fx[0]);
    try std.testing.expect(!(Params{}).extended());
    try std.testing.expect((Params{ .subpixel = .{ 0.5, 0 } }).extended());
}

test "reference maths: Bayer, hash, tonemaps, sharp bilinear" {
    // The 8 x 8 Bayer matrix holds each of 0..63 once, and its first row is the known one.
    var seen: [64]bool = @splat(false);
    for (0..8) |y| {
        for (0..8) |x| {
            const v: usize = @intFromFloat(reference.bayer8(@intCast(x), @intCast(y)) * 64 - 0.5);
            try std.testing.expect(!seen[v]);
            seen[v] = true;
        }
    }
    const first_row = [8]u8{ 0, 32, 8, 40, 2, 34, 10, 42 };
    for (first_row, 0..) |want, x| try std.testing.expectEqual(@as(f32, @floatFromInt(want)), reference.bayer8(@intCast(x), 0) * 64 - 0.5);
    // Repeats every 8 pixels, also for negative coordinates.
    try std.testing.expectEqual(reference.bayer8(3, 5), reference.bayer8(3 + 8, 5 - 16));
    // The hash is uniform enough: mean near 0.5 over a patch, and the seed changes it.
    var sum: f64 = 0;
    for (0..64) |y| {
        for (0..64) |x| sum += reference.hash01(@intCast(x), @intCast(y), 3);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), sum / 4096, 0.02);
    try std.testing.expect(reference.hash01(5, 9, 1) != reference.hash01(5, 9, 2));
    // PBR Neutral: black stays black, a dark colour loses the 0.04 offset, white compresses below 1, hue is kept.
    const black = reference.pbrNeutral(.{ 0, 0, 0 }, true);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, black);
    const mid = reference.pbrNeutral(.{ 0.5, 0.5, 0.5 }, true);
    try std.testing.expectApproxEqAbs(@as(f32, 0.46), mid[0], 1e-6);
    const bright = reference.pbrNeutral(.{ 8, 4, 2 }, true);
    try std.testing.expect(bright[0] < 1.0001 and bright[0] > bright[1] and bright[1] > bright[2]);
    const very = reference.pbrNeutral(.{ 1000, 1000, 1000 }, true);
    try std.testing.expect(very[0] <= 1.0001 and very[0] > 0.99);
    // Neutral 2D: the identity below the shoulder start, a roll-off above it, `auto` resolves to it only under HDR.
    for ([_]f32{ 0, 0.01, 0.2, 0.5, 0.75 }) |v| {
        const out = reference.pbrNeutral(.{ v, v * 0.5, 0 }, false);
        try std.testing.expectEqual([3]f32{ v, v * 0.5, 0 }, out);
        const enc = reference.tonemap(.{ 0.8, 0.5, 0.2 }, 4);
        try std.testing.expectApproxEqAbs(@as(f32, 0.8), enc[0], 1e-5);
    }
    const hot = reference.tonemap(.{ 4, 2, 1 }, 4);
    try std.testing.expect(hot[0] <= 1.0001 and hot[0] > 0.9 and hot[0] > hot[1] and hot[1] > hot[2]);
    try std.testing.expectEqual(@as(f32, 4), tonemapMode(.auto, true));
    try std.testing.expectEqual(@as(f32, 0), tonemapMode(.auto, false));
    try std.testing.expectEqual(@as(f32, 4), tonemapMode(.neutral_2d, false));
    // AgX: monotone, bounded, mid-grey near the middle.
    var prev: f32 = -1;
    var x: f32 = 0.001;
    while (x < 60) : (x *= 1.3) {
        const y = reference.agx(.{ x, x, x }, false)[0];
        try std.testing.expect(y >= prev and y <= 1);
        prev = y;
    }
    const grey = reference.agx(.{ 0.18, 0.18, 0.18 }, false);
    try std.testing.expect(grey[0] > 0.4 and grey[0] < 0.6);
    // Sharp bilinear: inside a texel the position is its centre; across the seam it blends over one output pixel.
    try std.testing.expectEqual(@as(f32, 5.5), reference.sharpBilinear(5.5, 4));
    try std.testing.expectEqual(@as(f32, 5.5), reference.sharpBilinear(5.8, 4));
    try std.testing.expectEqual(@as(f32, 5.5), reference.sharpBilinear(5.375, 4));
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), reference.sharpBilinear(6.0, 4), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), reference.sharpBilinear(5.0, 4), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5.6), reference.sharpBilinear(5.9, 4), 1e-5);
    // A scale of 1 is plain bilinear.
    try std.testing.expectApproxEqAbs(@as(f32, 5.8), reference.sharpBilinear(5.8, 1), 1e-5);
}
