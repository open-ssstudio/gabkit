//! Post-processing: quality tiers, effect parameters, the world render target and the bloom chain's textures.
//! The drawer owns all of it (docs/host.md, "Render targets and post-processing"); a game sets a `Config` once, hands
//! the drawer `Layer.post_world` / `Layer.post` around its world layers and fills a `Params` each frame.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const draw = host.ui.draw;
const batch = @import("batch.zig");
const dev = @import("device.zig");

pub const Texture = batch.Texture;

/// Mip levels the bloom chain can have at most.
pub const max_mips = 6;

/// A quality tier: world target scale, bloom depth and which effects run. The table is in docs/host.md.
pub const Quality = enum {
    /// No post at all: `post_world` and `post` are no-ops, no pass or target exists, output is unchanged.
    off,
    low,
    medium,
    high,
};

pub const Effects = packed struct {
    bloom: bool = false,
    grade: bool = false,
    vignette: bool = false,
    flash: bool = false,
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

    pub const Resolved = struct { scale: f32, mips: u8, effects: Effects };

    pub fn resolve(config: Config) Resolved {
        const tier: Resolved = switch (config.quality) {
            .off => .{ .scale = 1, .mips = 0, .effects = .{} },
            .low => .{ .scale = 0.5, .mips = 0, .effects = .{ .grade = true, .vignette = true, .flash = true } },
            .medium => .{ .scale = 0.75, .mips = 3, .effects = .{ .bloom = true, .grade = true, .vignette = true, .flash = true } },
            .high => .{ .scale = 1, .mips = 5, .effects = .{ .bloom = true, .grade = true, .vignette = true, .flash = true } },
        };
        var out = tier;
        if (config.scale) |scale| out.scale = std.math.clamp(scale, 0.25, 1);
        if (config.bloom_mips) |mips| out.mips = @min(mips, max_mips);
        if (config.effects) |effects| out.effects = effects;
        if (out.mips == 0) out.effects.bloom = false;
        return out;
    }

    pub fn active(config: Config) bool {
        return config.quality != .off;
    }
};

/// The tier a game gets without choosing one. SDL exposes no GPU memory or tier query, so this reads the device name:
/// software rasterizers and known low-end mobile GPUs get `low`; desktop and Apple GPUs get `high`; anything else
/// `medium`. A game can override it with `Drawer.setPostConfig`; nothing switches tiers by itself during a run.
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
    if (has(name, "mali") or has(name, "powervr") or has(name, "videocore") or has(name, "immortalis")) {
        // Immortalis and the newest Mali (G7xx and up) are the exceptions among Arm parts.
        return if (has(name, "immortalis") or has(name, "g710") or has(name, "g715") or has(name, "g720") or has(name, "g925")) .medium else .low;
    }
    if (has(name, "adreno")) {
        // Adreno 6xx and older are the low end; 7xx and up are mid-range or better.
        return if (has(name, "adreno (tm) 7") or has(name, "adreno 7") or has(name, "adreno (tm) 8") or has(name, "adreno 8")) .medium else .low;
    }
    if (has(name, "nvidia") or has(name, "geforce") or has(name, "radeon") or has(name, "apple") or has(name, "intel(r) arc")) return .high;
    return .medium;
}

pub const Bloom = struct {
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
    /// A strip LUT (N * N wide, N high: 256 x 16 or 1024 x 32): N slices of N x N, slice index = blue, then green
    /// downwards, red across. Null or strength 0 skips the grade.
    lut: ?Texture = null,
    strength: f32 = 0,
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

/// Per-frame parameters of `Layer.post`. Every effect is neutral at its defaults, so `.{}` is a plain copy of the world
/// target to the screen. Plain data: filling it allocates nothing.
pub const Params = struct {
    bloom: Bloom = .{},
    grade: Grade = .{},
    vignette: Vignette = .{},
    flash: Flash = .{},
};

pub const Pass = union(enum) {
    none,
    /// The world pass: draws the world layers into the world target.
    world,
    /// Bloom level `i`, from the world target (the prefilter) or from level `i - 1`.
    down: u8,
    /// Bloom level `i`, from level `i + 1`, added into level `i`.
    up: u8,
};

/// Layout of the `Params` block in post-composite.frag.
pub const CompositeUniform = extern struct {
    flash: [4]f32,
    vignette: [4]f32,
    shape: [4]f32,
    grade: [4]f32,
};

/// Layout of the `Params` blocks in post-down.frag (texel, threshold) and post-up.frag (texel, with the scatter in z).
pub const BloomUniform = extern struct {
    texel: [4]f32,
    threshold: [4]f32,
};

fn unit(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255.0;
}

fn clamp01(v: f32) f32 {
    return if (std.math.isNan(v)) 0 else std.math.clamp(v, 0, 1);
}

/// The composite pass's uniform block for `params` under `effects`. `bloom` says the chain ran and its level 0 is
/// bound; `lut_size` is the LUT's N, or 0 when there is none. An effect that is off or at zero gets a zero amount,
/// which the shader skips with a branch.
pub fn compositeUniform(params: Params, effects: Effects, bloom: bool, lut_size: u32) CompositeUniform {
    const v = params.vignette;
    const f = params.flash;
    const grade_on = effects.grade and lut_size >= 2 and params.grade.lut != null;
    const end = @max(v.radius + @max(v.softness, 0.0001), v.radius + 0.0001);
    return .{
        .flash = .{ unit(f.color.r), unit(f.color.g), unit(f.color.b), if (effects.flash) clamp01(f.amount) else 0 },
        .vignette = .{ unit(v.color.r), unit(v.color.g), unit(v.color.b), if (effects.vignette) clamp01(v.intensity) else 0 },
        .shape = .{
            v.radius,
            end,
            if (bloom and effects.bloom) @max(params.bloom.intensity, 0) else 0,
            if (grade_on) clamp01(params.grade.strength) else 0,
        },
        .grade = .{ @floatFromInt(lut_size), 0, 0, 0 },
    };
}

/// The N of a strip LUT texture, or null when its size is not N * N by N with 2 <= N <= 64.
pub fn lutSize(texture: Texture) ?u32 {
    const n = texture.height;
    if (n < 2 or n > 64 or texture.width != n * n) return null;
    return n;
}

/// Size of bloom level `i` for a world target of `w` x `h`: half per level, at least 1.
pub fn mipSize(w: u32, h: u32, i: usize) [2]u32 {
    const shift: u5 = @intCast(i + 1);
    return .{ @max(1, w >> shift), @max(1, h >> shift) };
}

/// The world target's size for a drawable of `out_w` x `out_h`.
pub fn physicalSize(config: Config, out_w: u32, out_h: u32) [2]u32 {
    const scale = config.resolve().scale;
    const w: f32 = @floatFromInt(out_w);
    const h: f32 = @floatFromInt(out_h);
    return .{ @max(1, @as(u32, @intFromFloat(@round(w * scale)))), @max(1, @as(u32, @intFromFloat(@round(h * scale)))) };
}

/// Bloom levels that run for a world target of `w` x `h`: the tier's, but never below one texel.
pub fn mipCount(config: Config, w: u32, h: u32) u8 {
    const resolved = config.resolve();
    if (!resolved.effects.bloom) return 0;
    const limit = std.math.log2_int(u32, @max(1, @min(w, h)));
    return @intCast(@min(@as(u32, resolved.mips), limit));
}

/// The drawer's post state: the configuration and the GPU targets, created and resized only at a frame boundary
/// (`Drawer.ensurePost`).
pub const State = struct {
    enabled: bool = false,
    config: Config = .{},
    world: ?*sdl.SDL_GPUTexture = null,
    mips: [max_mips]?*sdl.SDL_GPUTexture = @splat(null),
    mip_count: u8 = 0,
    /// The drawable the targets were made for, and the world target's size.
    out_w: u32 = 0,
    out_h: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Targets created over the drawer's life (resizes and tier changes show here).
    created: u32 = 0,

    pub fn on(state: State) bool {
        return state.enabled and state.config.active();
    }

    pub fn release(state: *State, device: dev.Device) void {
        if (state.world) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        for (&state.mips) |*m| {
            if (m.*) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
            m.* = null;
        }
        state.world = null;
        state.mip_count = 0;
        state.width = 0;
        state.height = 0;
        state.out_w = 0;
        state.out_h = 0;
    }

    /// Makes the targets match `config` for a drawable of `out_w` x `out_h`; does nothing when they already do.
    /// Creates textures: call it outside the compose window or inside a `Boundary`.
    pub fn ensure(state: *State, device: dev.Device, out_w: u32, out_h: u32) !void {
        const size = physicalSize(state.config, out_w, out_h);
        const mips = mipCount(state.config, size[0], size[1]);
        if (state.world != null and state.width == size[0] and state.height == size[1] and state.mip_count == mips) {
            state.out_w = out_w;
            state.out_h = out_h;
            return;
        }
        var next: State = .{ .enabled = state.enabled, .config = state.config, .created = state.created };
        errdefer next.release(device);
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        next.world = try device.image(size[0], size[1], 1, dev.rgba, usage, false);
        next.created += 1;
        for (0..mips) |i| {
            const s = mipSize(size[0], size[1], i);
            next.mips[i] = try device.image(s[0], s[1], 1, dev.rgba, usage, false);
            next.created += 1;
            next.mip_count = @intCast(i + 1);
        }
        next.width = size[0];
        next.height = size[1];
        next.out_w = out_w;
        next.out_h = out_h;
        state.release(device);
        state.* = next;
    }

    /// GPU memory of the targets now.
    pub fn bytes(state: State) u64 {
        if (state.world == null) return 0;
        var total = dev.textureBytes(state.width, state.height, 1, 1, dev.rgba);
        for (0..state.mip_count) |i| {
            const s = mipSize(state.width, state.height, i);
            total += dev.textureBytes(s[0], s[1], 1, 1, dev.rgba);
        }
        return total;
    }
};

test "tier resolution" {
    const low = (Config{ .quality = .low }).resolve();
    try std.testing.expectEqual(@as(f32, 0.5), low.scale);
    try std.testing.expect(!low.effects.bloom and low.effects.grade);
    const high = (Config{ .quality = .high }).resolve();
    try std.testing.expectEqual(@as(u8, 5), high.mips);
    const custom = (Config{ .quality = .high, .scale = 0.1, .bloom_mips = 0 }).resolve();
    try std.testing.expectEqual(@as(f32, 0.25), custom.scale);
    try std.testing.expect(!custom.effects.bloom);
    try std.testing.expectEqual(@as(u8, 3), mipCount(.{ .quality = .medium }, 800, 600));
    try std.testing.expectEqual(@as(u8, 2), mipCount(.{ .quality = .high, .bloom_mips = 5 }, 4, 4));
}

test "default tier by device name" {
    try std.testing.expectEqual(Quality.low, pickQuality("llvmpipe (LLVM 19.1.7, 256 bits)"));
    try std.testing.expectEqual(Quality.low, pickQuality("Mali-G52 MC2"));
    try std.testing.expectEqual(Quality.medium, pickQuality("Mali-G715"));
    try std.testing.expectEqual(Quality.low, pickQuality("Adreno (TM) 619"));
    try std.testing.expectEqual(Quality.high, pickQuality("NVIDIA GeForce RTX 3060"));
    try std.testing.expectEqual(Quality.medium, pickQuality("Mystery GPU"));
}
