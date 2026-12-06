//! Graphics presets (docs/host.md "Graphics presets"): a low, medium or high level for the player's device, as plain data
//! and a few small functions that lower what a game asked for.
//!
//! A preset is a ceiling. It lowers an effect's level, shrinks a budget or switches an effect off. It never turns on an
//! effect the game does not use and it never raises a value the game chose, so `high` hands the game's own settings back.
//! Nothing here touches the GPU or keeps state: the game picks a `Setting` (its own saved choice, `.auto` by default),
//! builds a `Preset` once, and passes its per-frame values through the preset on their way to the drawer.
const std = @import("std");
const post = @import("post.zig");
const light = @import("light.zig");
const s3 = @import("scene3d.zig");

/// The three graphics levels, from the cheapest to the most expensive. `Preset.of` gives the ceilings of each one.
pub const Level = enum { low, medium, high };

/// What the player chose: `auto` lets the device decide, the others force a level on any device. A game stores this
/// value in its own settings; GabKit writes no file for it.
pub const Setting = enum {
    /// Use the level that suits this GPU (`Setting.level`).
    auto,
    low,
    medium,
    high,

    /// The level this choice gives on the GPU called `gpu_name`. A forced level ignores the name, so a developer can profile
    /// at `high` on a phone.
    pub fn level(setting: Setting, gpu_name: []const u8) Level {
        return switch (setting) {
            .auto => deviceLevel(gpu_name),
            .low => .low,
            .medium => .medium,
            .high => .high,
        };
    }
};

/// The level `Setting.auto` gives a device. It reads the GPU name like `post.pickQuality`, so it is a guess made once from the
/// name: nothing is timed and nothing changes during a run. An unknown GPU gets `medium`.
fn deviceLevel(gpu_name: []const u8) Level {
    return switch (post.pickQuality(gpu_name)) {
        .off, .low => .low,
        .medium => .medium,
        .high => .high,
    };
}

/// The most the sun's and the lights' shadow maps may use (`Preset.shadows`).
pub const ShadowLimit = struct {
    /// Cascades of the sun's shadow map.
    cascades: u8,
    /// Size in pixels of one sun cascade.
    sun_resolution: u32,
    /// Size in pixels of the map of one light.
    light_resolution: u32,
    /// Spot lights that cast shadows.
    spots: u8,
    /// Point lights that cast shadows.
    points: u8,
    /// Force `Shadows.simple_casters` on: models baked with `shadow_ratio` draw their simplified caster list into every map, whatever
    /// the game asked for. False leaves the game's choice.
    simple_casters: bool = false,
};

/// The most ambient occlusion may cost (`Preset.ao`).
pub const AoLimit = struct {
    quality: s3.AoQuality,
    /// Compute the occlusion at half the resolution even if the game asked for full.
    force_half_resolution: bool,
};

/// The most depth of field may cost (`Preset.dof`).
pub const DofLimit = struct {
    quality: s3.DofQuality,
    /// False drops `Dof3d.near_spread`, which makes the scene pay for the full-size gather at any level.
    near_spread: bool,
};

/// The most the ground fog may cost (`GroundFog3d.limited` in `gk_env3d`).
pub const GroundFogLimit = struct {
    /// The most quads per side of the fog's grid.
    resolution: u16,
    /// The most local lights that march the fog's shadow (`GroundFog3d.light_shadows`).
    light_shadows: u8,
};

/// The result of `Preset.shadowsAndBlobs`.
pub const ShadowsAndBlobs = struct { shadows: ?s3.Shadows, crowd_blobs: ?s3.Blob };

/// The blob `Preset.shadowsAndBlobs` gives a crowd at `low`: a soft ellipse of 0.45 m (in the unit's own scale), dark enough to ground a character and light enough
/// that a dense crowd does not turn the ground black where the blobs overlap.
pub const default_crowd_blob: s3.Blob = .{ .radius = .{ 0.45, 0.45 }, .opacity = 0.35, .softness = 0.7 };

/// The ceilings of one level. Get one with `of(level)` or `init(setting, gpu_name)`, or from `Drawer.graphicsPreset`. The fields are
/// public so a game can read or adjust them, for example to keep the fog at `low` on a build that shows its menu over the 3D scene.
pub const Preset = struct {
    level: Level,
    /// Post-processing tier (bloom depth, HDR and the cheap effects).
    post_quality: post.Quality,
    /// 2D lighting tier.
    light_quality: light.Quality,
    /// Null switches every shadow map off.
    shadow_limit: ?ShadowLimit,
    /// Null switches ambient occlusion off.
    ao_limit: ?AoLimit,
    /// Null switches depth of field off.
    dof_limit: ?DofLimit,
    /// The most detailed level the volumetric fog may have.
    fog_quality: s3.FogQuality,
    /// False turns soft particles off, which frees the kept scene depth.
    soft_particles: bool,
    /// Null switches the ground fog off.
    ground_fog_limit: ?GroundFogLimit,
    /// False switches `Instance3d.outline` off (the hull draw of every outlined primitive).
    outline: bool,
    /// False switches `Instance3d.silhouette` off. It stays on at every level: a character behind a wall must stay readable.
    silhouette: bool,
    /// The most the wet surfaces of rain may cost (`Preset.wet`).
    wet_quality: s3.WetQuality3d = .full,
    /// The share of a particle budget a game keeps, in percent.
    particle_percent: u8,
    /// The tallest world render target in pixels for a game in pixel-art mode (`PostConfig.pixel_height`); 0 is no ceiling.
    pixel_height: u32,

    /// The preset of a level.
    pub fn of(level: Level) Preset {
        return switch (level) {
            .low => .{
                .level = .low,
                .post_quality = .low,
                .light_quality = .low,
                .shadow_limit = null,
                .ao_limit = null,
                .dof_limit = null,
                .fog_quality = .low,
                .soft_particles = false,
                .ground_fog_limit = null,
                .outline = false,
                .silhouette = true,
                .wet_quality = .cheap,
                .particle_percent = 25,
                .pixel_height = 360,
            },
            .medium => .{
                .level = .medium,
                .post_quality = .medium,
                .light_quality = .medium,
                .shadow_limit = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 512, .spots = 1, .points = 0, .simple_casters = true },
                .ao_limit = .{ .quality = .low, .force_half_resolution = true },
                .dof_limit = .{ .quality = .low, .near_spread = false },
                .fog_quality = .medium,
                .soft_particles = true,
                .ground_fog_limit = .{ .resolution = 128, .light_shadows = 0 },
                .outline = true,
                .silhouette = true,
                .wet_quality = .cheap,
                .particle_percent = 50,
                .pixel_height = 0,
            },
            .high => .{
                .level = .high,
                .post_quality = .high,
                .light_quality = .high,
                .shadow_limit = .{ .cascades = 4, .sun_resolution = 4096, .light_resolution = 2048, .spots = 4, .points = 4 },
                .ao_limit = .{ .quality = .ultra, .force_half_resolution = false },
                .dof_limit = .{ .quality = .high, .near_spread = true },
                .fog_quality = .high,
                .soft_particles = true,
                .ground_fog_limit = .{ .resolution = 512, .light_shadows = 4 },
                .outline = true,
                .silhouette = true,
                .wet_quality = .full,
                .particle_percent = 100,
                .pixel_height = 0,
            },
        };
    }

    /// The preset a player's choice gives on this GPU: `.auto` picks the device's level, anything else forces it.
    pub fn init(setting: Setting, gpu_name: []const u8) Preset {
        return of(setting.level(gpu_name));
    }

    /// The game's post config with its tier lowered to the preset's (an `.off` tier stays off) and, for a game in pixel-art mode,
    /// its world height capped. The explicit overrides (`bloom_mips`, `effects`, `scale`) are capped at what the preset's tier
    /// gives, and a null override stays null. `high` returns the config as it is. Pass the result to `Drawer.enablePost` or
    /// `Drawer.setPostConfig`; both are safe to call again when the level changes.
    pub fn postConfig(preset: Preset, game: post.Config) post.Config {
        var out = game;
        out.quality = lowerOf(post.Quality, game.quality, preset.post_quality);
        if (game.pixel_height != 0 and preset.pixel_height != 0) out.pixel_height = @min(game.pixel_height, preset.pixel_height);
        if (preset.post_quality == .high) return out;
        const tier = (post.Config{ .quality = preset.post_quality }).resolve();
        if (out.bloom_mips) |mips| out.bloom_mips = @min(mips, tier.mips);
        if (out.scale) |scale| out.scale = @min(scale, tier.scale);
        if (out.effects) |effects| {
            const Bits = @Int(.unsigned, @bitSizeOf(post.Effects));
            out.effects = @bitCast(@as(Bits, @bitCast(effects)) & @as(Bits, @bitCast(tier.effects)));
        }
        return out;
    }

    /// The game's 2D lighting config with its tier lowered to the preset's. The explicit overrides (`scale`, `max_lights`,
    /// `normal_maps`) are capped at what the preset's tier gives, and a null override stays null. `high` returns the config as it is.
    pub fn lightConfig(preset: Preset, game: light.Config) light.Config {
        var out = game;
        out.quality = lowerOf(light.Quality, game.quality, preset.light_quality);
        if (preset.light_quality == .high) return out;
        const tier = (light.Config{ .quality = preset.light_quality }).resolve();
        if (out.scale) |scale| out.scale = @min(scale, tier.scale);
        if (out.max_lights) |n| out.max_lights = @min(n, tier.max_lights);
        if (out.normal_maps) |on| out.normal_maps = on and tier.normal_maps;
        return out;
    }

    /// The game's shadow settings for `Scene3d.shadows` and `LightsHint.shadows`: null when the preset has no shadows or the
    /// game asked for none, otherwise each count and size at most the preset's.
    pub fn shadows(preset: Preset, game: ?s3.Shadows) ?s3.Shadows {
        const limit = preset.shadow_limit orelse return null;
        var out = game orelse return null;
        out.cascades = @min(out.cascades, limit.cascades);
        out.sun_resolution = @min(out.sun_resolution, limit.sun_resolution);
        out.light_resolution = @min(out.light_resolution, limit.light_resolution);
        out.spots = @min(out.spots, limit.spots);
        out.points = @min(out.points, limit.points);
        out.simple_casters = out.simple_casters or limit.simple_casters;
        return out;
    }

    /// The game's ambient occlusion for `Scene3d.ao`: null when off in the preset or the game, otherwise at most the preset's level.
    pub fn ao(preset: Preset, game: ?s3.Ao3d) ?s3.Ao3d {
        const limit = preset.ao_limit orelse return null;
        var out = game orelse return null;
        out.quality = lowerOf(s3.AoQuality, out.quality, limit.quality);
        out.half_resolution = out.half_resolution or limit.force_half_resolution;
        return out;
    }

    /// The game's depth of field for `Scene3d.dof`: null when off in the preset or the game, otherwise at most the preset's level.
    pub fn dof(preset: Preset, game: ?s3.Dof3d) ?s3.Dof3d {
        const limit = preset.dof_limit orelse return null;
        var out = game orelse return null;
        out.quality = lowerOf(s3.DofQuality, out.quality, limit.quality);
        out.near_spread = out.near_spread and limit.near_spread;
        return out;
    }

    /// The game's volumetric fog for `Scene3d.fog`, with its grid level at most the preset's. The fog stays on at every level.
    pub fn fog(preset: Preset, game: ?s3.Fog3d) ?s3.Fog3d {
        var out = game orelse return null;
        out.quality = lowerOf(s3.FogQuality, out.quality, preset.fog_quality);
        return out;
    }

    /// The game's outline for `Instance3d.outline` (or `VatInstance3d.outline`): null at `low`, otherwise as the game asked.
    pub fn outlineOf(preset: Preset, game: ?s3.Outline) ?s3.Outline {
        return if (preset.outline) game else null;
    }

    /// The game's see-through silhouette for `Instance3d.silhouette`: null when the preset has none, otherwise as the game asked.
    pub fn silhouetteOf(preset: Preset, game: ?s3.Silhouette) ?s3.Silhouette {
        return if (preset.silhouette) game else null;
    }

    /// The game's wet surfaces for `Scene3d.wet`: `quality` is at most the preset's, so `low` and `medium` shade the wetness cheaply
    /// (no puddles, ripples or glints) and `high` hands the settings back.
    pub fn wet(preset: Preset, game: ?s3.Wet3d) ?s3.Wet3d {
        var out = game orelse return null;
        out.quality = lowerOf(s3.WetQuality3d, out.quality, preset.wet_quality);
        return out;
    }

    /// The shadow maps and the crowd's blob shadows of a scene, decided together, because a level without shadow maps is what puts the blobs in.
    /// `shadows` is for `Scene3d.shadows` (as `Preset.shadows`) and `crowd_blobs` for `Scene3d.crowd_blobs`. Pass the shadows the game asked for, before
    /// any preset lowered them, and the blob it wants under its crowd or null. A level without shadow maps (`low`) gives a game that asked for
    /// shadows a blob under every crowd unit instead: `game_blob`, else `default_crowd_blob`. At `medium` and `high` the real shadows stand
    /// and `crowd_blobs` is `game_blob` as it was. A game that asked for no shadows gets none. Pass `crowd_blobs` to a hero's `Instance3d.blob`
    /// too when the heroes should look the same; the preset does not touch an instance's own blob.
    pub fn shadowsAndBlobs(preset: Preset, game_shadows: ?s3.Shadows, game_blob: ?s3.Blob) ShadowsAndBlobs {
        const swap = preset.shadow_limit == null and game_shadows != null;
        return .{ .shadows = preset.shadows(game_shadows), .crowd_blobs = if (swap) game_blob orelse default_crowd_blob else game_blob };
    }

    /// Whether `Scene3d.soft_particles` may stay on.
    pub fn softParticles(preset: Preset, game: bool) bool {
        return game and preset.soft_particles;
    }

    /// A particle budget (a `max_particles` or an emit count) scaled to the preset's share, at least 1 for a budget above 0.
    pub fn particleBudget(preset: Preset, game: u32) u32 {
        if (game == 0) return 0;
        return @max(1, @as(u32, @intCast(@as(u64, game) * preset.particle_percent / 100)));
    }
};

/// The lower of two values of an enum declared from cheapest to dearest.
fn lowerOf(comptime E: type, a: E, b: E) E {
    return if (@intFromEnum(a) <= @intFromEnum(b)) a else b;
}

test "graphics preset: the level of a device" {
    const cases = [_]struct { []const u8, Level }{
        .{ "llvmpipe (LLVM 19.1.7, 256 bits)", .low },
        .{ "Mali-G57 MC2", .low },
        .{ "Adreno (TM) 660", .low },
        .{ "PowerVR Rogue GE8320", .low },
        .{ "Mali-G78 MP14", .medium },
        .{ "Immortalis-G720 MC12", .medium },
        .{ "Adreno (TM) 740", .medium },
        .{ "Mystery GPU", .medium },
        .{ "NVIDIA GeForce RTX 3060", .high },
        .{ "Apple M2", .high },
    };
    for (cases) |case| {
        std.testing.expectEqual(case[1], deviceLevel(case[0])) catch |err| {
            std.debug.print("deviceLevel(\"{s}\")\n", .{case[0]});
            return err;
        };
    }
}

test "graphics preset: auto follows the device and a forced level ignores it" {
    try std.testing.expectEqual(Level.low, Setting.auto.level("Mali-G57 MC2"));
    try std.testing.expectEqual(Level.high, Setting.auto.level("NVIDIA GeForce RTX 3060"));
    for ([_][]const u8{ "Mali-G57 MC2", "NVIDIA GeForce RTX 3060", "" }) |name| {
        try std.testing.expectEqual(Level.low, Setting.low.level(name));
        try std.testing.expectEqual(Level.medium, Setting.medium.level(name));
        try std.testing.expectEqual(Level.high, Setting.high.level(name));
    }
    try std.testing.expectEqual(Level.high, Preset.init(.high, "Mali-G57 MC2").level);
    try std.testing.expectEqual(Level.low, Preset.init(.auto, "Mali-G57 MC2").level);
}

/// A game that asks for the most of everything, to see what each level takes away.
fn maximal() struct { shadows: s3.Shadows, ao: s3.Ao3d, dof: s3.Dof3d, fog: s3.Fog3d } {
    return .{
        .shadows = .{ .cascades = 4, .sun_resolution = 4096, .light_resolution = 2048, .spots = 4, .points = 4 },
        .ao = .{ .quality = .ultra, .half_resolution = false },
        .dof = .{ .focus = .{ .band = .{} }, .quality = .high, .near_spread = true },
        .fog = .{ .quality = .high },
    };
}

test "graphics preset: low switches the expensive effects off" {
    const p = Preset.of(.low);
    const game = maximal();
    try std.testing.expectEqual(@as(?s3.Shadows, null), p.shadows(game.shadows));
    try std.testing.expectEqual(@as(?s3.Ao3d, null), p.ao(game.ao));
    try std.testing.expectEqual(@as(?s3.Dof3d, null), p.dof(game.dof));
    try std.testing.expect(!p.softParticles(true));
    try std.testing.expectEqual(s3.FogQuality.low, p.fog(game.fog).?.quality);
    const config = p.postConfig(.{ .quality = .high, .hdr = true, .pixel_height = 620 });
    try std.testing.expectEqual(post.Quality.low, config.quality);
    try std.testing.expectEqual(@as(u32, 360), config.pixel_height);
    try std.testing.expect(!config.resolve().hdr);
}

test "graphics preset: low swaps the crowd's shadow maps for blobs" {
    const asked: s3.Shadows = .{};
    const own: s3.Blob = .{ .radius = .{ 1, 1 }, .opacity = 0.2 };
    const low = Preset.of(.low).shadowsAndBlobs(asked, null);
    try std.testing.expectEqual(@as(?s3.Shadows, null), low.shadows);
    try std.testing.expectEqual(@as(?s3.Blob, default_crowd_blob), low.crowd_blobs);
    try std.testing.expectEqual(@as(?s3.Blob, own), Preset.of(.low).shadowsAndBlobs(asked, own).crowd_blobs);
    // A game with no shadows is not given any, and a game's own blob stays its own at every level.
    try std.testing.expectEqual(@as(?s3.Blob, null), Preset.of(.low).shadowsAndBlobs(null, null).crowd_blobs);
    try std.testing.expectEqual(@as(?s3.Blob, own), Preset.of(.low).shadowsAndBlobs(null, own).crowd_blobs);
    for ([_]Level{ .medium, .high }) |level| {
        const p = Preset.of(level);
        try std.testing.expect(p.shadowsAndBlobs(asked, null).shadows != null);
        try std.testing.expectEqual(@as(?s3.Blob, null), p.shadowsAndBlobs(asked, null).crowd_blobs);
        try std.testing.expectEqual(@as(?s3.Blob, own), p.shadowsAndBlobs(asked, own).crowd_blobs);
    }
}

test "graphics preset: low keeps the silhouette and drops the outline" {
    const outline: s3.Outline = .{ .width = 3 };
    const silhouette: s3.Silhouette = .{};
    try std.testing.expectEqual(@as(?s3.Outline, null), Preset.of(.low).outlineOf(outline));
    try std.testing.expectEqual(@as(?s3.Silhouette, silhouette), Preset.of(.low).silhouetteOf(silhouette));
    for ([_]Level{ .medium, .high }) |level| {
        try std.testing.expectEqual(@as(?s3.Outline, outline), Preset.of(level).outlineOf(outline));
        try std.testing.expectEqual(@as(?s3.Silhouette, silhouette), Preset.of(level).silhouetteOf(silhouette));
    }
    for ([_]Level{ .low, .medium, .high }) |level| {
        try std.testing.expectEqual(@as(?s3.Outline, null), Preset.of(level).outlineOf(null));
        try std.testing.expectEqual(@as(?s3.Silhouette, null), Preset.of(level).silhouetteOf(null));
    }
}

test "graphics preset: medium lowers the levels and keeps the cheap forms" {
    const p = Preset.of(.medium);
    const game = maximal();
    const shadows = p.shadows(game.shadows).?;
    try std.testing.expectEqual(@as(u8, 2), shadows.cascades);
    try std.testing.expectEqual(@as(u32, 1024), shadows.sun_resolution);
    try std.testing.expectEqual(@as(u32, 512), shadows.light_resolution);
    try std.testing.expectEqual(@as(u8, 1), shadows.spots);
    try std.testing.expectEqual(@as(u8, 0), shadows.points);
    // Medium forces the simplified casters even when the game switched them off; high leaves the game's choice.
    try std.testing.expect(shadows.simple_casters);
    try std.testing.expect(p.shadows(.{ .simple_casters = false }).?.simple_casters);
    const high_preset = Preset.of(.high);
    try std.testing.expect(!high_preset.shadows(.{ .simple_casters = false }).?.simple_casters);
    try std.testing.expect(high_preset.shadows(.{ .simple_casters = true }).?.simple_casters);
    const ao = p.ao(game.ao).?;
    try std.testing.expectEqual(s3.AoQuality.low, ao.quality);
    try std.testing.expect(ao.half_resolution);
    const dof = p.dof(game.dof).?;
    try std.testing.expectEqual(s3.DofQuality.low, dof.quality);
    try std.testing.expect(!dof.near_spread);
    try std.testing.expectEqual(s3.FogQuality.medium, p.fog(game.fog).?.quality);
    try std.testing.expect(p.softParticles(true));
    try std.testing.expectEqual(post.Quality.medium, p.postConfig(.{ .quality = .high }).quality);
    try std.testing.expectEqual(@as(u32, 620), p.postConfig(.{ .pixel_height = 620 }).pixel_height);
}

test "graphics preset: high hands the game's settings back" {
    const p = Preset.of(.high);
    const game = maximal();
    try std.testing.expectEqual(@as(?s3.Shadows, game.shadows), p.shadows(game.shadows));
    try std.testing.expectEqual(@as(?s3.Ao3d, game.ao), p.ao(game.ao));
    const dof = p.dof(game.dof).?;
    try std.testing.expectEqual(game.dof.quality, dof.quality);
    try std.testing.expect(dof.near_spread);
    try std.testing.expectEqual(game.fog.quality, p.fog(game.fog).?.quality);
    const asked: post.Config = .{ .quality = .medium, .hdr = true, .bloom_mips = 2, .pixel_height = 620 };
    try std.testing.expectEqual(asked, p.postConfig(asked));
    try std.testing.expectEqual(@as(u32, 1000), p.particleBudget(1000));
}

test "graphics preset: a ceiling never turns on or raises what the game chose" {
    for ([_]Level{ .low, .medium, .high }) |level| {
        const p = Preset.of(level);
        try std.testing.expectEqual(@as(?s3.Shadows, null), p.shadows(null));
        try std.testing.expectEqual(@as(?s3.Ao3d, null), p.ao(null));
        try std.testing.expectEqual(@as(?s3.Dof3d, null), p.dof(null));
        try std.testing.expectEqual(@as(?s3.Fog3d, null), p.fog(null));
        try std.testing.expect(!p.softParticles(false));
        try std.testing.expectEqual(post.Quality.off, p.postConfig(.{ .quality = .off }).quality);
        try std.testing.expectEqual(light.Quality.off, p.lightConfig(.{ .quality = .off }).quality);
        // A game that is not in pixel-art mode stays out of it.
        try std.testing.expectEqual(@as(u32, 0), p.postConfig(.{}).pixel_height);
        try std.testing.expectEqual(@as(u32, 0), p.particleBudget(0));
        // Smaller asks stay as they are.
        const small: s3.Shadows = .{ .cascades = 1, .sun_resolution = 256, .light_resolution = 128, .spots = 0, .points = 0 };
        if (p.shadows(small)) |s| try std.testing.expectEqual(small, s);
        const ao: s3.Ao3d = .{ .quality = .low, .half_resolution = true, .radius = 2 };
        if (p.ao(ao)) |a| try std.testing.expectEqual(ao, a);
        const dof: s3.Dof3d = .{ .focus = .{ .band = .{} }, .quality = .low, .near_spread = false };
        if (p.dof(dof)) |d| try std.testing.expectEqual(dof.quality, d.quality);
        const lights = p.lightConfig(.{ .quality = .low });
        try std.testing.expectEqual(light.Quality.low, lights.quality);
        try std.testing.expectEqual(post.Quality.low, p.postConfig(.{ .quality = .low }).quality);
        // The game's own numbers pass through untouched.
        const tuned = p.ao(.{ .quality = .low, .radius = 3.5, .intensity = 2 });
        if (tuned) |a| {
            try std.testing.expectEqual(@as(f32, 3.5), a.radius);
            try std.testing.expectEqual(@as(f32, 2), a.intensity);
        }
    }
}

test "graphics preset: the levels only get cheaper from high to low" {
    const high = Preset.of(.high);
    const medium = Preset.of(.medium);
    const low = Preset.of(.low);
    try std.testing.expect(@intFromEnum(low.post_quality) <= @intFromEnum(medium.post_quality) and @intFromEnum(medium.post_quality) <= @intFromEnum(high.post_quality));
    try std.testing.expect(@intFromEnum(low.fog_quality) <= @intFromEnum(medium.fog_quality) and @intFromEnum(medium.fog_quality) <= @intFromEnum(high.fog_quality));
    try std.testing.expect(medium.shadow_limit.?.cascades <= high.shadow_limit.?.cascades and medium.shadow_limit.?.sun_resolution <= high.shadow_limit.?.sun_resolution);
    try std.testing.expect(@intFromEnum(medium.ao_limit.?.quality) <= @intFromEnum(high.ao_limit.?.quality));
    try std.testing.expect(@intFromEnum(medium.dof_limit.?.quality) <= @intFromEnum(high.dof_limit.?.quality));
    try std.testing.expect(low.particle_percent < medium.particle_percent and medium.particle_percent < high.particle_percent);
}

test "graphics preset: wet surfaces are cheap below high and the game's settings stay" {
    const game: s3.Wet3d = .{ .wetness = 0.8, .puddles = .{ .cover = 0.3 } };
    try std.testing.expectEqual(@as(?s3.Wet3d, null), Preset.of(.low).wet(null));
    try std.testing.expectEqual(s3.WetQuality3d.full, Preset.of(.high).wet(game).?.quality);
    inline for (.{ .low, .medium }) |level| {
        const out = Preset.of(level).wet(game).?;
        try std.testing.expectEqual(s3.WetQuality3d.cheap, out.quality);
        try std.testing.expectEqual(@as(f32, 0.8), out.wetness);
        try std.testing.expectEqual(@as(f32, 0.3), out.puddles.cover);
    }
    // A game that asked for the cheap look keeps it at high.
    try std.testing.expectEqual(s3.WetQuality3d.cheap, Preset.of(.high).wet(.{ .quality = .cheap }).?.quality);
}

test "graphics preset: particle budgets scale and keep one" {
    try std.testing.expectEqual(@as(u32, 250), Preset.of(.low).particleBudget(1000));
    try std.testing.expectEqual(@as(u32, 500), Preset.of(.medium).particleBudget(1000));
    try std.testing.expectEqual(@as(u32, 1), Preset.of(.low).particleBudget(2));
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), Preset.of(.high).particleBudget(std.math.maxInt(u32)));
}

test "graphics preset: explicit post and light overrides stay under the preset's tier" {
    const bloomy: post.Config = .{ .quality = .high, .bloom_mips = 6, .scale = 0.5, .effects = .{ .bloom = true, .grade = true, .grain = true } };
    const medium = Preset.of(.medium).postConfig(bloomy);
    try std.testing.expectEqual(@as(?u8, 3), medium.bloom_mips);
    try std.testing.expectEqual(@as(?f32, 0.5), medium.scale);
    try std.testing.expect(medium.effects.?.bloom and medium.effects.?.grade and !medium.effects.?.vignette and medium.effects.?.grain);
    const low = Preset.of(.low).postConfig(bloomy);
    try std.testing.expectEqual(@as(?u8, 0), low.bloom_mips);
    try std.testing.expect(!low.effects.?.bloom and low.effects.?.grade and !low.effects.?.grain);
    try std.testing.expectEqual(@as(?u8, null), Preset.of(.low).postConfig(.{ .quality = .high }).bloom_mips);
    try std.testing.expectEqual(bloomy, Preset.of(.high).postConfig(bloomy));
    // Overrides below the tier are the game's own.
    try std.testing.expectEqual(@as(?u8, 2), Preset.of(.medium).postConfig(.{ .bloom_mips = 2 }).bloom_mips);

    const lit: light.Config = .{ .quality = .high, .scale = 1, .max_lights = 500, .normal_maps = true };
    const lit_low = Preset.of(.low).lightConfig(lit);
    try std.testing.expectEqual(@as(?f32, 0.25), lit_low.scale);
    try std.testing.expectEqual(@as(?u16, 32), lit_low.max_lights);
    try std.testing.expectEqual(@as(?bool, false), lit_low.normal_maps);
    const lit_medium = Preset.of(.medium).lightConfig(lit);
    try std.testing.expectEqual(@as(?f32, 0.5), lit_medium.scale);
    try std.testing.expectEqual(@as(?u16, 64), lit_medium.max_lights);
    try std.testing.expectEqual(lit, Preset.of(.high).lightConfig(lit));
    try std.testing.expectEqual(@as(?f32, null), Preset.of(.low).lightConfig(.{}).scale);
}
