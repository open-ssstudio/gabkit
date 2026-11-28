//! gk_env3d: the optional environment-effects module of the 3D renderer (docs/3d.md "Environment module hooks"): the interaction field (G3-5a)
//! and the ground fog (G3-4d), and rain (G3-5b), and flat water (G3-4g). It depends on the host's gpu module (`gk_host`) and is
//! reached only through the renderer's public hooks (`gpu.hooks3d`); the renderer never imports it, so a game that does not import `gk_env3d`
//! compiles none of this code or its shaders. A game adds it in its build: `exe.root_module.addImport("gk_env3d", host_dep.module("gk_env3d"))`.
const std = @import("std");

const field3d = @import("src/env3d/field3d.zig");
const ground_fog = @import("src/env3d/ground_fog.zig");
const rain = @import("src/env3d/rain.zig");
const water = @import("src/env3d/water.zig");

pub const shaders = @import("src/env3d/shaders.zig");

/// The interaction field: a window of the ground that follows a point, a fragment sim and the stamps a game pushes into it.
/// Create it with `Field3d.init(allocator, &drawer, config)`. `Field3d.layer()` steps it inside a frame; `Field3d.modulation()` plugs it into `Fog3d`.
pub const Field3d = field3d.Field;
pub const FieldCore3d = field3d.Core;
pub const FieldConfig3d = field3d.Config;
pub const FieldParams3d = field3d.Params;
pub const FieldCapsule3d = field3d.Capsule;
pub const FieldDisc3d = field3d.Disc;
pub const FieldBurst3d = field3d.Burst;
pub const FieldStats3d = field3d.Stats;
/// The stamps one field step takes (`Field3d.capsule`, `disc`, `burst`); the ones past it are counted in `FieldStats3d.dropped`.
pub const field_max_stamps = field3d.max_stamps;
/// The crowd splat's limits (`FieldConfig3d.crowd_capacity`, `Field3d.crowd`): points a field takes (at most) and batches a step takes.
pub const field_max_crowd_capacity = field3d.max_crowd_capacity;
pub const field_max_crowd_batches = field3d.max_crowd_batches;

/// Ground fog: `GroundFogEffect` is the effect object (one per game); `GroundFog3d` the settings of a scene.
pub const GroundFogEffect = ground_fog.GroundFogEffect;
pub const GroundFogStats = ground_fog.Stats;
pub const GroundFog3d = ground_fog.GroundFog3d;
pub const GroundFogCarver3d = ground_fog.GroundFogCarver;
pub const GroundFogField3d = ground_fog.GroundFogField;
pub const GroundFogHint3d = ground_fog.GroundFogHint;
pub const ground_fog_max_lights = ground_fog.fog_max_lights;
pub const ground_fog_max_carvers = ground_fog.ground_fog_max_carvers;
/// The ground fog's CPU half, which the tests pin: its seamless noise texture (`ground_fog_noise_size` squared bytes for a seed) and the
/// grid's index buffer for a resolution.
pub const ground_fog_noise = ground_fog.groundFogNoise;
pub const ground_fog_indices = ground_fog.groundFogIndices;
pub const ground_fog_noise_size = ground_fog.gfog_noise_size;

/// Rain: `RainEffect` is the effect object (one per game); `Rain3d` the settings of a scene (`Scene3d.effects`, with `Scene3d.wet` for the wet
/// surfaces and `Instance3d.occluder` for the roofs). `Rain3d.wetFor` gives the scene's `Wet3d` the rain's intensity, clock and floor.
pub const RainEffect = rain.RainEffect;
pub const RainStats = rain.Stats;
pub const RainHint3d = rain.Hint;
pub const Rain3d = rain.Rain3d;
pub const RainDrops3d = rain.Drops;
pub const RainVolume3d = rain.Volume;
pub const RainOcclusion3d = rain.Occlusion;
/// Lightning: `Flash3d{ start, duration, seed }`, `flashLevel3d` (the 0 to 1 envelope) and `flashLighting3d` (the `Lighting3d` with a flash added).
pub const Flash3d = rain.Flash;
pub const FlashLook3d = rain.FlashLook;
pub const flashLevel3d = rain.flashLevel;
pub const flashLighting3d = rain.flashLighting;
/// The rain's CPU half, which the tests pin: where a drop is and how many there are.
pub const rain_streak_count = rain.streakCount;
pub const rain_splash_count = rain.splashCount;

pub const Water3d = water.Water3d;
pub const WaterEffect = water.WaterEffect;
pub const WaterHint = water.WaterHint;
pub const WaterStats = water.Stats;
pub const water_map_side = water.map_side;

test {
    _ = field3d;
    _ = ground_fog;
    _ = rain;
    _ = @import("tests/env3d/ground_fog3d.zig");
    _ = @import("tests/env3d/format_prewarm.zig");
    _ = @import("tests/env3d/rain3d.zig");
    _ = @import("tests/env3d/field3d.zig");
    _ = @import("tests/env3d/water3d.zig");
}

test "committed env3d shaders match the recorded SHA-256 digests" {
    const manifest = @embedFile("shaders/env3d/SHA256SUMS");
    // A source hash covers the source, then what it includes (the shared classic-fog.glsl last).
    inline for (.{
        .{ "ground-fog.vert", "ground-fog.vert", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-lit.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-fx.vert", "ground-fog.vert", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-fx.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-fx-lit.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-shafts.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-motion.vert", "ground-fog.vert", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-motion.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-motion-lit.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "ground-fog-motion-shafts.frag", "ground-fog.frag", "ground-fog.glsl", "../classic-fog.glsl" },
        .{ "field-sim.frag", "field-sim.frag" },
        .{ "field-debug.frag", "field-debug.frag" },
        .{ "rain.vert", "rain.vert", "rain.glsl" },
        .{ "splash.vert", "splash.vert", "rain.glsl" },
        .{ "rain.frag", "rain.frag", "../classic-fog.glsl" },
        .{ "rain-fog.frag", "rain.frag", "../classic-fog.glsl" },
        .{ "field-crowd.vert", "field-crowd.vert" },
        .{ "field-crowd.frag", "field-crowd.frag" },
        .{ "water-surface.vert", "water-surface.vert" },
        .{ "water-surface.frag", "water-surface.frag", "../classic-fog.glsl", "water-shore.glsl" },
        .{ "water-surface-fog.frag", "water-surface.frag", "../classic-fog.glsl", "water-shore.glsl" },
        .{ "water-reflect.frag", "water-reflect.frag", "water-shore.glsl" },
        .{ "water-wave.frag", "water-wave.frag" },
        .{ "water-source.vert", "water-source.vert" },
        .{ "water-source.frag", "water-source.frag" },
    }) |pair| {
        const name = pair[0];
        const source_name = pair[1];
        const source = @embedFile("shaders/env3d/" ++ source_name) ++ (if (pair.len >= 3) @embedFile("shaders/env3d/" ++ pair[2]) else "") ++
            (if (pair.len == 4) @embedFile("shaders/env3d/" ++ pair[3]) else "");
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        var header_buf: [3 + "GabKit source SHA-256: ".len + 64 + 1]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "// GabKit source SHA-256: {s}\n", .{std.fmt.bytesToHex(digest, .lower)});
        try std.testing.expect(std.mem.startsWith(u8, @embedFile("shaders/env3d/" ++ name ++ ".msl"), header));
        try std.testing.expect(hasSpirvSourceHash(@embedFile("shaders/env3d/" ++ name ++ ".spv"), header[3 .. header.len - 1]));
        inline for (.{ "", ".msl", ".spv" }) |suffix| {
            const file = if (suffix.len == 0) source_name else name ++ suffix;
            const bytes = @embedFile("shaders/env3d/" ++ file);
            var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
            while (lines.next()) |line| {
                if (!std.mem.eql(u8, line[66..], file)) continue;
                var actual: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                const hex = std.fmt.bytesToHex(actual, .lower);
                try std.testing.expectEqualStrings(line[0..64], &hex);
                break;
            } else return error.MissingShaderDigest;
        }
    }
}

fn hasSpirvSourceHash(bytes: []const u8, marker: []const u8) bool {
    var offset: usize = 20;
    while (offset + 4 <= bytes.len) {
        const instruction = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        const length = (instruction >> 16) * 4;
        if (length == 0 or length > bytes.len - offset) return false;
        if (instruction & 0xffff == 4 and
            std.mem.eql(u8, marker, std.mem.sliceTo(bytes[offset + 4 ..][0 .. length - 4], 0))) return true;
        offset += length;
    }
    return false;
}
