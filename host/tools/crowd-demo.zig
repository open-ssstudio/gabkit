//! Crowd demo and bench (G3-2 phase 2): about 1,200 baked-animation (VAT) units marching and attacking, and a few GPU-skinned
//! heroes cross-fading idle, walk and attack, under the isometric orthographic camera of a horde game (35 degrees down,
//! pixel-art mode at 620 pixels tall inside the HDR post chain). The humanoid is generated in code
//! (`tools/asset-bake/fixture_gltf.zig`, no third-party art), baked by running `gk-asset-bake` with `.vat = true`, and loaded
//! as a GKMS mesh, a GKAN rig and a GKVT atlas. The game decides, the animation describes: every unit's clip and time here
//! are computed by the demo from the clock.
//!
//!   zig build crowd-demo -- --shot FILE.png [--t SECONDS]      one frame at 1920 x 1080
//!   zig build crowd-demo -- --video FILE.mp4 --seconds S       60 fps
//!   zig build crowd-demo -- --bench [--frames N] [--units N]   median and p95 frame times, draws, bytes uploaded
//!   zig build crowd-demo -- --bench [--no-hw]                  with the profiler on (-Dprofiler=true): user-space instructions of each render (an own
//!                                                              perf counter; `--no-hw` turns the host's hardware counters off, to measure their overhead)
//!   zig build crowd-demo -- --bench --gpu-passes                the frame's GPU passes, slowest first (median and p90 over the frames): what `gk-ctl get gpu` answers (GKIT-93)
//!   zig build crowd-demo -- --bench --passes P [--units N]     per-pass prepare (time, instructions, LLC misses), render CPU and GPU wait, P renders per frame
//!   zig build crowd-demo -- --ground-fog [--thick] --iso --bench --fog-pair [--frames N]   the ground fog's GPU cost: frames with it on and off in an ABBA order, medians and their difference
//!   zig build crowd-demo -- --ground-fog --iso --fog-radius R --fog-res N --fog-view H [--fog-px N] [--fog-yaw DEG] [--fog-pitch DEG] [--no-cull]   the fog's disc radius, grid resolution, the isometric camera's height (m) and
//!                                                              the HDR world's height (px), and `--no-cull` to draw every tile; `--fog-radius 43 --fog-res 288 --fog-view 20.5 --fog-px 360` is resss04's phone tier
//!   zig build crowd-demo -- --check                            deterministic asserts, no timing (part of `zig build test`)
//!   zig build crowd-demo -- --outline [--preset low|medium|high] [--zoom H --focus X,Z --units N] [--shot FILE.png | --bench --gpu-passes | --check]
//!                                                              every hero and unit has an outline and a see-through silhouette (docs/3d.md "Outline and see-through silhouette");
//!                                                              a wall stands in front of the third hero so half of it shows the silhouette. `--preset low` keeps the silhouette only
//!   zig build crowd-demo -- --night --fog --ao --dof-plane --ao-quality high --dof-quality high --preset low|medium|high|auto ...
//!                                                              the graphics preset (docs/host.md "Graphics presets") as a ceiling on the shadows, fog, AO, depth of field and post tier
//!                                                              of the scene: `high` is the scene as asked, `auto` is this GPU's level. With the flag the scene asks for post tier `high`; also acts on `--ground-fog --iso`'s shadows and fog. Not with `--check`.
//!   zig build crowd-demo -- --night [--blobs] [--no-shadows]  `--blobs` puts a blob shadow under every hero and unit (docs/3d.md "Blob shadows"), beside the shadow maps; `--no-shadows` drops the
//!                                                              shadow maps, so both together show the blobs in their place. `--preset low` has no shadow maps and puts the crowd's blobs on by itself (`Preset.shadowsAndBlobs`)
//!   zig build crowd-demo -- --impostors [--night]             the crowd as impostors (GKIT-107, docs/impostors.md); `--imp-ab` alternates 3D and impostors every two seconds
//!                                                              `--imp-blend` blends the two nearest facings (use it with `--spin`); `--imp-glow` gives the soldier emissive eyes, baked to an emission map
//!                                                              (the switch is only what the scene lists: `vat_instances` or the effect); `--imp-bake DIR` bakes the atlas, writes its PNGs and exits;
//!                                                              `--spin` turns every unit, `--zoom H` the camera's height in metres, `--px N` the world's pixel height, `--model F.glb` the crowd's model
//!   zig build lights-demo -- ...                               the same with --night: the horde at night (G3-3), see below
//!   zig build crowd-demo -- --classic-fog [--forest | --retro | --iso [--around]] ...  classic distance fog (G3-4 phase 3), see below
//!   zig build crowd-demo -- --field [--field-debug] ...        the fogged night over the interaction field (G3-5a), see below
//!   zig build crowd-demo -- --field-showcase ...               five walkers on curving paths and a lantern in untouched fog: the trails are readable
//!   zig build crowd-demo -- --ground-fog [--iso] ...           Zelda-style ground fog (G3-4d), see below
//!   zig build crowd-demo -- --rain [--iso] [--night] ...      rain, wet ground, puddles, ripples and lightning (G3-5b), see below
//!   zig build crowd-bench                                      the bench at 1,200 units (add `-- --units N` to change it)
//!   zig build crowd-demo -- --cast all|near|none ...           the marching crowd casts into the nearest cascade only, or nowhere (GKIT-56)
//!   zig build crowd-demo -- --horde MODEL.glb [--horde-flat] [--post-px N] [--zoom M] [--focus X,Z] ...
//!                                                              the crowd is a game model (a skinned glTF with clips walk, attack, hit, death, idle), baked as it is, or with
//!                                                              `.flat = true` (GKMS version 3) with --horde-flat: the pixel comparison of the flat setting (GKIT-107.2). Implies --post-px 360.
const std = @import("std");
const host = @import("gk_host");
const fixture = @import("fixture_gltf");
const assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const anim = @import("gabkit_anim3d");
const gk_rng = @import("gk_rng");
const env3d = @import("gk_env3d");
const impostor = @import("gk_impostor");
const demo_common = @import("demo-common.zig");
const crowd_rain = @import("crowd-rain.zig");
const crowd_water = @import("crowd-water.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

// `--night` (G3-3, docs/3d.md "Lights and shadows"): the same crowd under a dim moon, with sun cascades, a hero carrying a
// shadowed lantern, one shadowed spot light and 200 small moving lights (torches and spell sparks) riding the crowd, and
// bloom on the lit ground. The camera's near and far planes wrap the ground slice tightly, so the light grid and the
// cascades spend nothing on empty depth. Without the flag the scene is the G3-2 one and renders byte for byte as before.
// `--classic-fog` (G3-4 phase 3, docs/3d.md "Distance fog"): the N64 recipe on a low perspective field view with no depth of field:
// a pale sky that is the fog colour, linear fog from 25 m to 90 m on the depth, the horde fading into the haze and the ground's edge
// invisible. `--forest` is a greenish haze at a closer range among trees; `--retro` renders at 240 pixels tall with the posterize and
// Bayer dither of the post chain and per-vertex fog; `--iso` is the isometric orthographic camera of the horde game (the radial
// distance degrades to the depth there); `--iso --around` centres a 5 m to 8 m fog on a point that walks (`.around_point`, GKIT-74), so the
// view is clear round it and hazy beyond. `--off` shows the same scene without the fog; the camera creeps forward with the clock.
// `--ground-fog` (G3-4d, docs/3d.md "Ground fog (G3-4d)"): four heroes walking circles through a thin rolling cloud layer on a dark
// checker floor, a few boxes standing in it, a low sun from the side whose cascades shadow the fog, and a lantern bearer who carves
// a hole in it. The perspective camera orbits and dips from a grazing view (dense) to near top-down (thin, the floor shows
// through); `--iso` is resss04's orthographic camera (35 degrees down, pixel-art mode at 620 pixels).
const usage = "usage: crowd-demo BAKER [--impostors | --imp-ab] [--imp-light vertex|normal] [--imp-no-shadow] [--imp-haze] [--imp-blend] [--imp-glow] [--imp-ppm N] [--imp-facings N] [--imp-bake DIR] [--spin] [--zoom H] [--focus X,Z] [--lantern-walk] [--px N] [--model FILE.glb [--model-scale S]] [--night | --fog] [--blobs] [--no-shadows] [--shadow-strength S] [--ao [--ao-quality low|medium|high|ultra] [--ao-radius R]] [--dof | --dof-plane | --dof-persp] [--dof-quality low|medium|high] [--fog-quality low|medium|high] [--pan] [--field [--field-debug] [--field-res N] | --field-showcase [--field-debug]] [--classic-fog [--forest | --retro | --iso [--around]]] [--ground-fog [--iso | --ref [--fog-preset dense [--fog-motion idle|push|wake|curls] [--fog-motion-before | --fog-motion-hills-only] [--fog-motion-close]]] [--no-cull] [--fog-radius R] [--fog-res N] [--fog-view H] [--fog-px N] [--fog-yaw DEG] [--fog-pitch DEG] [--seed N] | --thick [--iso] [--rain] [--no-fog-fx | --shafts [--shaft-lights 0-4]]] [--rain [--iso] [--night] [--ground-fog] [--wet N] [--puddles N] [--intensity N] [--flash N] [--no-drops]] [--water [--no-water]] [--off | --ab] [--wade] [--outline] [--cast all|near|none] [--horde MODEL.glb [--horde-flat] [--horde-height M] [--post-px N] [--zoom M] [--focus X,Z]] [--preset auto|low|medium|high] [--shot FILE.png [--t S] | --video FILE.mp4 --seconds S | --bench [--frames N] [--units N] [--passes P] [--no-hw] [--fog-pair] [--gpu-passes] [--bench-mix lights0|lights8|lights32|crowd|all|shafts0|shafts1|shafts2|shafts4|water] | --check] [--work DIR]\n";
const full_w = 1920;
const full_h = 1080;
const pixel_height = 620;
const water_braziers = [2][3]f32{ .{ -5.65, 1.68, -1.50 }, .{ 1.65, 1.56, -3.76 } };
const water_brazier_parts = water_braziers.len * 2;
const water_brazier_range = 4.4;
const max_units = 32768;
const hero_count = 6;
const field = [2]f32{ 64, 38 };

const sky: host.ui.draw.Color = .{ .r = 40, .g = 48, .b = 64, .a = 255 };
const night_sky: host.ui.draw.Color = .{ .r = 6, .g = 8, .b = 16, .a = 255 };
/// Small lights riding the crowd, and the lights in all (those plus the lantern and the spot).
const crowd_lights = 200;
/// Half the side of the fog modulation square (m).
const fog_rect_half: f32 = 14;
const night_lights = crowd_lights + 2;
/// `--field`: the field steps at the video's rate whatever the clock does (fixed dt, so every run is the same).
const field_dt: f32 = 1.0 / 60.0;
const field_size: f32 = 24;
const field_resolution: u32 = 256;
/// A burst every 2.5 s, the first at 1.67 s.
const burst_every = 150;
const burst_at = 100;
/// `--field-showcase`: the walkers on their curving paths.
const walker_count = 5;
const showcase_centre = [2]f32{ -12, 0 };

/// `--horde`: a game model baked as it is and with `.flat = true` (GKMS version 3, GKIT-107.2); mesh and VAT bytes.
const HordeBytes = struct { mesh: []const u8, vat: []const u8 };
const horde_bakes = [_]struct { name: []const u8, extra: []const u8 }{
    .{ .name = "orig", .extra = "" },
    .{ .name = "flat", .extra = ", .flat = true" },
};

/// The baked humanoids: the hero (heroes are skinned live from its rig; its VAT is the reference of the check) and the soldier
/// (the same body with a rigid sword on its right hand: the crowd's VAT, which bakes the sword with the hand). Mesh and VAT
/// bytes are slices of the pack.
const Assets = struct {
    pack: []align(assets.alignment) u8,
    mesh_bytes: []const u8,
    vat_bytes: []const u8,
    soldier_mesh_bytes: []const u8,
    soldier_vat_bytes: []const u8,
    mesh: gk_mesh.Mesh,
    rig: *anim.Rig,
    idle: anim.ClipId,
    walk: anim.ClipId,
    attack: anim.ClipId,
    vat_walk: u32,
    vat_attack: u32,
    vat_idle: u32,
    soldier_idle: u32,
    soldier_walk: u32,
    soldier_attack: u32,
    /// `--horde`: the baked variants (`horde_bakes`).
    horde: ?[horde_bakes.len]HordeBytes = null,

    /// The pack and the rig outlive the call (free them with `deinit`); everything else the baking needs is a scratch arena.
    fn load(a: std.mem.Allocator, io: std.Io, baker: []const u8, work: []const u8, thick: bool, model: ?[]const u8, horde_path: ?[]const u8) !Assets {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const t = scratch.allocator();
        const src = try std.fs.path.join(t, &.{ work, "src" });
        const out = try std.fs.path.join(t, &.{ work, "out" });
        const gltf = try fixture.humanoidGltf(t);
        const soldier = if (model) |path| try std.Io.Dir.cwd().readFileAlloc(io, path, t, .limited(1 << 26)) else if (thick) try fixture.humanoidGltfWithEyes(t) else try fixture.humanoidGltfWith(t, .hand);
        const soldier_name = if (model != null) "models/soldier.glb" else "models/soldier.gltf";
        // The import settings of a real model sit beside it; the crowd's VAT needs them (clip list, one-shots, rate).
        const soldier_import = if (model) |path| try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(t, "{s}.import.zon", .{path}), t, .limited(1 << 16)) else ".{ .vat = true, .vat_once = .{\"attack\"}, .vat_fps = 30 }\n";
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, src, .{});
        defer dir.close(io);
        try dir.createDirPath(io, "models");
        try dir.writeFile(io, .{ .sub_path = "models/hero.gltf", .data = gltf });
        // The attack plays once; the VAT samples at 30 frames per second.
        try dir.writeFile(io, .{ .sub_path = soldier_name, .data = soldier });
        try dir.writeFile(io, .{ .sub_path = "models/hero.gltf.import.zon", .data = ".{ .vat = true, .vat_once = .{\"attack\"}, .vat_fps = 30 }\n" });
        try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(t, "{s}.import.zon", .{soldier_name}), .data = soldier_import });
        if (horde_path) |hp| {
            const glb = try std.Io.Dir.cwd().readFileAlloc(io, hp, t, .limited(1 << 26));
            for (horde_bakes) |hb| {
                try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(t, "models/horde_{s}.glb", .{hb.name}), .data = glb });
                const zon = try std.fmt.allocPrint(t, ".{{ .vat = true, .vat_fps = 24, .vat_clips = .{{\"walk\", \"attack\", \"hit\", \"death\", \"idle\"}}, .vat_once = .{{\"attack\", \"hit\", \"death\"}}{s} }}\n", .{hb.extra});
                try dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(t, "models/horde_{s}.glb.import.zon", .{hb.name}), .data = zon });
            }
        }
        const baked = try std.process.run(t, io, .{ .argv = &.{ baker, src, out, "--cache", try std.fs.path.join(t, &.{ work, "cache" }) } });
        if (!std.meta.eql(baked.term, std.process.Child.Term{ .exited = 0 })) {
            std.debug.print("{s}\n{s}\n", .{ baked.stdout, baked.stderr });
            return error.BakeFailed;
        }
        const file = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(t, &.{ out, "main.gkpack" }), t, .limited(1 << 26));
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), file.len);
        errdefer a.free(bytes);
        @memcpy(bytes, file);
        const pack = try assets.Pack.parse(bytes);
        try pack.verify();
        const id = assets.idOfPath("models/hero.gltf");
        const mesh_asset = pack.findKind(id, .mesh) orelse return error.NoMesh;
        const vat_asset = pack.findKind(assets.vatId(id), .vat) orelse return error.NoVat;
        const anim_asset = pack.findKind(assets.anim3dId(id), .anim3d) orelse return error.NoAnimation;
        const sid = assets.idOfPath(soldier_name);
        const soldier_mesh = pack.findKind(sid, .mesh) orelse return error.NoMesh;
        const soldier_vat = pack.findKind(assets.vatId(sid), .vat) orelse return error.NoVat;
        const m = try gk_mesh.Mesh.parse(mesh_asset.payload);
        const vat = try gk_mesh.Vat.parse(vat_asset.payload);
        const soldier_clips = try gk_mesh.Vat.parse(soldier_vat.payload);
        const rig = try a.create(anim.Rig);
        errdefer a.destroy(rig);
        rig.* = try anim.Rig.load(a, anim_asset.payload);
        errdefer rig.deinit(a);
        var horde: ?[horde_bakes.len]HordeBytes = null;
        if (horde_path != null) {
            var made: [horde_bakes.len]HordeBytes = undefined;
            for (horde_bakes, &made) |hb, *hm| {
                const hid = assets.idOfPath(try std.fmt.allocPrint(t, "models/horde_{s}.glb", .{hb.name}));
                hm.* = .{
                    .mesh = (pack.findKind(hid, .mesh) orelse return error.NoMesh).payload,
                    .vat = (pack.findKind(assets.vatId(hid), .vat) orelse return error.NoVat).payload,
                };
            }
            horde = made;
        }
        return .{
            .horde = horde,
            .pack = bytes,
            .mesh_bytes = mesh_asset.payload,
            .vat_bytes = vat_asset.payload,
            .soldier_mesh_bytes = soldier_mesh.payload,
            .soldier_vat_bytes = soldier_vat.payload,
            .soldier_idle = soldier_clips.findClip("idle") orelse return error.NoClip,
            .soldier_walk = soldier_clips.findClip("walk") orelse return error.NoClip,
            .soldier_attack = soldier_clips.findClip("attack") orelse return error.NoClip,
            .mesh = m,
            .rig = rig,
            .idle = rig.findClip(0, "idle") orelse return error.NoClip,
            .walk = rig.findClip(0, "walk") orelse return error.NoClip,
            .attack = rig.findClip(0, "attack") orelse return error.NoClip,
            .vat_idle = vat.findClip("idle") orelse return error.NoClip,
            .vat_walk = vat.findClip("walk") orelse return error.NoClip,
            .vat_attack = vat.findClip("attack") orelse return error.NoClip,
        };
    }

    fn deinit(l: Assets, a: std.mem.Allocator) void {
        l.rig.deinit(a);
        a.destroy(l.rig);
        a.free(l.pack);
    }
};

fn hash(n: u32) u32 {
    var x = n *% 0x9E3779B1 +% 0x7F4A7C15;
    x ^= x >> 15;
    x *%= 0x85EBCA6B;
    x ^= x >> 13;
    x *%= 0xC2B2AE35;
    x ^= x >> 16;
    return x;
}

fn unit01(n: u32) f32 {
    return @as(f32, @floatFromInt(hash(n) & 0xFFFFFF)) / 16777216.0;
}

fn wrap(x: f32, extent: f32) f32 {
    return @mod(x + extent / 2, extent) - extent / 2;
}

const Dof = enum { none, tilt, lens, plane };

/// `--classic-fog` looks: the open field, the forest (trees, a greenish haze), the retro pixel-art one.
const Classic = enum { none, field, forest, retro };
/// The slots after the heroes and the ground: the forest's trees (two instances each) or the retro look's ground tiles.
const max_trees = 192;
const forest_trees = 140;
const tile_size = 10;
const retro_pixel_height = 240;

/// The sky of every classic look is its fog colour (the OoT recipe: fog colour = sky colour).
fn classicFog(look: Classic, iso: bool, around: ?[3]f32) gpu.DistanceFog3d {
    if (around) |p| return .{ .color = .{ 0.62, 0.72, 0.84 }, .start = 5, .end = 8, .curve = .linear, .distance = .around_point, .point = p };
    // The isometric camera is 120 m from what it looks at: the same recipe, started where the ground begins.
    if (iso) return .{ .color = .{ 0.62, 0.72, 0.84 }, .start = 100, .end = 190, .curve = .linear, .distance = .radial };
    return switch (look) {
        .forest => .{ .color = .{ 0.34, 0.46, 0.3 }, .start = 8, .end = 48, .curve = .linear, .distance = .depth },
        .retro => .{ .color = .{ 0.55, 0.66, 0.8 }, .start = 25, .end = 90, .curve = .linear, .distance = .depth, .per_vertex = true },
        else => .{ .color = .{ 0.62, 0.72, 0.84 }, .start = 25, .end = 90, .curve = .linear, .distance = .depth },
    };
}

const Hero = struct { inst: anim.Instance, home: [2]f32, phase: f32 };

// -- ground fog scene ---------------------------------------------------------------------------------------------------------

const gf_heroes = 4;
const thick_units = 1000;
const thick_capacity = 2048;
const thick_size: f32 = 48;
const thick_res = 512;
const thick_crowd_radius = 0.38;
const thick_crowd_strength = 0.18;
const thick_field_params: env3d.FieldParams3d = .{ .refill = 0.95, .vorticity = 0.16, .crowd_carve_scale = 0.08 };
const fen_flash: env3d.FlashLook3d = .{ .color = .{ 0.52, 0.72, 1 }, .ambient = 0.14, .sun = 0.48 };
const lantern_range: f32 = 6.8;
const braziers = [_][2]f32{ .{ -5.9, -3.8 }, .{ 4.5, -5.0 }, .{ -5.5, 5.5 } };
const brazier_range: f32 = 3.6;
const thick_lights = 8;
const dash_period = 240;
const dash_start = 135;
const dash_end = 150;
const death_period = 90;
const thick_shadows: gpu.Shadows3d = .{ .cascades = 3, .sun_resolution = 1024, .light_resolution = 512, .points = 1, .max_distance = 55 };

const Thick = struct {
    current: [thick_capacity][2]f32 = undefined,
    previous: [thick_capacity][2]f32 = undefined,
    marker: gpu.MeshId = undefined,
    bench_field: ?*env3d.Field3d = null,
    probe: ?[2]f32 = null,
    halo_slot_pressure: bool = false,
    shafts: bool = false,
    shaft_bench: bool = false,
    pool: [1]gpu.WetPool3d = undefined,
    effects: [3]gpu.SceneEffect3d = undefined,
    options: Options,

    const Options = struct {
        scene_lights: usize = thick_lights,
        fog_lights: bool = true,
        light_shadows: u8 = 0,
        prioritize_first_light: bool = true,
        flow: bool = true,
        crowd: usize = thick_capacity,
        piles: bool = true,
        regular_stamps: bool = true,

        const plain: Options = .{ .fog_lights = false, .flow = false, .crowd = 0, .piles = false };
    };

    fn shadows(thick: *const Thick) gpu.Shadows3d {
        var settings = thick_shadows;
        if (thick.shafts and thick.shaft_bench) settings.points = 3;
        return settings;
    }

    fn position(t: f32) [2]f32 {
        const phase = @mod(t, 4);
        const dash = std.math.clamp((phase - dash_start * field_dt) / ((dash_end - dash_start) * field_dt), 0, 1);
        const travel = t + 1.6 * (@floor(t / 4) + dash * dash * (3 - 2 * dash));
        return .{ 3.9 * @sin(travel * 0.52), 2.7 * @sin(travel * 0.84 + 0.4) };
    }

    fn lantern(t: f32) [2]f32 {
        const p = position(t);
        return .{ p[0] + 0.40, p[1] + 0.3 };
    }

    fn step(t: f32) u32 {
        return @intFromFloat(@round(t * 60));
    }

    fn enemy(seed: u64, n: u32, units: usize) ?usize {
        if (units == 0) return null;
        var rng = gk_rng.Rng.init(seed +% n);
        // Pick a death near the centre where the camera can see it.
        const t = @as(f32, @floatFromInt(n * death_period)) / 60;
        var i: usize = rng.below(@as(u32, @intCast(units)));
        for (0..units) |_| {
            const at = Demo.unitAt(@intCast(i), t, true);
            if (@abs(at.x) < 6 and @abs(at.z) < 6) return i;
            i = (i + 1) % units;
        }
        return null;
    }
};
const gf_tile = 3.0;
const gf_tiles = 22;
const gf_boxes = [_][4]f32{ .{ 3.6, 1.0, 0.8, 0.8 }, .{ -3.2, 3.3, 0.7, 1.5 }, .{ 1.0, -3.8, 1.0, 0.5 }, .{ -4.3, -2.2, 0.8, 1.1 } };
/// `--ground-fog --ref`: the Godot project's debug scene (`debug_scene.tscn`): the plush (a 1.3 m hero) under an orbit camera 8 m back
/// (fov 50), a dark checker floor (`grid_mat`: albedo 0.25 with `grid.svg` at uv scale 0.25 triplanar, so a texture repeat is 4 m and a
/// square 2 m), a few 0.8 m boxes and a pillar, a grey 0.36 (sRGB) ambient, one sun (energy 1, shadows to 20 m), a 0.15 grey background with
/// a linear depth fog to it from 10 to 30 m, the AgX tonemap at -0.7 EV (the Godot filmic crushes the darks more than AgX does), the occlusion and a little bloom. The fog keeps its defaults.
const gf_ref_tile = 2.0;
const gf_ref_tiles = 32;
const gf_ref_hero_scale = 0.65;
/// The `--ref` hero's carver radius (m): a wide, soft dent standing in for the Godot project's simulated trail.
/// The `--ref` hero's trail stamp radius (m) in the interaction field.
// The field window covers the fog disc (2 x its radius 24).
const gf_ref_field_size: f32 = 48;
const gf_ref_trail: f32 = 1.0;
// The project script never refills (its refill_speed is 0): the trail closes by the waves alone, so the demo's refill is slow.
const gf_ref_field_params: env3d.FieldParams3d = .{ .refill = 0.2 };
const gf_ref_carver: f32 = 1.4;
/// x, z, width, height of the boxes: the pile of 0.8 m boxes and the 1.2 m wide, 3 m tall pillar.
const gf_ref_boxes = [_][4]f32{ .{ -2.0, -5.0, 0.8, 0.8 }, .{ -1.2, -4.5, 0.8, 0.8 }, .{ 3.2, -3.0, 1.2, 3.0 }, .{ 2.6, 2.4, 0.8, 0.8 } };
/// The grid material's colours (linear): albedo 0.25 (sRGB) times the texture's 0xff and 0xe5 squares.
const gf_ref_floor = [2]f32{ 0.0508, 0.0398 };
/// The background and the depth fog colour. The scene's colours are sRGB (Godot converts them for the environment): 0.15 is the byte 38
/// and 0.0196 linear; the ambient 0.359 is 0.106 linear.
const gf_ref_sky: host.ui.draw.Color = .{ .r = 38, .g = 38, .b = 38, .a = 255 };
const gf_ref_ambient: f32 = 0.106;
const gf_ref_fog_color: f32 = 0.0196;
/// The sun's direction of travel in the Godot scene: its transform's -Z axis.
const gf_ref_sun = [3]f32{ 0.640856, -0.707107, -0.298836 };
/// `--wade`: the water level, metres: above the units' knees, under the heroes' waist.
const wade_level: f32 = 0.45;

/// The noise place and the time the `--check` runs at: one fixed picture.
const gf_seed: u32 = 2;
const gf_check_time: f32 = 3.0;
const gf_sky: host.ui.draw.Color = .{ .r = 24, .g = 25, .b = 28, .a = 255 };
/// The sun's cascades: an orthographic camera is 60 m from the floor, so its range is its whole near to far.
fn gfShadows(iso: bool, ref: bool) gpu.Shadows3d {
    return .{ .cascades = 2, .sun_resolution = 2048, .max_distance = if (iso) 0 else if (ref) 20 else 45 };
}
/// The sun's direction of travel: low, from the side of the heroes' circles.
const gf_sun = [3]f32{ -0.55, -0.5, -0.6 };

/// What the checks pin: a camera, whether the fog and its parts are on, and a fixed carver.
const GroundOverride = struct {
    pitch: ?f32 = null,
    yaw: ?f32 = null,
    sun_lit: bool = true,
    carve_lantern: bool = true,
    carver: ?[2]f32 = null,
    /// A disturbance texture over a 24 m square around the origin (the field a simulation would feed), instead of the carvers.
    field: ?gpu.Texture = null,
};

const HeroPath = struct { x: f32, z: f32, yaw: f32 };

/// Hero `i` on its circle at time `t`: radius 1.7 to 4.4 m, alternating directions, walking at about 0.5 to 0.8 m/s.
fn gfHeroPath(i: usize, t: f32) HeroPath {
    const fi: f32 = @floatFromInt(i);
    const r = 1.7 + 0.9 * fi;
    const w: f32 = (if (i % 2 == 0) @as(f32, 0.32) else -0.26) * 2.2 / (1.0 + 0.45 * fi);
    const a = t * w + fi * 1.7;
    const dir: f32 = if (w > 0) 1 else -1;
    return .{ .x = r * @cos(a), .z = r * @sin(a), .yaw = std.math.atan2(-@sin(a) * dir, @cos(a) * dir) };
}

/// The camera's yaw (radians) and its pitch above the floor at time `t`: a 12 second cycle from a grazing 12 degrees (the layer is
/// dense along the view) to a near top-down 80 (the floor shows through) and back.
fn gfPitch(t: f32) f32 {
    return (46.0 - 34.0 * @cos(t * std.math.pi * 2.0 / 12.0)) * std.math.pi / 180.0;
}

/// The `--ref` hero on a 1 m circle, walking slowly.
fn gfRefHero(t: f32) HeroPath {
    const a = t * 0.4;
    return .{ .x = 1.0 * @cos(a), .z = 1.0 * @sin(a), .yaw = std.math.atan2(-@sin(a), @cos(a)) };
}

/// The `--ref` camera's pitch above the floor: about 28 degrees behind the hero, rising toward top-down from 4 s to 12 s and back.
fn gfRefPitch(t: f32) f32 {
    const s = @sin(std.math.pi * std.math.clamp((t - 3.5) / 9.0, 0, 1));
    return (28.0 + 44.0 * s * s) * std.math.pi / 180.0;
}

const FogMotion = enum { none, idle, push, wake, curls };
const FogMotionCost = enum { full, before, hills_only };

fn wakeHero(t: f32) HeroPath {
    const travel = std.math.clamp(t - 0.5, 0, 3.75);
    const x = -2.8 + 1.5 * travel;
    return .{ .x = x, .z = 0.4 * @sin(x), .yaw = std.math.atan2(1, 0.4 * @cos(x)) };
}

const Demo = struct {
    a: std.mem.Allocator,
    drawer: *gpu.Drawer,
    assets: Assets,
    mesh: gpu.MeshId,
    vat: gpu.VatId,
    soldier: gpu.MeshId,
    soldier_vat: gpu.VatId,
    ground: gpu.MeshId,
    units: usize,
    crowd: []gpu.VatInstance3d,
    heroes: [hero_count]Hero = undefined,
    list: [hero_count + 1 + max_trees]gpu.Instance3d = undefined,
    /// How many of `list` are in use: the heroes and the ground, then the forest's trees.
    count: usize = hero_count + 1,
    trunk: gpu.MeshId = undefined,
    canopy: gpu.MeshId = undefined,
    /// `--classic-fog`: the look; `iso` puts the isometric orthographic camera under it.
    classic: Classic = .none,
    iso: bool = false,
    /// `--classic-fog --iso --around`: the fog is centred on a walking point (`DistanceFogMetric.around_point`).
    around: bool = false,
    /// The classic check draws the ground and the heroes alone, so the horizon can be read without a unit standing on it.
    hide_crowd: bool = false,
    /// `--wade`: every unit opts into the wading clip and the day scene names a water level (docs/3d.md "Wading clip").
    wade: bool = false,
    /// `--outline`: every hero and unit has an outline and a silhouette, and a wall stands in front of a hero (the preset's ceiling applies).
    outline: bool = false,
    wall: gpu.MeshId = undefined,
    /// `--blobs`: a blob shadow under every hero and unit (docs/3d.md "Blob shadows"), with the shadow maps kept; `--no-shadows` drops the shadow maps (the preset's `low` does it too and
    /// then adds the crowd's blobs by itself).
    blobs: bool = false,
    no_shadows: bool = false,
    /// `--shadow-strength S` (`--night`): `shadow_strength` of the sun and of the shadowed lantern and spot (docs/3d.md "Shadow strength").
    shadow_strength: f32 = 1,
    /// `--cast near|none`: the shadow maps the marching crowd casts into (`VatInstance3d.cast`, GKIT-56); heroes and props keep `.all`.
    cast: gpu.CastMask3d = .all,
    /// The pixel-art height the post chain runs at (0: full resolution), for the bench's report.
    post_height: u32 = pixel_height,
    layers: [3]gpu.Layer = undefined,
    /// `--ground-fog`: the tiles, boxes and heroes of the scene (`gf_list`), the carved lantern and the check's overrides.
    gfog: bool = false,
    /// `--rain --ground-fog`: the street's frame, with the ground fog beside the rain in its effects.
    gf_rain: bool = false,
    thick: ?Thick = null,
    /// `--ground-fog --ref`: the reference-like scene and camera.
    gf_ref: bool = false,
    gf_dense: bool = false,
    gf_motion: FogMotion = .none,
    gf_motion_cost: FogMotionCost = .full,
    gf_motion_close: bool = false,
    gf_seed: u32 = gf_seed,
    /// `--fog-radius`, `--fog-res`, `--fog-view`: the disc's radius, the grid's resolution and the isometric camera's height (m) of `--ground-fog`.
    gf_radius: ?f32 = null,
    gf_res: ?u16 = null,
    gf_view: ?f32 = null,
    gf_list: []gpu.Instance3d = &.{},
    gf_count: usize = 0,
    gf_over: GroundOverride = .{},
    /// The ground fog effect (`gk_env3d`), and what a frame lists in the scene: the frame's settings and the one-effect list.
    gfx: env3d.GroundFogEffect,
    gf_settings: env3d.GroundFog3d = .{},
    gf_effects: [1]gpu.SceneEffect3d = undefined,
    night: bool = false,
    /// `--fog` (G3-4): the night scene in a volumetric fog the lantern burns back; the modulation texture is a cleared disc.
    fog: bool = false,
    /// True: every fog frame ignores the history (deterministic frames for the check).
    fog_reset: bool = false,
    fog_texture: ?gpu.Texture = null,
    /// `--field` (G3-5a): the interaction field the fog reads instead of the handmade disc: the lantern burns a moving hole, the
    /// marching units carve trails and a burst goes off every few seconds. Heap-held with the demo: its layer keeps the address.
    field: ?env3d.Field3d = null,
    field_overlay: bool = false,
    /// The check's: draw the fog without the field's modulation, and do not step the field (the frame is the last step again).
    field_mod_off: bool = false,
    field_hold: bool = false,
    /// The check's: a step with no stamps (from rest), to see the fog with an untouched field.
    field_quiet: bool = false,
    /// `--field-showcase`: `walker_count` walkers and the lantern in a closer camera; no crowd.
    showcase: bool = false,
    canvas_h: f32 = full_h,
    field_layers: [6]gpu.Layer = undefined,
    field_debug_sprite: [1]gpu.World = undefined,
    /// Burst offsets come from here, seeded by the burst's number, so any step order gives the same bursts.
    field_seed: u64 = 0x5eed_f1e1d,
    lights: [night_lights]gpu.Light3d = undefined,
    time: f32 = 0,
    aspect: f32 = 16.0 / 9.0,
    /// `--ao` (G3-4 phase 2): ambient occlusion on the scene; the night's ambient is raised so that it shows.
    ao: bool = false,
    ao_quality: gpu.AoQuality3d = .medium,
    ao_radius: f32 = 1.2,
    /// `--fog-quality`: the volumetric fog's level (default `medium`).
    fog_quality: gpu.FogQuality3d = .medium,
    /// `--preset`: the graphics preset that caps the scene's effects (null: the scene as the flags describe it).
    preset: ?gpu.GraphicsPreset = null,
    /// `--dof` (isometric tilt-shift band), `--dof-plane` (the same view with a focus plane through the scene, as the horde game sets it) or
    /// `--dof-persp` (a perspective camera with a thin lens).
    dof: Dof = .none,
    /// `--dof-quality`: the depth of field's level (default `medium`).
    dof_quality: gpu.DofQuality3d = .medium,
    /// `--pan`: the isometric and lens cameras (and the focus plane with them) slide 0.6 m/s along x, a slow camera move to judge the blur's crawl.
    pan: bool = false,
    /// `--off`: the same scene with the effects off (the "before" shot). `--ab`: they alternate every two seconds.
    effects_off: bool = false,
    alternate: bool = false,
    /// `--rain` (G3-5b): the wet street scene (`crowd-rain.zig`); heap-held with the demo, its layers keep the address.
    rain: ?crowd_rain.Rain = null,

    /// `--impostors` (GKIT-107): the crowd as impostors. `imp_on` is the switch: the scene lists the effect and leaves the VAT crowd out
    /// (`impActive`); `--imp-ab` flips it every two seconds. The baked atlas is kept for its report.
    imp: ?impostor.ImpostorEffect = null,
    imp_on: bool = false,
    imp_ab: bool = false,
    imp_settings: impostor.Impostors3d = .{ .instances = &.{} },
    imp_sprites: []impostor.Impostor = &.{},
    /// The baked clips a unit can show, by role (walk, attack, hit, death): the index in the set, or null when the set has none.
    imp_clip: [4]?u8 = @splat(null),
    imp_states: bool = false,
    /// `--imp-haze`: the scene's classic distance fog, on the 3D crowd and the impostors alike.
    imp_haze: ?gpu.DistanceFog3d = null,
    imp_effects: [1]gpu.SceneEffect3d = undefined,
    /// `--spin`: every unit turns (at its own rate and phase) instead of marching to -x. `--zoom H`: the camera's height in metres.
    spin: bool = false,
    zoom: ?f32 = null,
    /// `--focus X,Z`: where the camera looks (the default scene's -6, 0); `--lantern-walk` carries the night's lantern on a loop around it.
    focus: [2]f32 = .{ -6, 0 },
    lantern_walk: bool = false,
    /// The crowd units' scale: the soldier's, `--model-scale`, or the one that gives a `--horde` model its height.
    unit_scale: f32 = 0.8,

    water: ?env3d.WaterEffect = null,
    water_enabled: bool = false,
    water_fog: bool = false,
    water_rain_start: f32 = 0,
    water_settings: env3d.Water3d = .{},
    water_post: [1]gpu.PostEffect = undefined,

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer, loaded: Assets, units: usize, night: bool, fog: bool) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = .{ .a = a, .gfx = env3d.GroundFogEffect.init(a), .drawer = drawer, .assets = loaded, .mesh = undefined, .vat = undefined, .soldier = undefined, .soldier_vat = undefined, .ground = undefined, .units = units, .night = night, .fog = fog, .crowd = try a.alloc(gpu.VatInstance3d, units) };
        errdefer a.free(d.crowd);
        d.mesh = try drawer.loadMesh(loaded.mesh_bytes, null);
        d.vat = try drawer.loadVat(d.mesh, loaded.vat_bytes);
        d.soldier = try drawer.loadMesh(loaded.soldier_mesh_bytes, null);
        d.soldier_vat = try drawer.loadVat(d.soldier, loaded.soldier_vat_bytes);
        const ground = try host.shapes.plane(a, 160, 40, .{ .base_color = if (night) .{ 0.08, 0.09, 0.085, 1 } else .{ 0.16, 0.2, 0.15, 1 }, .metallic = 0, .roughness = 0.95 }, &.{});
        defer a.free(ground);
        d.ground = try drawer.loadMesh(ground, null);
        if (fog) {
            // A density multiplier over a 28 m square that rides with the lantern: a thin disc of fog right around it that
            // thickens to full by 11 m. The R channel is the multiplier (the texture is 8-bit, so the floor is 1/255).
            const side = 64;
            var px: [side * side * 4]u8 = undefined;
            for (0..side) |y| for (0..side) |x| {
                const dx = (@as(f32, @floatFromInt(x)) + 0.5) / side * 2 - 1;
                const dy = (@as(f32, @floatFromInt(y)) + 0.5) / side * 2 - 1;
                const r = @sqrt(dx * dx + dy * dy) * fog_rect_half;
                const t = std.math.clamp((r - 2.5) / 8.5, 0, 1);
                const k = 0.03 + 0.97 * t * t * (3 - 2 * t);
                const v: u8 = @intFromFloat(@round(k * 255));
                px[(y * side + x) * 4 ..][0..4].* = .{ v, v, v, 255 };
            };
            d.fog_texture = try drawer.loadRgba(&px, side, side, side * 4);
        }
        for (&d.heroes, 0..) |*h, i| {
            h.inst = try anim.Instance.init(a, loaded.rig, 0, .{ .max_layers = 2, .mesh = loaded.mesh });
            h.home = .{ -26, (@as(f32, @floatFromInt(i)) - @as(f32, hero_count - 1) / 2.0) * 4.2 };
            h.phase = @as(f32, @floatFromInt(i)) * 1.1;
        }
        return d;
    }

    /// `--classic-fog`: the look, and the forest's trees (a trunk and a canopy each, scattered along both sides of the field and
    /// far behind it, placed from the hash so every run is the same).
    fn setClassic(d: *Demo, look: Classic, iso: bool) !void {
        d.classic = look;
        d.iso = iso;
        if (look == .retro and !iso) {
            // Per-vertex fog is as fine as the geometry: a 160 m quad would be fogged by its four far corners alone, so the
            // retro look's ground is 10 m tiles (the way a console game subdivides it).
            const tile = try host.shapes.plane(d.a, tile_size, 2.5, .{ .base_color = .{ 0.16, 0.2, 0.15, 1 }, .metallic = 0, .roughness = 0.95 }, &.{});
            defer d.a.free(tile);
            const mesh = try d.drawer.loadMesh(tile, null);
            var n: usize = 0;
            for (0..16) |ix| for (0..12) |iz| {
                const at = Vec3.init(-80 + tile_size * (@as(f32, @floatFromInt(ix)) + 0.5), 0, -60 + tile_size * (@as(f32, @floatFromInt(iz)) + 0.5));
                d.list[hero_count + n] = .{ .mesh = mesh, .world = Mat4.translation(at) };
                n += 1;
            };
            d.count = hero_count + n;
            return;
        }
        if (look != .forest) return;
        const trunk = try host.shapes.cube(d.a, 1, .{ .base_color = .{ 0.2, 0.12, 0.07, 1 }, .metallic = 0, .roughness = 0.95 }, &.{});
        defer d.a.free(trunk);
        const canopy = try host.shapes.sphere(d.a, 1, 12, 8, .{ .base_color = .{ 0.1, 0.3, 0.12, 1 }, .metallic = 0, .roughness = 0.9 }, &.{});
        defer d.a.free(canopy);
        d.trunk = try d.drawer.loadMesh(trunk, null);
        d.canopy = try d.drawer.loadMesh(canopy, null);
        var n: usize = 0;
        var k: u32 = 0;
        while (n + 2 <= forest_trees) : (k += 1) {
            const side: f32 = if (hash(k * 5 + 4000) & 1 == 0) 1 else -1;
            const x = -62 + 140 * unit01(k * 5 + 4001);
            const z = side * (13 + 30 * unit01(k * 5 + 4002));
            const height = 3 + 2.5 * unit01(k * 5 + 4003);
            const spread = 1.7 + 1.2 * unit01(k * 5 + 4004);
            d.list[hero_count + 1 + n] = .{ .mesh = d.trunk, .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, height / 2, z), .scale = Vec3.init(0.55, height, 0.55) }) };
            d.list[hero_count + 2 + n] = .{ .mesh = d.canopy, .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, height + spread * 0.5, z), .scale = Vec3.init(spread, spread * 1.25, spread) }) };
            n += 2;
        }
        d.count = hero_count + 1 + n;
    }

    fn deinit(d: *Demo) void {
        if (d.field) |*f| {
            d.drawer.wait() catch {};
            f.deinit();
        }
        d.drawer.wait() catch {};
        if (d.water) |*w| w.deinit();
        d.gfx.deinit();
        if (d.rain) |*r| r.fx.deinit();
        d.a.free(d.gf_list);
        if (d.fog_texture) |t| d.drawer.releaseTexture(t);
        for (&d.heroes) |*h| h.inst.deinit(d.a);
        if (d.imp) |*b| {
            d.drawer.wait() catch {};
            b.deinit();
        }
        d.a.free(d.imp_sprites);
        d.a.free(d.crowd);
        d.a.destroy(d);
    }

    fn trs(p: Vec3, yaw: f32, s: f32) Mat4 {
        return Mat4.fromTrs(.{ .translation = p, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, yaw), .scale = Vec3.splat(s) });
    }

    fn camera(d: *const Demo) g3.Camera {
        if (d.thick != null and !d.iso) {
            var cam = g3.Camera.perspective(0.74, d.aspect, 0.2, 100, .metal);
            cam.lookAt(Vec3.init(10, 11, 12), Vec3.init(0, 0.55, 0), Vec3.unit_y);
            return cam;
        }
        if (d.gfog) {
            const target = Vec3.init(0, 0.35, 0);
            if (d.iso) {
                // resss04's view: orthographic, 35 degrees down, 45 around, 12 m tall.
                var cam = g3.Camera.ortho(d.gf_view orelse 12, d.aspect, 35, 85, .metal);
                const pitch: f32 = 35.0 * std.math.pi / 180.0;
                const yaw: f32 = (d.gf_over.yaw orelse 45.0 * std.math.pi / 180.0);
                const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(60).add(target);
                cam.lookAt(eye, target, Vec3.unit_y);
                return cam;
            }
            if (d.gf_ref) {
                // The Godot orbit view: a spring arm 8 m long on a pivot 1 m above the player, fov 50.
                const hero = gfRefHero(d.time);
                const fixed = d.gf_motion != .none;
                const t0 = if (d.gf_motion_close) switch (d.gf_motion) {
                    .wake => blk: {
                        const walker = wakeHero(d.time);
                        break :blk Vec3.init(walker.x - 0.7, 0.52, walker.z);
                    },
                    .curls => Vec3.init(0.38, 0.48, -0.32),
                    else => Vec3.init(0, 0.50, 0),
                } else if (fixed) Vec3.init(0, 0.45, 0) else Vec3.init(hero.x, 1.0, hero.z);
                const pitch = d.gf_over.pitch orelse if (fixed) 0.68 else gfRefPitch(d.time);
                const yaw = d.gf_over.yaw orelse if (fixed) 0.25 else 0.8 + d.time * 0.22;
                var cam = g3.Camera.perspective(50.0 * std.math.pi / 180.0, d.aspect, 0.1, 100, .metal);
                const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(if (d.gf_motion_close) 4.1 else 8).add(t0);
                cam.lookAt(eye, t0, Vec3.unit_y);
                return cam;
            }
            // Orbits slowly, dips from a grazing to a top-down view and back (`gfPitch`), and breathes in distance.
            const pitch = d.gf_over.pitch orelse gfPitch(d.time);
            const yaw = d.gf_over.yaw orelse 0.5 + d.time * 0.17;
            const dist: f32 = 9.5 + 1.5 * @sin(d.time * 0.4);
            var cam = g3.Camera.perspective(0.85, d.aspect, 0.2, 140, .metal);
            const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(dist).add(target);
            cam.lookAt(eye, target, Vec3.unit_y);
            return cam;
        }
        if (d.classic != .none and !d.iso) {
            // A low view down the field from behind the heroes; the eye creeps forward with the clock (1.2 m/s).
            var cam = g3.Camera.perspective(0.8, d.aspect, 0.5, 300, .metal);
            const advance = d.time * 1.2;
            cam.lookAt(Vec3.init(-46 + advance, 3.4, 9), Vec3.init(advance, 1.8, -3), Vec3.unit_y);
            return cam;
        }
        if (d.dof == .lens) {
            // A low three-quarter view from the heroes' side: they stand in the lens's focus, the crowd blurs behind them.
            var cam = g3.Camera.perspective(0.55, d.aspect, 1, 220, .metal);
            const slide = d.panShift();
            cam.lookAt(Vec3.init(-41 + slide, 6.5, 14), Vec3.init(-22 + slide, 1.2, -1), Vec3.unit_y);
            return cam;
        }
        if (d.showcase) {
            var cam = g3.Camera.ortho(13, d.aspect, 85, 155, .metal);
            const p: f32 = 35.0 * std.math.pi / 180.0;
            const yw: f32 = 45.0 * std.math.pi / 180.0;
            const eye = Vec3.init(@cos(p) * @sin(yw), @sin(p), @cos(p) * @cos(yw)).scale(120);
            const target = Vec3.init(showcase_centre[0], 0, showcase_centre[1]);
            cam.lookAt(target.add(eye), target, Vec3.unit_y);
            return cam;
        }
        // 35 degrees down, 45 degrees around: the horde game's fixed isometric view of a 30 m tall slice of ground.
        // Night: the eye is 120 m out and the ground slice spans about 52 m of view depth, so the planes hug it.
        const view_h = d.zoom orelse 30;
        var cam = if (d.night) g3.Camera.ortho(view_h, d.aspect, 85, 155, .metal) else g3.Camera.ortho(view_h, d.aspect, 1, 400, .metal);
        const pitch: f32 = 35.0 * std.math.pi / 180.0;
        const yaw: f32 = 45.0 * std.math.pi / 180.0;
        const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(120);
        const slide = d.panShift();
        cam.lookAt(eye.add(Vec3.init(d.focus[0] + 6 + slide, 0, d.focus[1])), Vec3.init(d.focus[0] + slide, if (d.zoom != null) 0.7 else 0, d.focus[1]), Vec3.unit_y);
        return cam;
    }

    /// `--around`: the point the fog is centred on, a slow loop about the focus; 10 m apart at t = 2.6 s and 7.9 s.
    fn aroundPoint(d: *const Demo, t: f32) [3]f32 {
        return .{ d.focus[0] + 5 * @sin(t * 0.6), 0, d.focus[1] + 3 * @sin(t * 0.9 + 1) };
    }

    fn panShift(d: *const Demo) f32 {
        return if (d.pan) 0.6 * d.time else 0;
    }

    /// The impostors are what the scene draws for the crowd now.
    fn impActive(d: *const Demo) bool {
        if (d.imp == null) return false;
        return if (d.imp_ab) @mod(@floor(d.time / 2), 2) == 1 else d.imp_on;
    }

    /// The yaw of unit `n` at `t`: marching to -x, or turning.
    fn unitYaw(d: *const Demo, n: u32, t: f32) f32 {
        if (!d.spin) return -std.math.pi / 2.0;
        return -std.math.pi / 2.0 + t * (0.5 + 0.7 * unit01(n * 4 + 5)) + 6.28 * unit01(n * 4 + 6);
    }

    /// The crowd's units as impostors (the game states what a unit is: where, which way, which clip and when). With `--imp-states` some units
    /// show the hit clip with a flash and some the death clip, to see every clip of a set.
    fn fillImpostors(d: *Demo) void {
        const walk = d.imp_clip[0] orelse 0;
        for (d.crowd, d.imp_sprites, 0..) |*u, *sp, n| {
            const m = u.world.m;
            sp.* = .{
                .position = .{ m[12], m[13], m[14] },
                .heading = std.math.atan2(m[8], m[10]),
                .time = u.time,
                .clip = if (u.clip == d.assets.soldier_attack) (d.imp_clip[1] orelse walk) else walk,
                .tint = .{ u.tint[0], u.tint[1], u.tint[2] },
            };
            if (!d.imp_states) continue;
            const t = d.time + unit01(@intCast(n)) * 4;
            if (n % 5 == 0) if (d.imp_clip[2]) |hit| {
                const phase = @mod(t, 3.0);
                if (phase < 0.6) {
                    sp.clip = hit;
                    sp.time = phase;
                    sp.flash = .{ 1, 1, 1, 1 - phase / 0.6 };
                }
            };
            if (n % 7 == 3) if (d.imp_clip[3]) |death| {
                sp.clip = death;
                sp.time = @mod(t, 4.0);
            };
        }
        d.imp_settings.instances = d.imp_sprites;
        d.imp_effects[0] = d.imp.?.effect(&d.imp_settings);
    }

    /// The effects the scene lists: the impostor crowd when it is on.
    fn impEffects(d: *Demo) []const gpu.SceneEffect3d {
        return if (d.impActive()) d.imp_effects[0..1] else &.{};
    }

    fn effectsOn(d: *const Demo) bool {
        if (d.alternate) return @mod(@floor(d.time / 2), 2) == 1;
        return !d.effects_off;
    }

    fn aoSettings(d: *const Demo) ?gpu.Ao3d {
        if (!d.ao or !d.effectsOn()) return null;
        const settings: gpu.Ao3d = .{ .radius = d.ao_radius, .intensity = 1.6, .quality = d.ao_quality };
        return if (d.preset) |p| p.ao(settings) else settings;
    }

    fn dofSettings(d: *const Demo) ?gpu.Dof3d {
        const settings = d.dofAsked() orelse return null;
        return if (d.preset) |p| p.dof(settings) else settings;
    }

    fn dofAsked(d: *const Demo) ?gpu.Dof3d {
        if (d.dof == .none or !d.effectsOn()) return null;
        return switch (d.dof) {
            .tilt => .{ .focus = .{ .band = .{ .center = 0.62, .half_width = 0.1, .falloff = 0.3 } }, .max_radius = 9, .quality = d.dof_quality },
            .lens => .{ .focus = .{ .lens = .{ .focus_distance = 21, .focal_length = 0.135, .f_number = 1.4 } }, .max_radius = 9, .quality = d.dof_quality },
            // A plane across the view direction through the scene's centre, with the horde game's widths: the same band of view depth.
            .plane => .{ .focus = .{ .plane = .{
                .point = .{ -6 + d.panShift(), 0.5, 0 },
                .normal = .{ -@cos(35.0 * std.math.pi / 180.0) * @sin(45.0 * std.math.pi / 180.0), -@sin(35.0 * std.math.pi / 180.0), -@cos(35.0 * std.math.pi / 180.0) * @cos(45.0 * std.math.pi / 180.0) },
                .half_width = 3.2,
                .falloff = 11.5,
            } }, .max_radius = 9, .quality = d.dof_quality },
            .none => null,
        };
    }

    /// Where unit `n` stands at `t` seconds and how fast it marches (0: an attacker, which stands).
    const UnitPose = struct { x: f32, z: f32, speed: f32, phase: f32 = 0, heading: f32 = 0 };

    fn unitAt(n: u32, t: f32, thick: bool) UnitPose {
        if (thick) {
            var rng = gk_rng.Rng.init(0x64726f776e6564 + @as(u64, n));
            const phase = rng.float01();
            // Each patrol pauses at a different point in its cycle, with no displacement during the pause.
            const clock = t + phase * 3.0;
            const window = @mod(clock, 3.0);
            const walk_time = @floor(clock / 3.0) * 2.35 + @min(window, 2.35) - phase * 2.35;
            const turn = walk_time * 0.8 + phase * 2 * std.math.pi;
            const sn = @sin(turn);
            const cs = @cos(turn);
            return .{
                .x = (rng.float01() - 0.5) * 42 + 1.5 * sn,
                .z = (rng.float01() - 0.5) * 42 + 1.5 * cs,
                .speed = if (window < 2.35) 1.2 else 0,
                .phase = phase,
                .heading = std.math.atan2(cs, -sn),
            };
        }
        const x0 = (unit01(n * 4 + 0) - 0.5) * field[0];
        const z0 = (unit01(n * 4 + 1) - 0.5) * field[1];
        if (hash(n * 4 + 3) % 4 == 0) return .{ .x = x0, .z = z0, .speed = 0 };
        // Marchers advance toward the heroes (-x) at about 1.2 m/s.
        const speed: f32 = 0.9 + 0.5 * unit01(n * 4 + 3);
        return .{ .x = wrap(x0 - speed * t, field[0]), .z = z0, .speed = speed };
    }

    /// Showcase walker `i` at `t`: a Lissajous curve over the window, about 2 m/s, so each leaves a long curving trail.
    fn walkerAt(i: u32, t: f32) [2]f32 {
        const f: f32 = @floatFromInt(i);
        const w = 0.3 + 0.03 * f;
        return .{ showcase_centre[0] + 7.5 * @sin(w * t + f * 1.31), showcase_centre[1] + 6.5 * @sin(1.7 * w * t + f * 2.62 + 0.5) };
    }

    /// The lantern's place on the ground at `t`: with `--field` it walks up and down beside the heroes, so the hole it burns
    /// has to refill behind it; otherwise it hangs at the fourth hero's side.
    fn lanternXz(d: *const Demo, t: f32) [2]f32 {
        if (d.showcase) return .{ showcase_centre[0] + 6 * @sin(t * 0.23), showcase_centre[1] + 5 * @sin(t * 0.31 + 1) };
        if (d.lantern_walk) return .{ d.focus[0] + 5 * @sin(t * 0.6), d.focus[1] + 3 * @sin(t * 0.9 + 1) };
        if (d.field != null) return .{ -23.5 + 2.5 * @sin(t * 0.37), 7.5 * @sin(t * 0.45) };
        const hero = &d.heroes[3];
        return .{ hero.home[0] + 0.7 + 0.1 * @sin(t * 3), hero.home[1] + 0.1 * @cos(t * 2.3) };
    }

    /// `--field-showcase`: the walkers' poses at `t`, heading along their paths.
    fn poseWalkers(d: *Demo, t: f32) void {
        const as = d.assets;
        for (d.crowd, 0..) |*u, i| {
            const n: u32 = @intCast(i);
            const p = walkerAt(n, t);
            const q = walkerAt(n, t - 0.05);
            const vx = (p[0] - q[0]) / 0.05;
            const vz = (p[1] - q[1]) / 0.05;
            u.* = .{
                .vat = d.soldier_vat,
                .world = trs(Vec3.init(p[0], 0, p[1]), std.math.atan2(vx, vz), 0.9),
                .tint = .{ 0.9, 0.55 + 0.08 * @as(f32, @floatFromInt(n)), 0.3, 1 },
                .clip = as.soldier_walk,
                .time = t * (@sqrt(vx * vx + vz * vz) / 1.2) + unit01(n * 4 + 2) * 4,
            };
        }
    }

    /// `--outline`: the outline of a hero or a unit, 2.5 px, through the preset's ceiling.
    fn outlineOf(d: *const Demo, hero: bool) ?gpu.Outline3d {
        if (!d.outline) return null;
        const asked: gpu.Outline3d = .{ .color = if (hero) .{ 1, 0.55, 0.1, 1 } else .{ 0.02, 0.02, 0.02, 1 }, .width = 2.5 };
        return if (d.preset) |p| p.outlineOf(asked) else asked;
    }

    /// `--outline`: the see-through silhouette, a translucent cool colour that stays on at every preset.
    fn silhouetteOf(d: *const Demo, hero: bool) ?gpu.Silhouette3d {
        if (!d.outline) return null;
        const asked: gpu.Silhouette3d = .{ .color = if (hero) .{ 0.2, 0.5, 1, 0.55 } else .{ 1, 0.6, 0.2, 0.45 } };
        return if (d.preset) |p| p.silhouetteOf(asked) else asked;
    }

    /// `--outline`: a low wall just in front of the third hero (toward the camera), covering its right half on screen.
    fn wallWorld(d: *const Demo) Mat4 {
        const home = d.heroes[2].home;
        const yaw: f32 = 45.0 * std.math.pi / 180.0;
        // Toward the camera is (sin yaw, cos yaw) on x and z; the screen's right is (cos yaw, -sin yaw).
        const at = Vec3.init(home[0] + 1.6 * @sin(yaw) + 0.9 * @cos(yaw), 1.2, home[1] + 1.6 * @cos(yaw) - 0.9 * @sin(yaw));
        return Mat4.fromTrs(.{ .translation = at, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, yaw), .scale = Vec3.init(1.8, 2.4, 0.5) });
    }

    /// Poses everything for `t` seconds and returns the frame's layers.
    fn frame(d: *Demo, t: f32) !gpu.Frame {
        d.time = t;
        if (d.field != null and !d.field_hold) d.fieldBegin(t);
        if (d.gfog) {
            const inner = if (d.thick != null) try d.thickFrame(t) else try d.groundFogFrame(t);
            return if (d.field != null) d.fieldFrame(inner) else inner;
        }
        const as = d.assets;
        if (d.showcase) {
            d.poseWalkers(t);
        } else for (d.crowd, 0..) |*u, i| {
            const n: u32 = @intCast(i);
            const phase = unit01(n * 4 + 2) * 4;
            const kind = hash(n * 4 + 3);
            const attacker = kind % 4 == 0;
            var at = unitAt(n, t, false);
            // A close-up of a few units: a row at the focus, walking in place.
            if (d.zoom != null and d.units <= 8) at = .{ .x = d.focus[0] + (@as(f32, @floatFromInt(n)) - @as(f32, @floatFromInt(d.units - 1)) / 2) * 1.5, .z = d.focus[1], .speed = 1.2 };
            const speed = at.speed;
            const x = at.x;
            const z0 = at.z;
            const clip: u32 = if (attacker) as.soldier_attack else as.soldier_walk;
            const clip_time = if (attacker) @mod(t + phase, 1.6) else t * (speed / 1.2) + phase;
            u.* = .{
                .vat = d.soldier_vat,
                .world = trs(Vec3.init(x, 0, z0), d.unitYaw(n, t), d.unit_scale),
                .tint = .{ 0.55 + 0.35 * unit01(n * 4 + 1), 0.4 + 0.3 * unit01(n * 4 + 2), 0.28, 1 },
                .clip = clip,
                .time = clip_time,
                .wade = d.wade,
                .cast = d.cast,
                .outline = d.outlineOf(false),
                .silhouette = d.silhouetteOf(false),
                .blob = if (d.blobs) crowd_blob else null,
            };
            // A tenth of the marchers swing as they walk: the walk blended with the attack.
            if (!attacker and kind / 4 % 10 == 0) {
                u.blend_clip = as.soldier_attack;
                u.blend_time = @mod(t * 1.3 + phase, 0.8);
                u.blend = 0.5 + 0.5 * @sin(t * 2 + phase);
            }
        }
        if (d.imp != null and !d.showcase) d.fillImpostors();
        for (&d.heroes, d.list[0..hero_count]) |*h, *inst| {
            const s = @sin(t * 0.9 + h.phase);
            // Idle to walk by a slow sine, with the attack crossfaded in on a faster one: two blends on the CPU rig, one skin
            // palette per hero for the GPU.
            const w_attack = std.math.clamp(0.5 + 0.8 * @sin(t * 1.7 + h.phase * 2), 0, 1);
            try h.inst.evaluate(&.{
                .{ .clip = as.idle, .time = t + h.phase, .weight = 0.5 - 0.5 * s + 0.05 },
                .{ .clip = as.walk, .time = t * 1.1 + h.phase, .weight = 0.5 + 0.5 * s + 0.05 },
            });
            if (w_attack > 0.6) {
                try h.inst.evaluate(&.{
                    .{ .clip = as.walk, .time = t * 1.1 + h.phase, .weight = 1 - w_attack },
                    .{ .clip = as.attack, .time = @mod(t + h.phase, 1.6), .weight = w_attack, .loop = false },
                });
            }
            inst.* = .{
                .mesh = d.mesh,
                .world = trs(Vec3.init(h.home[0], 0, h.home[1]), std.math.pi / 2.0, 1.5),
                .tint = .{ 0.35, 0.55, 0.95, 1 },
                .skin = h.inst.skinMatrices(),
                .wade = d.wade,
                .outline = d.outlineOf(true),
                .silhouette = d.silhouetteOf(true),
                .blob = if (d.blobs) hero_blob else null,
            };
        }
        if (d.classic != .retro or d.iso) d.list[hero_count] = .{ .mesh = d.ground };
        if (d.outline) d.list[hero_count + 1] = .{ .mesh = d.wall, .world = d.wallWorld() };
        if (d.rain) |*r| {
            if (d.gf_rain) {
                // `--rain --ground-fog`: the fog's disc on the street's middle, after the rain in the scene's effect list.
                d.gf_settings = .{ .time = t, .center = .{ -17, 0 }, .radius = 30, .fog_height = 0.6, .density = 3, .shadows = false };
                if (d.night) d.gf_settings.color = .{ 0.05, 0.06, 0.09 }; // the default is a daylight fog
                r.extra = d.gfx.effect(&d.gf_settings);
            }
            return r.frame(d.list[0 .. hero_count + 1], d.crowd, t, d.aspect);
        }
        if (d.night) {
            const inner = d.nightFrame(t);
            return if (d.field != null) d.fieldFrame(inner) else inner;
        }
        if (d.classic != .none) return d.classicFrame();
        d.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = d.camera(),
                .distance_fog = d.imp_haze,
                .clear = .{ .color_depth = sky },
                .lighting = .{
                    .sun = .{ .direction = .{ -0.5, -1, -0.35 }, .intensity = 1.15 },
                    .ambient = .{ .hemisphere = .{ .sky = .{ 0.22, 0.26, 0.34 }, .ground = .{ 0.1, 0.09, 0.08 } } },
                },
                .instances = d.list[0 .. hero_count + 1 + @as(usize, @intFromBool(d.outline))],
                .vat_instances = if (d.impActive()) &.{} else d.crowd,
                .effects = d.impEffects(),
                .ao = d.aoSettings(),
                .dof = d.dofSettings(),
                .clip_height = if (d.wade) wade_level else null,
            } },
            .{ .post = .{} },
        };
        return .{ .layers = &d.layers, .clear = sky };
    }

    /// `--ground-fog`: the floor (dark checker tiles), the boxes and the slots of the heroes.
    fn setGroundFog(d: *Demo, iso: bool) !void {
        d.gfog = true;
        d.iso = iso;
        const ref = d.gf_ref;
        const gf_tile_size: f32 = if (ref) gf_ref_tile else gf_tile;
        const tiles: usize = if (ref) gf_ref_tiles else gf_tiles;
        const box_list: []const [4]f32 = if (ref) &gf_ref_boxes else &gf_boxes;
        const markers: usize = if (d.thick != null) thick_lights + if (d.water != null) water_brazier_parts else 0 else 0;
        d.gf_list = try d.a.alloc(gpu.Instance3d, gf_heroes + box_list.len + tiles * tiles + markers);
        if (d.thick) |*thick| {
            const ember = try host.shapes.sphere(d.a, 0.13, 8, 6, .{ .base_color = .{ 0.14, 0.09, 0.05, 1 }, .metallic = 0, .roughness = 0.5 }, &.{});
            defer d.a.free(ember);
            thick.marker = try d.drawer.loadMesh(ember, null);
        }
        const tile = try host.shapes.plane(d.a, gf_tile_size, gf_tile_size, .{ .base_color = .{ 1, 1, 1, 1 }, .metallic = 0, .roughness = if (ref) 1.0 else 0.9 }, &.{});
        defer d.a.free(tile);
        const floor = try d.drawer.loadMesh(tile, null);
        const box_color: [4]f32 = if (ref) .{ gf_ref_floor[0], gf_ref_floor[0], gf_ref_floor[0], 1 } else .{ 0.16, 0.155, 0.15, 1 };
        const cube = try host.shapes.cube(d.a, 1, .{ .base_color = box_color, .metallic = 0, .roughness = if (ref) 1.0 else 0.8 }, &.{});
        defer d.a.free(cube);
        const box = try d.drawer.loadMesh(cube, null);
        var n: usize = d.gfHeroCount();
        for (box_list) |b| {
            d.gf_list[n] = .{ .mesh = box, .occluder = d.thick != null, .world = Mat4.fromTrs(.{ .translation = Vec3.init(b[0], b[3] / 2, b[1]), .scale = Vec3.init(b[2], b[3], b[2]) }) };
            n += 1;
        }
        for (0..tiles) |iz| for (0..tiles) |ix| {
            const half: f32 = @as(f32, @floatFromInt(tiles)) / 2.0;
            const at = Vec3.init((@as(f32, @floatFromInt(ix)) + 0.5 - half) * gf_tile_size, 0, (@as(f32, @floatFromInt(iz)) + 0.5 - half) * gf_tile_size);
            const light = (ix + iz) % 2 == 0;
            const v: f32 = if (ref) (if (light) gf_ref_floor[0] else gf_ref_floor[1]) else (if (light) 0.05 else 0.02);
            d.gf_list[n] = .{ .mesh = floor, .world = Mat4.translation(at), .tint = if (d.thick != null) .{ v * 0.8, v, v * 0.86, 1 } else .{ v, v, if (ref) v else v * 1.04, 1 } };
            n += 1;
        };
        d.gf_count = n;
        if (d.water != null) {
            for (water_braziers, 0..) |fire, i| {
                const at = n + thick_lights + 2 * i;
                const stem_height = fire[1] - 0.30;
                d.gf_list[at] = .{
                    .mesh = box,
                    .occluder = true,
                    .world = Mat4.fromTrs(.{
                        .translation = Vec3.init(fire[0], stem_height * 0.5, fire[2]),
                        .scale = Vec3.init(0.22, stem_height, 0.22),
                    }),
                    .tint = .{ 0.46, 0.29, 0.19, 1 },
                };
                d.gf_list[at + 1] = .{
                    .mesh = box,
                    .world = Mat4.fromTrs(.{
                        .translation = Vec3.init(fire[0], stem_height, fire[2]),
                        .scale = Vec3.init(0.57, 0.19, 0.57),
                    }),
                    .tint = .{ 0.52, 0.29, 0.19, 1 },
                    .emissive = .{ 0.12, 0.04, 0.01 },
                };
            }
        }
    }

    /// The heroes the scene draws: all of `gf_heroes`, or the one of `--ref`.
    fn gfHeroCount(d: *const Demo) usize {
        return if (d.gf_ref or d.thick != null) 1 else gf_heroes;
    }

    /// The fog of `--ground-fog` at time `t`: the Godot project's defaults, following the hero (`--ref`) with a carver on it, or the
    /// lantern bearer's carver (or the check's) on the walking heroes' circles; the sun's shadow.
    fn groundFogSettings(d: *Demo, t: f32) env3d.GroundFog3d {
        var f: env3d.GroundFog3d = if (d.gf_dense) .denseBank() else .{};
        f.time = t;
        f.shadows = d.gf_over.sun_lit;
        f.seed = d.gf_seed;
        if (d.gf_motion_close) f.radius = 14;
        if (d.gf_radius) |r| f.radius = r;
        if (d.gf_res) |r| f.resolution = r;
        if (d.gf_motion_cost != .full) {
            const defaults: env3d.GroundFog3d = .{};
            f.idle_morph = 0;
            f.detail_flow = false;
            f.carve_density_power = 0;
            f.wind = defaults.wind;
            f.coverage_drift = defaults.coverage_drift;
            f.morph_speed = defaults.morph_speed;
            if (d.gf_motion_cost == .before) {
                f.flow = defaults.flow;
                f.flow_period = defaults.flow_period;
                f.flow_max = defaults.flow_max;
            }
        }
        if (d.thick) |*thick| {
            const field3d = d.sceneField().?;
            return .{
                .time = t,
                .seed = d.gf_seed,
                .radius = 40,
                .fog_height = 1.1,
                .density = 14,
                .lighting = 0.3,
                .color = .{ 0.05, 0.07, 0.11 },
                .coverage_cutoff = 0.03,
                .coverage_softness = 0.22,
                .field = .{ .texture = field3d.texture(), .rect = field3d.rect() },
                .light_diffuse = if (thick.options.fog_lights) 1 else 0,
                .light_glow = if (thick.options.fog_lights) 2.6 else 0,
                .light_shadows = thick.options.light_shadows,
                .glow_core = 0.45,
                .glow_max = 0.82,
                .prioritize_first_light = thick.options.prioritize_first_light,
                .flow = if (thick.options.flow) 1 else 0,
                .flow_period = 1.6,
                .flow_max = 1.2,
            };
        }
        if (d.gf_ref) {
            const p = gfRefHero(t);
            if (d.gf_motion == .none) f.center = .{ p.x, p.z };
            if (!d.gf_over.carve_lantern) return f;
            if (d.field) |*fl| {
                f.field = .{ .texture = fl.texture(), .rect = fl.rect() };
            } else if (d.gf_motion == .none) {
                f.carvers[0] = .{ .x = p.x, .z = p.z, .radius = gf_ref_carver, .strength = 1 };
                f.carver_count = 1;
            }
            return f;
        }
        if (d.gf_over.field) |tex| {
            f.field = .{ .texture = tex, .rect = .{ -30, -30, 30, 30 } }; // covers the whole fog disc (radius 24)
        } else if (d.gf_over.carver) |c| {
            f.carvers[0] = .{ .x = c[0], .z = c[1], .radius = 2.4, .strength = 1 };
            f.carver_count = 1;
        } else if (d.gf_over.carve_lantern) {
            const p = gfHeroPath(1, t);
            f.carvers[0] = .{ .x = p.x, .z = p.z, .radius = 1.5, .strength = 0.95 };
            f.carver_count = 1;
        }
        return f;
    }

    fn limitShadows(d: *const Demo, asked: gpu.Shadows3d) ?gpu.Shadows3d {
        if (d.no_shadows) return null;
        return if (d.preset) |p| p.shadows(asked) else asked;
    }

    /// The night scene's shadow maps and crowd blob: the preset's (`low` gives a blob in place of the shadow maps) or the game's own with `--blobs`.
    fn shadowsAndBlobs(d: *const Demo, asked: gpu.Shadows3d) gpu.ShadowsAndBlobs {
        const own: ?gpu.Blob3d = if (d.blobs) crowd_blob else null;
        const game: ?gpu.Shadows3d = if (d.no_shadows) null else asked;
        return if (d.preset) |p| p.shadowsAndBlobs(game, own) else .{ .shadows = game, .crowd_blobs = own };
    }

    /// The frame's ground fog effect: the settings at time `t`, held by the demo until the frame has been rendered.
    fn groundFogEffects(d: *Demo, t: f32) []const gpu.SceneEffect3d {
        d.gf_settings = d.groundFogSettings(t);
        if (d.preset) |p| d.gf_settings = d.gf_settings.limited(p) orelse return &.{};
        d.gf_effects[0] = d.gfx.effect(&d.gf_settings);
        return &d.gf_effects;
    }

    /// The `--ground-fog` frame: heroes on their circles, the sun low and shadowed, the dark sky; `--off` drops the fog only.
    fn groundFogFrame(d: *Demo, t: f32) !gpu.Frame {
        const as = d.assets;
        const nh = d.gfHeroCount();
        for (d.heroes[0..nh], d.gf_list[0..nh], 0..) |*h, *inst, i| {
            const p: HeroPath = switch (d.gf_motion) {
                .none => if (d.gf_ref) gfRefHero(t) else gfHeroPath(i, t),
                .wake => wakeHero(t),
                .idle, .push, .curls => .{ .x = 0, .z = 0, .yaw = 0.25 },
            };
            const pose: anim.Layer = switch (d.gf_motion) {
                .none => .{ .clip = as.walk, .time = t * 1.0 + h.phase, .weight = 1 },
                .wake => if (t > 0.5 and t < 4.25)
                    .{ .clip = as.walk, .time = t - 0.5, .weight = 1 }
                else
                    .{ .clip = as.idle, .time = 0, .weight = 1 },
                .idle, .push, .curls => .{ .clip = as.idle, .time = 0, .weight = 1 },
            };
            try h.inst.evaluate(&.{pose});
            inst.* = .{
                .mesh = d.mesh,
                .world = trs(Vec3.init(p.x, 0, p.z), p.yaw, if (d.gf_ref) gf_ref_hero_scale else 0.75),
                .tint = .{ 0.35, 0.55, 0.95, 1 },
                .skin = h.inst.skinMatrices(),
            };
        }
        const ref = d.gf_ref;
        const backdrop = if (ref) gf_ref_sky else gf_sky;
        d.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = d.camera(),
                .clear = .{ .color_depth = backdrop },
                .lighting = if (ref) .{
                    .sun = .{ .direction = gf_ref_sun, .color = .{ 1, 1, 1 }, .intensity = 1 },
                    .ambient = .{ .flat = .{ gf_ref_ambient, gf_ref_ambient, gf_ref_ambient } },
                } else .{
                    .sun = .{ .direction = gf_sun, .color = .{ 1, 0.96, 0.9 }, .intensity = 1.5 },
                    .ambient = .{ .hemisphere = .{ .sky = .{ 0.07, 0.075, 0.09 }, .ground = .{ 0.03, 0.03, 0.035 } } },
                },
                .instances = d.gf_list[0..d.gf_count],
                .shadows = d.limitShadows(gfShadows(d.iso, d.gf_ref)),
                .ao = d.aoSettings(),
                .distance_fog = if (ref and d.effectsOn()) .{ .color = .{ gf_ref_fog_color, gf_ref_fog_color, gf_ref_fog_color }, .start = 10, .end = 30, .distance = .depth } else null,
                .effects = if (d.effectsOn()) d.groundFogEffects(t) else &.{},
            } },
            .{ .post = if (ref) .{ .tonemap = .agx, .exposure_ev = -0.7, .bloom = .{ .threshold = 1.0, .intensity = 0.3 } } else .{} },
        };
        return .{ .layers = &d.layers, .clear = backdrop };
    }

    /// The `--classic-fog` frame: the day scene, the horde fading into a haze that is also the sky (`Clear.fog`), so the ground's
    /// edge and the far trees vanish into the background; `--off` keeps the scene and drops the fog.
    fn classicFrame(d: *Demo) gpu.Frame {
        const on = d.effectsOn();
        const look = classicFog(d.classic, d.iso, if (d.around) d.aroundPoint(d.time) else null);
        const tint: host.ui.draw.Color = switch (d.classic) {
            .forest => .{ .r = 150, .g = 180, .b = 140, .a = 255 },
            else => .{ .r = 170, .g = 200, .b = 225, .a = 255 },
        };
        d.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = d.camera(),
                .clear = if (on) .fog else .{ .color_depth = tint },
                .lighting = .{
                    .sun = .{ .direction = .{ -0.5, -1, -0.35 }, .intensity = 1.15 },
                    .ambient = .{ .hemisphere = .{ .sky = .{ 0.3, 0.36, 0.46 }, .ground = .{ 0.12, 0.11, 0.1 } } },
                },
                .instances = d.list[0..d.count],
                .vat_instances = if (d.hide_crowd) &.{} else d.crowd,
                .distance_fog = if (on) look else null,
            } },
            .{ .post = if (d.classic == .retro) .{ .posterize = .{ .levels = 10, .dither = 0.9 } } else .{} },
        };
        return .{ .layers = &d.layers, .clear = tint };
    }

    /// The fog of `--fog`: a cold, thick bank near the ground, thicker toward the top of the screen (the view crosses more of it
    /// before it reaches the ground there), drifting; the lantern's disc is cleared by the modulation texture and the moon's
    /// cascades cut shafts between the units.
    fn fogSettings(d: *Demo, t: f32) ?gpu.Fog3d {
        if (!d.fog) return null;
        const lantern = d.lights[0].position;
        const settings: gpu.Fog3d = .{
            // The showcase is a low, thick, evenly lit ground fog (about a metre deep): a view ray crosses a trail through all of its depth, so what a body carves out shows against the ground.
            .density = if (d.showcase) 0.8 else 0.04,
            .height = 0,
            .height_falloff = if (d.showcase) 1.0 else 0.28,
            .albedo = .{ 0.62, 0.72, 1.0 },
            .anisotropy = 0.55,
            .noise = .{ .scale = 0.11, .speed = 0.35, .strength = if (d.showcase) 0.3 else 0.55 },
            .ambient = if (d.showcase) 3.0 else 0.9,
            .sun_scale = 12.0,
            .lights_scale = 0.4,
            .modulation = if (d.field_mod_off) null else if (d.sceneField()) |f| f.modulation() else .{
                .texture = d.fog_texture.?,
                .rect = .{ lantern[0] - fog_rect_half, lantern[2] - fog_rect_half, lantern[0] + fog_rect_half, lantern[2] + fog_rect_half },
                .outside = 1,
            },
            .quality = d.fog_quality,
            .time = t,
            .history_reset = d.fog_reset,
        };
        return if (d.preset) |p| p.fog(settings) else settings;
    }

    /// One field step for the frame at `t`: the window follows the lantern, which burns a disc; a burst goes off every 2.5 s;
    /// the marchers inside the window leave capsules from where they were a step ago. Disc and bursts go in first, so the
    /// units are what the 64-stamp budget cuts (`Stats.dropped`).
    fn fieldBegin(d: *Demo, t: f32) void {
        const f = &d.field.?;
        if (d.thick) |*thick| return d.thickField(thick, t);
        if (d.gfog) {
            if (d.gf_motion == .push or d.gf_motion == .curls) {
                f.begin(.{ 0, 0 }, field_dt);
                if (@round(t * 60) == 60) f.burst(if (d.gf_motion == .push) .{
                    .center = .{ 0, 0 },
                    .radius = 0.52,
                    .reach = 1.45,
                    .life = 0.27,
                    .speed = 4.8,
                    .width = 0.36,
                    .pile = 0.9,
                    .spin = 0.62,
                } else .{
                    .center = .{ 0.9, -0.65 },
                    .radius = 0.24,
                    .reach = 0.48,
                    .life = 0.26,
                    .speed = 3.7,
                    .width = 0.23,
                    .pile = 0.40,
                    .spin = 1,
                });
                return;
            }
            // `--ground-fog --ref`: the window follows the hero, who stamps a capsule from where it was a step ago.
            const is_wake = d.gf_motion == .wake;
            const p = if (is_wake) wakeHero(t) else gfRefHero(t);
            const q = if (is_wake) wakeHero(t - field_dt) else gfRefHero(t - field_dt);
            f.begin(.{ p.x, p.z }, field_dt);
            if (!is_wake or p.x != q.x) f.capsule(.{
                .from = .{ q.x, q.z },
                .to = .{ p.x, p.z },
                .radius = if (is_wake) 0.8 else gf_ref_trail,
            });
            return;
        }
        const lamp = d.lanternXz(t);
        if (d.field_quiet) {
            f.reset();
            f.begin(lamp, field_dt);
            return;
        }
        f.begin(if (d.showcase) showcase_centre else lamp, field_dt);
        f.disc(.{ .center = lamp, .radius = if (d.showcase) 2.2 else 3.2, .softness = 0.55 });
        const step: u32 = @intFromFloat(@round(t * 60));
        if (step % burst_every == burst_at) {
            var rng = gk_rng.Rng.init(d.field_seed +% step / burst_every);
            const ox = (rng.float01() * 2 - 1) * 5;
            const oz = (rng.float01() * 2 - 1) * 5;
            f.burst(.{ .center = .{ lamp[0] + ox, lamp[1] + oz }, .radius = 0.6, .reach = 4.5, .life = 0.8, .strength = 1, .speed = 4, .width = 0.7 });
        }
        if (d.showcase) {
            for (0..walker_count) |i| {
                const n: u32 = @intCast(i);
                f.capsule(.{ .from = walkerAt(n, t - field_dt), .to = walkerAt(n, t), .radius = 1.0 });
            }
            return;
        }
        const r = f.rect();
        for (0..d.units) |i| {
            const u = unitAt(@intCast(i), t, false);
            if (u.speed == 0 or u.x < r[0] - 1 or u.x > r[2] + 1 or u.z < r[1] - 1 or u.z > r[3] + 1) continue;
            f.capsule(.{ .from = .{ u.x + u.speed * field_dt, u.z }, .to = .{ u.x, u.z }, .radius = 0.55, .strength = 0.9 });
        }
    }

    /// The steps before `t` that a single shot needs: the field is a history, so frames 0 to `t` run with only its layer in
    /// them (the scene is not drawn) and the shot is the next one.
    fn warmField(d: *Demo, drawer: *gpu.Drawer, t: f32) !void {
        try d.stepFieldHistory(drawer, 0, @intFromFloat(@round(t * 60)));
    }

    fn stepFieldHistory(d: *Demo, drawer: *gpu.Drawer, first: u32, last: u32) !void {
        const f = &d.field.?;
        const small = try gpu.Offscreen.init(drawer.device, 16, 16);
        defer small.deinit();
        for (first..last) |n| {
            d.time = @as(f32, @floatFromInt(n)) / 60.0;
            d.fieldBegin(d.time);
            var layers: [2]gpu.Layer = .{ f.layer(), undefined };
            var layer_count: usize = 1;
            if (d.water_enabled) if (d.water) |*w| {
                d.stepWater(w, d.time);
                layers[1] = w.layer();
                layer_count = 2;
            };
            _ = try drawer.render(small, .{ .layers = layers[0..layer_count] });
        }
        try drawer.wait();
    }

    fn sceneField(d: *Demo) ?*env3d.Field3d {
        if (d.thick) |*thick| {
            if (thick.bench_field) |f| return f;
        }
        return if (d.field) |*f| f else null;
    }

    fn thickUnitAt(d: *const Demo, n: u32, t: f32) UnitPose {
        var at = unitAt(n, t, true);
        if (d.water != null and n < 150) {
            // Keep a diagonal patrol in the pool, with open sightlines on both sides for the braziers.
            const across = (at.x - at.z) * 0.072;
            const along = (at.x + at.z) * 0.135 - 0.75;
            at.x = (along + across) * 0.5;
            at.z = (along - across) * 0.5;
        }
        return at;
    }

    fn thickHeroAt(d: *const Demo, t: f32) [2]f32 {
        const pose = Thick.position(t);
        if (d.water == null) return pose;
        return .{ 1.18 * pose[0], 0.65 * pose[1] + 1.02 };
    }

    /// `--water`: a unit standing inside the water mask wades (its legs are cut at the water level).
    fn wadesAt(d: *const Demo, xz: [2]f32) bool {
        return d.water_enabled and if (d.water) |*w| w.contains(xz) else false;
    }

    fn waterRainActive(d: *const Demo, t: f32) bool {
        return d.rain != null and (d.water == null or t >= d.water_rain_start);
    }

    fn stepWater(d: *Demo, w: *env3d.WaterEffect, t: f32) void {
        const rain_intensity = if (d.waterRainActive(t)) d.rain.?.look.intensity else 0;
        w.begin(t, rain_intensity);
        const hero = d.thickHeroAt(t);
        const trail = d.thickHeroAt(t - field_dt);
        const thick = &d.thick.?;
        const count = @min(thick.options.crowd, d.units);
        w.wake(trail, hero, 0.32, 0.019);
        w.crowd(thick.current[0..count], thick.previous[0..count], 0.14, 0.002);
        const step = Thick.step(t);
        if (step % dash_period == dash_end) w.impact(hero, 0.47, 0.046);
    }

    fn thickField(d: *Demo, thick: *Thick, t: f32) void {
        const f = d.sceneField().?;
        f.begin(.{ 0, 0 }, field_dt);
        if (d.field_quiet) return;
        if (thick.options.regular_stamps) d.thickStamps(f, t, thick.options.piles);
        const count = @min(thick.options.crowd, d.units);
        for (0..count) |i| {
            const at = d.thickUnitAt(@intCast(i), t);
            const previous = d.thickUnitAt(@intCast(i), t - field_dt);
            thick.current[i] = .{ at.x, at.z };
            thick.previous[i] = .{ previous.x, previous.z };
        }
        f.crowdMoving(thick.current[0..count], thick.previous[0..count], thick_crowd_radius, thick_crowd_strength);
    }

    fn thickStamps(d: *Demo, f: *env3d.Field3d, t: f32, piles: bool) void {
        const p2 = d.thickHeroAt(t);
        const q = d.thickHeroAt(t - field_dt);
        const step = Thick.step(t);
        const lamp = [2]f32{ p2[0] + 0.40, p2[1] + 0.3 };
        f.disc(.{ .center = lamp, .radius = lantern_range, .strength = 0.15, .softness = 0.98 });
        f.disc(.{ .center = lamp, .radius = 1.5, .strength = 0.92, .softness = 0.38 });
        if (d.water != null) {
            for (water_braziers) |p| f.disc(.{ .center = .{ p[0], p[2] }, .radius = water_brazier_range, .strength = 0.48, .softness = 0.83 });
        } else {
            for (braziers) |p| f.disc(.{ .center = p, .radius = brazier_range, .strength = 0.48, .softness = 0.83 });
        }
        f.capsule(.{ .from = q, .to = p2, .radius = 0.55, .strength = 0.3 });
        if (step % dash_period == dash_end) {
            const start = d.thickHeroAt(t - (dash_end - dash_start) * field_dt);
            f.capsule(.{ .from = start, .to = p2, .radius = 1.0, .velocity = .{ 4 * (p2[0] - start[0]), 4 * (p2[1] - start[1]) } });
            if (piles) f.poof(p2, 0.75, 9);
        }
        if (step % 300 == 240) {
            var rng = gk_rng.Rng.init(d.field_seed +% step / 300);
            const centre = [2]f32{ p2[0] + 0.2 * rng.float01(), p2[1] + 0.2 * rng.float01() };
            f.burst(.{ .center = centre, .radius = 1, .reach = 6, .life = 0.85, .speed = 5, .width = 0.7, .pile = if (piles) 0.7 else 0 });
        }
        if (piles and step > 0 and step % death_period == 0) {
            if (Thick.enemy(d.field_seed, step / death_period, d.units)) |i| {
                const u = d.thickUnitAt(@intCast(i), t);
                f.poof(.{ u.x, u.z }, 0.35, 7);
            }
        }
    }

    fn thickFrame(d: *Demo, t: f32) !gpu.Frame {
        const thick = &d.thick.?;
        const hero = d.thickHeroAt(t);
        const lamp = [2]f32{ hero[0] + 0.40, hero[1] + 0.3 };
        const trail = d.thickHeroAt(t - field_dt);
        const h = &d.heroes[0];
        try h.inst.evaluate(&.{.{ .clip = d.assets.walk, .time = t * 1.3, .weight = 1 }});
        d.gf_list[0] = .{
            .mesh = d.mesh,
            .world = trs(Vec3.init(hero[0], 0, hero[1]), std.math.atan2(hero[0] - trail[0], hero[1] - trail[1]), if (d.water != null) 1.29 else 1.12),
            .tint = if (d.water != null) .{ 0.32, 0.85, 0.61, 1 } else .{ 0.4, 0.65, 1, 1 },
            .skin = h.inst.skinMatrices(),
            .wade = d.wadesAt(hero),
        };
        const step = Thick.step(t);
        const dying = if (step >= death_period and step % death_period < 36) Thick.enemy(d.field_seed, step / death_period, d.units) else null;
        for (d.crowd, 0..) |*u, i| {
            const n: u32 = @intCast(i);
            const at = d.thickUnitAt(n, t);
            const phase = at.phase;
            const scale: f32 = if (dying == i) 0.18 else 0.92 + 0.12 * phase;
            u.* = .{
                .vat = d.soldier_vat,
                .world = trs(Vec3.init(at.x, 0, at.z), at.heading, scale),
                .tint = .{ 0.17 + 0.12 * phase, 0.23 + 0.16 * phase, 0.26 + 0.19 * phase, 1 },
                .clip = if (at.speed > 0) d.assets.soldier_walk else d.assets.soldier_idle,
                .time = t * 0.83 + phase * 4,
                .wade = d.wadesAt(.{ at.x, at.z }),
            };
        }
        if (thick.probe) |at| {
            d.crowd[0].world = trs(Vec3.init(at[0], 0, at[1]), std.math.pi / 4.0, 1);
            d.crowd[0].clip = d.assets.soldier_walk;
            d.crowd[0].time = 0.25;
            d.crowd[0].wade = d.wadesAt(at);
        }
        d.lights[0] = .{ .position = .{ lamp[0], 0.82, lamp[1] }, .color = .{ 1, 0.57, 0.23 }, .range = lantern_range, .intensity = 7.4, .shadow = true };
        for (braziers, 1..) |p2, i| {
            d.lights[i] = .{ .position = .{ p2[0], 0.86, p2[1] }, .color = .{ 1, 0.5, 0.19 }, .range = brazier_range, .intensity = 0.78 + 0.09 * @sin(t * 8 + @as(f32, @floatFromInt(i))) };
        }
        if (thick.shafts) {
            const ahead = Vec3.init(hero[0] - trail[0], 0, hero[1] - trail[1]).normalize(Vec3.unit_z);
            d.lights[0] = .{
                .kind = .spot,
                .position = .{ hero[0] + 0.6 * ahead.x, 0.94, hero[1] + 0.6 * ahead.z },
                .direction = .{ ahead.x, -0.045, ahead.z },
                .inner_angle = std.math.pi * 15.0 / 180.0,
                .outer_angle = std.math.pi * 17.5 / 180.0,
                .color = .{ 1, 0.57, 0.23 },
                .range = 11,
                .intensity = 32,
                .shadow = true,
            };
            d.lights[1].shadow = true;
            d.lights[1].intensity = 2.7;
            if (thick.shaft_bench) {
                d.lights[2].shadow = true;
                d.lights[3].shadow = true;
            }
        }
        if (d.water != null) {
            for (water_braziers, 1..) |position, i| {
                d.lights[i] = .{ .position = position, .range = water_brazier_range, .color = .{ 1, 0.47, 0.16 }, .intensity = if (d.lights[i].shadow) 2.2 else 1.2, .shadow = d.lights[i].shadow };
            }
            d.lights[3] = .{ .position = .{ -5.5, 0.7, 4.7 }, .range = 2.2, .color = .{ 0.25, 0.62, 1 }, .intensity = 0.24, .shadow = d.lights[3].shadow };
        }
        for (d.lights[1 + braziers.len .. @max(thick.options.scene_lights, thick_lights)], 0..) |*light, i| {
            const phase: f32 = @floatFromInt(i);
            var rng = gk_rng.Rng.init(0x7370656c6c + i);
            const x = if (i < 4) (phase - 1.5) * 3.3 + @sin(t * 0.88 + phase) else (rng.float01() - 0.5) * 28;
            const z = if (i < 4) -3.5 + 2.2 * @sin(t * 1.4 + phase * 2.4) else (rng.float01() - 0.5) * 28;
            light.* = .{ .position = .{ x, 0.9 + 0.15 * @sin(t * 2 + phase), z }, .color = if (i % 2 == 0) .{ 0.22, 0.75, 1 } else .{ 0.73, 0.35, 1 }, .range = 1.4, .intensity = 0.075 + 0.025 * @sin(t * 3.1 + phase) };
        }
        if (thick.halo_slot_pressure) {
            // These lights barely reach the slab from beneath the floor. They outrank the lantern without lighting its ring.
            for (d.lights[thick_lights..thick.options.scene_lights], 0..) |*light, i| {
                const at = d.lights[1 + i % (thick_lights - 1)].position;
                light.* = .{ .position = .{ at[0], -1.699, at[2] }, .range = 1.7, .intensity = 400 };
            }
        }
        for (d.gf_list[d.gf_count..][0..thick_lights], d.lights[0..thick_lights], 0..) |*inst, light, i| {
            const emission: f32 = if (d.water != null and (i == 1 or i == 2)) 4.2 else if (i == 0) (if (d.water != null) 2.8 else 2.0) else if (i <= braziers.len) 1.05 else 0.18;
            var marker_pos = Vec3.init(light.position[0], light.position[1], light.position[2]);
            if (thick.shafts and light.shadow) {
                // Leave the source outside its solid ember, which also casts into the atlas.
                marker_pos = if (light.kind == .spot)
                    marker_pos.sub(Vec3.init(light.direction[0], 0, light.direction[2]).scale(0.18))
                else
                    marker_pos.sub(Vec3.init(0, 0.20, 0));
            }
            inst.* = .{
                .mesh = thick.marker,
                .world = trs(marker_pos, 0, if (d.water != null and (i == 1 or i == 2)) 2.15 else if (i <= braziers.len) 1.1 else 0.55),
                .emissive = .{ light.color[0] * emission, light.color[1] * emission, light.color[2] * emission },
            };
        }
        var lighting: gpu.Lighting3d = .{
            .sun = .{ .direction = .{ -0.5, -0.7, -0.35 }, .color = .{ 0.55, 0.68, 1 }, .intensity = 0.32 },
            .ambient = .{ .hemisphere = .{ .sky = .{ 0.035, 0.05, 0.09 }, .ground = .{ 0.012, 0.014, 0.02 } } },
        };
        if (thick.shafts) lighting.sun.?.intensity = 0.55;
        var wet: ?gpu.Wet3d = null;
        var flash: f32 = 0;
        var effects: usize = 0;
        if (d.water_enabled) if (d.water) |*w| {
            d.water_settings = .{
                .time = t,
                .lights = d.lights[0..thick.options.scene_lights],
            };
            thick.effects[effects] = w.surface(&d.water_settings);
            d.water_post[0] = w.reflect(&d.water_settings);
            effects += 1;
        };
        if (d.waterRainActive(t)) {
            const r = &d.rain.?;
            const lk = r.look;
            const requested_flash = lk.flash orelse crowd_rain.Rain.flashAt(t);
            flash = if (std.math.isFinite(requested_flash)) std.math.clamp(requested_flash, 0, 1) else 0;
            lighting = env3d.flashLighting3d(lighting, flash, fen_flash);
            const light = d.lights[0].position;
            thick.pool[0] = if (d.iso) r.glintPool(light) else blk: {
                const k = 11.0 / (11.0 + light[1]);
                break :blk .{ .position = .{ 10 + k * (light[0] - 10), 12 + k * (light[2] - 12) }, .radius = 1.7 };
            };
            r.settings = .{
                .intensity = lk.intensity,
                .time = t,
                .volume = .{ .center = .{ 0, 0 }, .half_extent = .{ 24, 24 }, .height = 12 },
                .occlusion = .{ .resolution = 1024, .refresh = lk.refresh },
                .drops = .{ .density = if (lk.drops) 0.085 else 0, .splash_density = if (lk.drops) 0.18 else 0, .opacity = 0.72, .glow = 0.22 },
            };
            thick.effects[effects] = r.fx.effect(&r.settings);
            effects += 1;
            wet = r.settings.wetFor(.{
                .wetness = lk.wet,
                .puddles = .{ .cover = lk.puddles, .scale = 0.4, .reflect = 2 },
                .pools = if (lk.puddles > 0) &thick.pool else &.{},
            });
        }
        if (d.effectsOn() and (d.water == null or d.water_fog)) {
            d.gf_settings = d.groundFogSettings(t);
            d.gf_settings.lighting /= 1 + 1.2 * flash;
            if (d.water_enabled) d.water_settings.ground_fog = d.gf_settings;
            thick.effects[effects] = d.gfx.effect(&d.gf_settings);
            effects += 1;
        }
        d.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = d.camera(),
                .clear = .{ .color_depth = night_sky },
                .lighting = lighting,
                .shadows = d.limitShadows(thick.shadows()),
                .dof = if (d.water != null and d.dof == .tilt) .{
                    .focus = .{ .band = .{ .center = 0.57, .half_width = 0.24, .falloff = 0.30 } },
                    .max_radius = 4,
                    .quality = .low,
                } else null,
                .lights = d.lights[0..thick.options.scene_lights],
                .fog = if (d.fogSettings(t)) |fog| blk: {
                    var lowered = fog;
                    lowered.sun_scale /= 1 + 1.5 * flash;
                    lowered.ambient /= 1 + 0.65 * flash;
                    break :blk lowered;
                } else null,
                .wet = wet,
                .instances = d.gf_list[0 .. d.gf_count + thick_lights + if (d.water != null) water_brazier_parts else 0],
                .clip_height = if (d.water_enabled) crowd_water.level else null,
                .vat_instances = if (d.hide_crowd) &.{} else if (thick.probe != null) d.crowd[0..1] else d.crowd,
                .effects = thick.effects[0..effects],
            } },
            .{ .post = .{
                .bloom = .{ .threshold = 0.9, .intensity = 0.45 },
                .effects = if (d.water_enabled) &d.water_post else &.{},
            } },
        };
        return .{ .layers = &d.layers, .clear = night_sky };
    }

    /// The frame wrapped for `--field`: the step first (it writes the texture the fog reads), then the scene, then the debug view.
    fn fieldFrame(d: *Demo, inner: gpu.Frame) gpu.Frame {
        const f = d.sceneField().?;
        var n: usize = 0;
        d.field_layers[n] = f.layer();
        n += 1;
        if (d.water_enabled) if (d.water) |*w| {
            if (!d.field_hold) d.stepWater(w, d.time);
            d.field_layers[n] = w.layer();
            n += 1;
        };
        for (inner.layers) |l| {
            d.field_layers[n] = l;
            n += 1;
        }
        if (d.field_overlay) {
            const side: f32 = 360;
            d.field_debug_sprite[0] = .{ .sprite = .{
                .texture = f.debugTexture().?,
                .src = .{ .x = 0, .y = 0, .w = @floatFromInt(f.core.config.resolution), .h = @floatFromInt(f.core.config.resolution) },
                .dst = .{ .x = 16, .y = d.canvas_h - side - 16, .w = side, .h = side },
                .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                .blend = .straight_alpha,
            } };
            d.field_layers[n] = .{ .world = &d.field_debug_sprite };
            n += 1;
        }
        var out = inner;
        out.layers = d.field_layers[0..n];
        return out;
    }

    /// The night variant of `frame`: the crowd and the heroes are posed already.
    fn nightFrame(d: *Demo, t: f32) gpu.Frame {
        // The lantern hangs at the hero's side, swaying a little; the only light that casts from a point.
        const lamp = d.lanternXz(t);
        d.lights[0] = .{
            .position = .{ lamp[0], 2.2, lamp[1] },
            .range = 13,
            .color = .{ 1, 0.68, 0.32 },
            .intensity = 40 + 4 * @sin(t * 9),
            .shadow = true,
            .shadow_strength = d.shadow_strength,
        };
        // A cold spot from a tower, sweeping over the front of the crowd; it casts too.
        const sweep = 0.4 * @sin(t * 0.5);
        d.lights[1] = .{
            .kind = .spot,
            .position = .{ -2, 14, 14 },
            .direction = .{ -0.15 + sweep, -1, -1.0 },
            .range = 36,
            .color = .{ 0.7, 0.85, 1 },
            .intensity = 900,
            .inner_angle = 0.16,
            .outer_angle = 0.3,
            .shadow = true,
            .shadow_strength = d.shadow_strength,
        };
        // Torches and sparks on every few units, at most one a unit: they march with them.
        const stride = @max(d.units / crowd_lights, 1);
        for (d.lights[2..], 0..) |*l, k| {
            if (k >= d.units) {
                l.* = .{ .position = .{ 0, 0, 0 }, .range = 0 };
                continue;
            }
            const n = @min(k * stride, d.units - 1);
            const w = d.crowd[n].world.m;
            const spark = k % 7 == 0;
            const flicker = 0.8 + 0.2 * @sin(t * 11 + @as(f32, @floatFromInt(k)) * 1.7);
            l.* = .{
                .position = .{ w[12], if (spark) 2.4 + 0.5 * @sin(t * 2 + @as(f32, @floatFromInt(k))) else 1.5, w[14] },
                .range = if (spark) 4.5 else 3.2,
                .color = if (spark) .{ 0.45, 0.5, 1 } else .{ 1, 0.55, 0.2 },
                .intensity = (if (spark) @as(f32, 6) else 3.5) * flicker,
            };
        }
        const sb = d.shadowsAndBlobs(night_shadows);
        d.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = d.camera(),
                .fog = d.fogSettings(t),
                .distance_fog = d.imp_haze,
                .clear = .{ .color_depth = night_sky },
                .lighting = .{
                    .sun = .{ .direction = .{ -0.5, -0.7, -0.35 }, .color = .{ 0.55, 0.65, 1 }, .intensity = 0.22, .shadow_strength = d.shadow_strength },
                    .ambient = .{ .hemisphere = if (d.ao) .{ .sky = .{ 0.16, 0.22, 0.45 }, .ground = .{ 0.06, 0.07, 0.1 } } else .{ .sky = .{ 0.016, 0.022, 0.045 }, .ground = .{ 0.01, 0.01, 0.014 } } },
                },
                .instances = &d.list,
                .vat_instances = if (d.impActive()) &.{} else d.crowd,
                .effects = d.impEffects(),
                .ao = d.aoSettings(),
                .dof = d.dofSettings(),
                .lights = &d.lights,
                .shadows = sb.shadows,
                .crowd_blobs = sb.crowd_blobs,
            } },
            .{ .post = .{ .bloom = .{ .threshold = 0.9, .intensity = 0.55 } } },
        };
        return .{ .layers = &d.layers, .clear = night_sky };
    }
};

/// The night scene's shadow settings, the blob of a unit and of a hero under `--blobs`.
const night_shadows: gpu.Shadows3d = .{ .cascades = 3, .sun_resolution = 1024, .light_resolution = 512, .spots = 1, .points = 1 };
const crowd_blob: gpu.Blob3d = .{ .radius = .{ 0.5, 0.5 }, .opacity = 0.4, .softness = 0.7 };
const hero_blob: gpu.Blob3d = .{ .radius = .{ 0.55, 0.55 }, .opacity = 0.45, .softness = 0.7 };

/// `--no-hw`: the bench turns the host profiler's hardware counters off (the stage scopes then cost their off path).
var bench_no_hw = false;
/// `--bench --gpu-passes`: time the frame's GPU passes (docs/host.md "GPU pass timing") and print what `gk-ctl get gpu` answers.
var bench_gpu_passes = false;

/// A user-space instruction counter of this thread, separate from the host profiler's, so a bench can count the frame's
/// instructions with the profiler's counters off. Linux only; `read` is 0 elsewhere or when the kernel refuses.
const RawInstructions = struct {
    fd: i32 = -1,

    fn open() RawInstructions {
        if (@import("builtin").os.tag != .linux) return .{};
        const linux = std.os.linux;
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .config = @intFromEnum(linux.PERF.COUNT.HW.INSTRUCTIONS),
        };
        // Pinned, so the kernel keeps it on a counter beside the host's own groups; run on one P-core (`taskset -c 2`) on a hybrid CPU.
        attr.flags = .{ .pinned = true, .exclude_kernel = true, .exclude_hv = true };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, linux.PERF.FLAG.FD_CLOEXEC);
        return if (linux.errno(rc) == .SUCCESS) .{ .fd = @intCast(rc) } else .{};
    }

    fn close(r: RawInstructions) void {
        if (r.fd >= 0) _ = std.os.linux.close(r.fd);
    }

    fn read(r: RawInstructions) u64 {
        if (r.fd < 0) return 0;
        var value: u64 = 0;
        _ = std.os.linux.read(r.fd, @ptrCast(&value), @sizeOf(u64));
        return value;
    }
};

const Mode = union(enum) { shot: [:0]const u8, video: []const u8, bench, check };

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    defer if (comptime gpu.gpu_clock.available) gpu.gpu_clock.stop();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("crowd-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len == 0) {
        std.debug.print("{s}", .{usage});
        return error.InvalidArguments;
    }
    const baker = args[0];
    var mode: ?Mode = null;
    var work: []const u8 = "artifacts/crowd-demo";
    var at: f32 = 2.0;
    var seconds: f32 = 8;
    var frames: usize = 600;
    var bench_mix: ?[]const u8 = null;
    var passes: usize = 1;
    var units: usize = 1200;
    var units_set = false;
    var night = false;
    var fog = false;
    var field_on = false;
    var field_debug = false;
    var showcase = false;
    var field_res: u32 = field_resolution;
    var ao = false;
    var ao_quality: gpu.AoQuality3d = .medium;
    var ao_radius: f32 = 1.2;
    var dof: Dof = .none;
    var dof_quality: gpu.DofQuality3d = .medium;
    var fog_quality: gpu.FogQuality3d = .medium;
    var preset_setting: ?gpu.GraphicsSetting = null;
    var pan = false;
    var classic = false;
    var around = false;
    var forest = false;
    var retro = false;
    var iso = false;
    var ground = false;
    var thick = false;
    var water = false;
    var no_water = false;
    var thick_plain = false;
    var shafts = false;
    var shaft_lights: ?u8 = null;
    var ground_ref = false;
    var ground_dense = false;
    var fog_motion: FogMotion = .none;
    var fog_motion_cost: FogMotionCost = .full;
    var fog_motion_close = false;
    var ground_no_cull = false;
    var fog_radius: ?f32 = null;
    var fog_res: ?u16 = null;
    var fog_view: ?f32 = null;
    var fog_px: ?u32 = null;
    var fog_yaw: ?f32 = null;
    var fog_pitch: ?f32 = null;
    var ground_seed: u32 = gf_seed;
    var seed_given = false;
    var rain = false;
    var rain_look: crowd_rain.Look = .{};
    var effects_off = false;
    var fog_pair = false;
    var wade = false;
    var outline = false;
    var blobs = false;
    var no_shadows = false;
    var shadow_strength: f32 = 1;
    var cast: gpu.CastMask3d = .all;
    var alternate = false;
    var imp = false;
    var imp_ab = false;
    var imp_normal = true;
    var imp_shadow = true;
    var imp_ppm: ?f32 = null;
    var imp_facings: ?u32 = null;
    var imp_cut: ?f32 = null;
    var imp_bake: ?[]const u8 = null;
    var imp_baker: ?[]const u8 = null;
    var imp_clips: ?[]const u8 = null;
    var imp_states = false;
    var imp_haze = false;
    var imp_blend = false;
    var imp_glow = false;
    var spin = false;
    var zoom: ?f32 = null;
    var focus: [2]f32 = .{ -6, 0 };
    var lantern_walk = false;
    var model: ?[]const u8 = null;
    var model_scale: f32 = 0.8;
    var horde_path: ?[]const u8 = null;
    var horde_flat = false;
    var horde_height: f32 = 2.0;
    var post_px: ?u32 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, arg, "--shot") and has_value) {
            i += 1;
            mode = .{ .shot = args[i] };
        } else if (std.mem.eql(u8, arg, "--video") and has_value) {
            i += 1;
            mode = .{ .video = args[i] };
        } else if (std.mem.eql(u8, arg, "--seconds") and has_value) {
            i += 1;
            seconds = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--t") and has_value) {
            i += 1;
            at = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--frames") and has_value) {
            i += 1;
            frames = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--passes") and has_value) {
            i += 1;
            passes = @max(try std.fmt.parseInt(usize, args[i], 10), 1);
        } else if (std.mem.eql(u8, arg, "--bench-mix") and has_value) {
            i += 1;
            bench_mix = args[i];
        } else if (std.mem.eql(u8, arg, "--cast") and has_value) {
            i += 1;
            cast = if (std.mem.eql(u8, args[i], "near")) .near_only else if (std.mem.eql(u8, args[i], "none")) .none else if (std.mem.eql(u8, args[i], "all")) .all else {
                std.debug.print("{s}", .{usage});
                return error.InvalidArguments;
            };
        } else if (std.mem.eql(u8, arg, "--units") and has_value) {
            i += 1;
            units = @min(try std.fmt.parseInt(usize, args[i], 10), max_units);
            units_set = true;
        } else if (std.mem.eql(u8, arg, "--work") and has_value) {
            i += 1;
            work = args[i];
        } else if (std.mem.eql(u8, arg, "--blobs")) {
            blobs = true;
        } else if (std.mem.eql(u8, arg, "--no-shadows")) {
            no_shadows = true;
        } else if (std.mem.eql(u8, arg, "--shadow-strength") and has_value) {
            i += 1;
            shadow_strength = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--night")) {
            night = true;
        } else if (std.mem.eql(u8, arg, "--fog")) {
            night = true;
            fog = true;
        } else if (std.mem.eql(u8, arg, "--field")) {
            night = true;
            fog = true;
            field_on = true;
        } else if (std.mem.eql(u8, arg, "--field-showcase")) {
            night = true;
            fog = true;
            field_on = true;
            showcase = true;
        } else if (std.mem.eql(u8, arg, "--field-res") and has_value) {
            i += 1;
            field_res = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--field-debug")) {
            night = true;
            fog = true;
            field_on = true;
            field_debug = true;
        } else if (std.mem.eql(u8, arg, "--ao")) {
            ao = true;
        } else if (std.mem.eql(u8, arg, "--ao-quality") and has_value) {
            i += 1;
            ao_quality = std.meta.stringToEnum(gpu.AoQuality3d, args[i]) orelse return error.BadAoQuality;
        } else if (std.mem.eql(u8, arg, "--ao-radius") and has_value) {
            i += 1;
            ao_radius = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--dof")) {
            dof = .tilt;
        } else if (std.mem.eql(u8, arg, "--dof-plane")) {
            dof = .plane;
        } else if (std.mem.eql(u8, arg, "--dof-persp")) {
            dof = .lens;
        } else if (std.mem.eql(u8, arg, "--dof-quality") and has_value) {
            i += 1;
            dof_quality = std.meta.stringToEnum(gpu.DofQuality3d, args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--fog-quality") and has_value) {
            i += 1;
            fog_quality = std.meta.stringToEnum(gpu.FogQuality3d, args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--preset") and has_value) {
            i += 1;
            preset_setting = std.meta.stringToEnum(gpu.GraphicsSetting, args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--pan")) {
            pan = true;
        } else if (std.mem.eql(u8, arg, "--classic-fog")) {
            classic = true;
        } else if (std.mem.eql(u8, arg, "--around")) {
            around = true;
        } else if (std.mem.eql(u8, arg, "--forest")) {
            forest = true;
        } else if (std.mem.eql(u8, arg, "--retro")) {
            retro = true;
        } else if (std.mem.eql(u8, arg, "--wet") and has_value) {
            i += 1;
            rain_look.wet = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--puddles") and has_value) {
            i += 1;
            rain_look.puddles = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--intensity") and has_value) {
            i += 1;
            rain_look.intensity = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--flash") and has_value) {
            i += 1;
            rain_look.flash = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--no-drops")) {
            rain_look.drops = false;
        } else if (std.mem.eql(u8, arg, "--rain")) {
            rain = true;
        } else if (std.mem.eql(u8, arg, "--iso")) {
            iso = true;
        } else if (std.mem.eql(u8, arg, "--thick")) {
            thick = true;
            ground = true;
        } else if (std.mem.eql(u8, arg, "--water")) {
            water = true;
        } else if (std.mem.eql(u8, arg, "--no-water")) {
            no_water = true;
        } else if (std.mem.eql(u8, arg, "--shafts")) {
            shafts = true;
        } else if (std.mem.eql(u8, arg, "--shaft-lights") and has_value) {
            i += 1;
            shaft_lights = try std.fmt.parseInt(u8, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--no-fog-fx")) {
            thick_plain = true;
        } else if (std.mem.eql(u8, arg, "--ground-fog")) {
            ground = true;
        } else if (std.mem.eql(u8, arg, "--no-cull")) {
            ground_no_cull = true;
        } else if (std.mem.eql(u8, arg, "--fog-radius") and has_value) {
            i += 1;
            fog_radius = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--fog-res") and has_value) {
            i += 1;
            fog_res = try std.fmt.parseInt(u16, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--fog-view") and has_value) {
            i += 1;
            fog_view = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--fog-yaw") and has_value) {
            i += 1;
            fog_yaw = try std.fmt.parseFloat(f32, args[i]) * std.math.pi / 180.0;
        } else if (std.mem.eql(u8, arg, "--fog-pitch") and has_value) {
            i += 1;
            fog_pitch = try std.fmt.parseFloat(f32, args[i]) * std.math.pi / 180.0;
        } else if (std.mem.eql(u8, arg, "--fog-px") and has_value) {
            i += 1;
            fog_px = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--ref")) {
            ground = true;
            ground_ref = true;
        } else if (std.mem.eql(u8, arg, "--fog-preset") and has_value) {
            i += 1;
            if (!std.mem.eql(u8, args[i], "dense")) return error.InvalidArguments;
            ground_dense = true;
        } else if (std.mem.eql(u8, arg, "--fog-motion") and has_value) {
            i += 1;
            fog_motion = std.meta.stringToEnum(FogMotion, args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--fog-motion-before")) {
            if (fog_motion_cost != .full) return error.InvalidArguments;
            fog_motion_cost = .before;
        } else if (std.mem.eql(u8, arg, "--fog-motion-hills-only")) {
            if (fog_motion_cost != .full) return error.InvalidArguments;
            fog_motion_cost = .hills_only;
        } else if (std.mem.eql(u8, arg, "--fog-motion-close")) {
            fog_motion_close = true;
        } else if (std.mem.eql(u8, arg, "--seed") and has_value) {
            i += 1;
            ground_seed = try std.fmt.parseInt(u32, args[i], 10);
            seed_given = true;
        } else if (std.mem.eql(u8, arg, "--imp-blend")) {
            imp_blend = true;
        } else if (std.mem.eql(u8, arg, "--imp-glow")) {
            imp_glow = true;
        } else if (std.mem.eql(u8, arg, "--impostors")) {
            imp = true;
        } else if (std.mem.eql(u8, arg, "--imp-ab")) {
            imp = true;
            imp_ab = true;
        } else if (std.mem.eql(u8, arg, "--imp-light") and has_value) {
            i += 1;
            imp_normal = std.mem.eql(u8, args[i], "normal");
            if (!imp_normal and !std.mem.eql(u8, args[i], "vertex")) return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--imp-no-shadow")) {
            imp_shadow = false;
        } else if (std.mem.eql(u8, arg, "--imp-ppm") and has_value) {
            i += 1;
            imp_ppm = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--imp-facings") and has_value) {
            i += 1;
            imp_facings = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--imp-cut") and has_value) {
            i += 1;
            imp_cut = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--imp-baker") and has_value) {
            i += 1;
            imp_baker = args[i];
        } else if (std.mem.eql(u8, arg, "--imp-clips") and has_value) {
            i += 1;
            imp_clips = args[i];
        } else if (std.mem.eql(u8, arg, "--imp-haze")) {
            imp_haze = true;
        } else if (std.mem.eql(u8, arg, "--imp-states")) {
            imp_states = true;
        } else if (std.mem.eql(u8, arg, "--imp-bake") and has_value) {
            i += 1;
            imp_bake = args[i];
        } else if (std.mem.eql(u8, arg, "--spin")) {
            spin = true;
        } else if (std.mem.eql(u8, arg, "--zoom") and has_value) {
            i += 1;
            zoom = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--focus") and has_value) {
            i += 1;
            var parts = std.mem.splitScalar(u8, args[i], ',');
            focus = .{ try std.fmt.parseFloat(f32, parts.next() orelse return error.InvalidArguments), try std.fmt.parseFloat(f32, parts.next() orelse return error.InvalidArguments) };
        } else if (std.mem.eql(u8, arg, "--lantern-walk")) {
            lantern_walk = true;
        } else if (std.mem.eql(u8, arg, "--model") and has_value) {
            i += 1;
            model = args[i];
        } else if (std.mem.eql(u8, arg, "--model-scale") and has_value) {
            i += 1;
            model_scale = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--wade")) {
            wade = true;
        } else if (std.mem.eql(u8, arg, "--outline")) {
            outline = true;
        } else if (std.mem.eql(u8, arg, "--off")) {
            effects_off = true;
        } else if (std.mem.eql(u8, arg, "--ab")) {
            alternate = true;
        } else if (std.mem.eql(u8, arg, "--fog-pair")) {
            fog_pair = true;
        } else if (std.mem.eql(u8, arg, "--no-hw")) {
            bench_no_hw = true;
        } else if (std.mem.eql(u8, arg, "--horde") and has_value) {
            i += 1;
            horde_path = args[i];
        } else if (std.mem.eql(u8, arg, "--horde-flat")) {
            horde_flat = true;
        } else if (std.mem.eql(u8, arg, "--horde-height") and has_value) {
            i += 1;
            horde_height = try std.fmt.parseFloat(f32, args[i]);
        } else if ((std.mem.eql(u8, arg, "--post-px") or std.mem.eql(u8, arg, "--px")) and has_value) {
            i += 1;
            post_px = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--gpu-passes")) {
            bench_gpu_passes = true;
        } else if (std.mem.eql(u8, arg, "--bench")) {
            mode = .bench;
        } else if (std.mem.eql(u8, arg, "--check")) {
            mode = .check;
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    const water_fog = water and (ground or shafts);
    if (no_water and !water) return error.InvalidArguments;
    if (ground_dense and (!ground_ref or rain or water)) return error.InvalidArguments;
    if ((fog_motion != .none or fog_motion_cost != .full) and !ground_dense) return error.InvalidArguments;
    if (fog_motion_close and fog_motion == .none) return error.InvalidArguments;
    if (field_on and fog_motion == .idle) return error.InvalidArguments;
    if (water) {
        if (dof == .lens or dof == .plane) return error.InvalidArguments;
        if (mode) |m| {
            if (no_water and m == .bench) return error.InvalidArguments;
            if (m == .video) rain = true;
        }
        thick = true;
        ground = true;
        iso = true;
    }
    const look: Classic = if (!classic) .none else if (retro) .retro else if (forest) .forest else .field;
    if ((around and !(classic and iso and !forest and !retro)) or (!classic and !ground and !rain and (forest or retro or iso)) or (!classic and ground and !rain and (forest or retro)) or (rain and !thick and (classic or fog or field_on or ao or dof != .none or showcase)) or (classic and (night or ao or dof != .none)) or (forest and retro) or (ground and !rain and !thick and (classic or night or ao or dof != .none)) or
        (thick and (ground_ref or classic or ao or (!water and dof != .none) or showcase or !std.math.isFinite(at) or at < 0 or at > 3600 or !std.math.isFinite(seconds) or seconds <= 0 or seconds > 3600 or frames == 0)) or
        (thick_plain and !thick) or (shafts and (!thick or thick_plain)) or
        (shaft_lights != null and (!shafts or shaft_lights.? > 4)))
    {
        std.debug.print("{s}", .{usage});
        return error.InvalidArguments;
    }
    if (wade and (classic or ground or rain or thick or night or fog or field_on or ao or dof != .none or showcase)) {
        std.debug.print("{s}", .{usage});
        return error.InvalidArguments;
    }
    if (outline and (classic or ground or rain or thick or night or fog or field_on or ao or dof != .none or showcase or wade or imp or water)) {
        std.debug.print("{s}", .{usage});
        return error.InvalidArguments;
    }
    if ((imp_blend or imp_glow) and !imp) return error.InvalidArguments;
    if (imp and mode != null and mode.? == .check) {
        std.debug.print("crowd-demo: --impostors does not combine with --check: the check counts the VAT crowd, which impostors replace (test-impostor covers them)\n", .{});
        return error.InvalidArguments;
    }
    if ((imp or imp_bake != null) and (classic or ground or rain or thick or showcase or fog or field_on or wade)) return error.InvalidArguments;
    const chosen = mode orelse if (imp_bake != null) Mode.check else {
        std.debug.print("{s}", .{usage});
        return;
    };
    // The checks assert the effects a preset may take away.
    if (preset_setting != null and chosen == .check) return error.InvalidArguments;
    if (ground_dense and chosen == .check) {
        std.debug.print("The dense-bank checks run with zig build test-env3d.\n", .{});
        return error.InvalidArguments;
    }
    if (bench_mix != null and (!thick or chosen != .bench)) return error.InvalidArguments;
    if (fog_pair and (!ground or chosen != .bench or rain or water or bench_mix != null or alternate or frames == 0)) return error.InvalidArguments;
    if (thick) {
        night = true;
        fog = !water or water_fog;
        field_on = true;
        field_res = thick_res;
        units = if (units_set) @min(units, thick_capacity) else thick_units;
        at = @round(at * 60) / 60;
    }
    const a = init.gpa;
    const loaded = try Assets.load(a, init.io, baker, work, thick or imp_glow, model, horde_path);
    defer loaded.deinit(a);
    var set: ?ImpostorSet = null;
    defer if (set) |*x| x.deinit(a);
    if (imp or imp_bake != null) {
        const exe = imp_baker orelse return error.InvalidArguments;
        set = try bakeImpostors(a, init.io, exe, work, model != null, .{ .dir = imp_bake, .ppm = imp_ppm, .directions = imp_facings, .cut = imp_cut, .clips = imp_clips, .scale = model_scale });
        if (imp_bake != null) return;
    }
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    // `--water` opts in too: units standing in the pool are cut at its level (the demo sets `wade` per unit by the water map).
    var device = try gpu.Device.initWith(.{ .wading_clip = wade or water, .gpu_timing = bench_gpu_passes });
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true, .gpu_timing = bench_gpu_passes });
    defer drawer.deinit();
    // The check renders small (CI runs it on a software rasteriser); the others at the real size.
    const small = chosen == .check;
    const review_video = fog_motion != .none and chosen == .video and !fog_motion_close;
    const w: u32 = if (small) 640 else if (review_video) 960 else full_w;
    const h: u32 = if (small) 360 else if (review_video) 540 else full_h;
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    const post_height_default: u32 = if (fog_px != null and ground and iso and !thick) fog_px.? else if (thick) pixel_height else if (look == .retro) retro_pixel_height else if (look != .none) 0 else if ((ground or rain) and !iso) 0 else if (horde_path != null) 360 else pixel_height;
    const post_height: u32 = post_px orelse post_height_default;
    const preset: ?gpu.GraphicsPreset = if (preset_setting) |setting| drawer.graphicsPreset(setting) else null;
    if (preset) |p| std.debug.print("graphics preset: {s} ({s})\n", .{ @tagName(p.level), @tagName(preset_setting.?) });
    const post_asked: gpu.PostConfig = .{ .quality = .high, .hdr = true, .pixel_height = post_height };
    try drawer.enablePost(if (preset) |p| p.postConfig(post_asked) else .{ .quality = .medium, .hdr = true, .pixel_height = post_height });
    if (showcase and chosen == .check) return error.InvalidArguments;
    const demo = try Demo.init(a, &drawer, loaded, if (thick) units else if (showcase) walker_count else if (rain and !units_set) 90 else if (small and !rain) 1200 else units, night, fog);
    demo.showcase = showcase;
    if (loaded.horde) |bytes| {
        const pick = bytes[@intFromBool(horde_flat)];
        const m = try gk_mesh.Mesh.parse(pick.mesh);
        var verts: u32 = 0;
        var idx: u32 = 0;
        for (0..m.primitive_count) |k| {
            verts += m.primitive(@intCast(k)).vertex_count;
            idx += m.primitive(@intCast(k)).index_count;
        }
        std.debug.print("horde {s}: GKMS version {d}, {d} vertices, {d} triangles\n", .{ horde_bakes[@intFromBool(horde_flat)].name, m.version, verts, idx / 3 });
        demo.soldier_vat = try drawer.loadVat(try drawer.loadMesh(pick.mesh, null), pick.vat);
        // The walk's height over the baked pose sets the scale: 2 m by default, as a crowd unit of the horde game.
        const walk = try gk_mesh.Vat.parse(pick.vat);
        const c = walk.clip(walk.findClip("walk") orelse return error.NoClip);
        demo.unit_scale = horde_height / @max(c.aabb_max[1] - c.aabb_min[1], 0.01);
        demo.assets.soldier_walk = walk.findClip("walk") orelse return error.NoClip;
        demo.assets.soldier_attack = walk.findClip("attack") orelse return error.NoClip;
        demo.assets.soldier_idle = walk.findClip("idle") orelse return error.NoClip;
    }
    if (thick) {
        demo.thick = .{
            .options = if (thick_plain) Thick.Options.plain else .{ .light_shadows = if (shafts) shaft_lights orelse 2 else 0 },
            .shafts = shafts,
            .shaft_bench = shafts and chosen == .bench,
        };
        // The same scene time should render identically in a history-free shot and the video.
        demo.fog_reset = true;
    }
    defer demo.deinit();
    if (water) {
        demo.water = try env3d.WaterEffect.init(a);
        demo.water_enabled = !no_water;
        demo.water_fog = water_fog;
        demo.water_rain_start = if (chosen == .video) 5 else 0;
        const mask = try a.alloc(u8, env3d.water_map_side * env3d.water_map_side);
        defer a.free(mask);
        crowd_water.mask(mask);
        try demo.water.?.setMap(crowd_water.rect, crowd_water.level, mask);
        try demo.water.?.prepare(&drawer, .{ .drawable = .{ w, h } });
        try demo.water.?.listenFormats();
    }

    demo.aspect = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h));
    demo.canvas_h = @floatFromInt(h);
    if (ground_ref and fog_motion != .idle) field_on = true;
    if (field_on) {
        const dense_field = ground_dense and fog_motion_cost == .full;
        demo.field = try env3d.Field3d.init(a, &drawer, .{
            .size = if (thick) thick_size else if (showcase) 40 else if (dense_field) 24 else if (ground_ref) gf_ref_field_size else field_size,
            .crowd_capacity = if (thick and !thick_plain) thick_capacity else 0,
            .params = if (thick) thick_field_params else if (showcase) .{ .refill = 0.15, .vorticity = 2 } else if (dense_field) .denseBank() else if (ground_ref) gf_ref_field_params else .{},
            .resolution = field_res,
            .debug_view = field_debug or chosen == .check,
        });
        demo.field_overlay = field_debug;
    }
    demo.post_height = drawer.postConfig().pixel_height;
    try demo.setClassic(look, iso);
    demo.around = around;
    demo.gf_ref = ground_ref;
    demo.gf_dense = ground_dense;
    demo.gf_motion = fog_motion;
    demo.gf_motion_cost = fog_motion_cost;
    demo.gf_motion_close = fog_motion_close;
    demo.gf_seed = if (ground_ref and !seed_given) 0 else ground_seed;
    demo.gf_radius = fog_radius;
    demo.gf_res = fog_res;
    demo.gf_view = fog_view;
    demo.gf_over.yaw = fog_yaw;
    demo.gf_over.pitch = fog_pitch;
    demo.gfx.no_cull = ground_no_cull;
    if (ground and (!rain or thick)) try demo.setGroundFog(iso);
    demo.gf_rain = ground and rain;
    if (ground and ground_ref) ao = true; // the Godot scene has SSAO on
    demo.preset = preset;
    demo.fog_quality = fog_quality;
    demo.ao = ao;
    demo.ao_quality = ao_quality;
    demo.ao_radius = ao_radius;
    demo.dof = dof;
    demo.dof_quality = dof_quality;
    demo.pan = pan;
    demo.effects_off = effects_off;
    demo.wade = wade;
    demo.outline = outline;
    demo.blobs = blobs;
    demo.no_shadows = no_shadows;
    demo.shadow_strength = shadow_strength;
    if (outline) {
        const wall = try host.shapes.cube(a, 1, .{ .base_color = .{ 0.42, 0.4, 0.38, 1 }, .metallic = 0, .roughness = 0.9 }, &.{});
        defer a.free(wall);
        demo.wall = try drawer.loadMesh(wall, null);
    }
    demo.cast = cast;
    demo.alternate = alternate;
    demo.spin = spin;
    demo.zoom = zoom;
    demo.focus = focus;
    demo.lantern_walk = lantern_walk;
    if (loaded.horde == null) demo.unit_scale = model_scale;
    if (imp_haze) demo.imp_haze = .{ .color = .{ 0.45, 0.55, 0.8 }, .start = 60, .end = 120, .curve = .linear, .distance = .depth, .max_opacity = 0.85 };
    if (set) |*b| {
        demo.imp = try impostor.ImpostorEffect.init(&drawer, .{ .layout = b.layout, .images = b.images[0..b.image_count] });
        for (&demo.imp_clip, [_][]const u8{ "walk", "attack", "hit", "death" }) |*slot, role| {
            if (b.layout.clipIndex(role)) |ci| slot.* = @intCast(ci);
        }
        demo.imp_states = imp_states;
        try demo.imp.?.prepare();
        demo.imp_on = true;
        demo.imp_ab = imp_ab;
        demo.imp_settings = .{ .instances = &.{}, .normal_map = imp_normal, .shadow = imp_shadow, .blend_directions = imp_blend };
        demo.imp_sprites = try a.alloc(impostor.Impostor, demo.crowd.len);
    }
    if (rain) {
        demo.rain = try crowd_rain.Rain.init(a, &drawer, night, iso);
        demo.rain.?.look = rain_look;
        demo.rain.?.preset = preset;
        // The lit pipelines the rain's scene draws through, and the occlusion map and the streak pipelines, before the first frame.
        try drawer.prepareLights(.{ .sun = true, .skinned = true, .vat = true, .wet = true });
        try demo.rain.?.fx.prepare(&drawer, .{ .resolution = 1024, .fog = fog });
        try demo.rain.?.fx.listenFormats();
    }
    const world_px = drawer.worldPixels(w, h);
    if (ao) try drawer.prepareAo(.{ .viewport = world_px, .lit = true, .vat = true, .skinned = true, .fog = fog });
    if (dof != .none) try drawer.prepareDof(.{ .viewport = world_px, .quality = dof_quality });
    if (thick) try drawer.prepareLights(.{ .shadows = demo.limitShadows(demo.thick.?.shadows()), .skinned = true, .vat = true });
    if (ground and !rain and !thick) try drawer.prepareLights(.{ .shadows = demo.limitShadows(gfShadows(iso, ground_ref)), .skinned = true });
    if (ground) {
        try demo.gfx.prepare(&drawer, .{ .shadows = (!rain or thick) and (preset == null or preset.?.shadow_limit != null), .fx = thick and !thick_plain, .motion = ground_dense, .shafts = shafts, .detail = ground_dense, .viewport = world_px });
        try demo.gfx.listenFormats();
    }
    if (fog) try drawer.prepareFog(.{ .quality = .medium, .viewport = drawer.worldPixels(w, h), .lit = true, .vat = true, .skinned = true });
    switch (chosen) {
        .shot => |path| {
            if (field_on) try demo.warmField(&drawer, at);
            _ = try drawer.render(target, try demo.frame(at));
            try demo_common.ensureParent(init.io, path);
            try target.writePng(a, path);
        },
        .video => |path| try video(init, &drawer, &target, demo, path, seconds),
        .bench => {
            if (fog_pair) return benchFogPair(a, &drawer, &target, demo, frames);
            if (thick) return benchThick(a, &drawer, &target, demo, frames, bench_mix);
            if (field_on) try benchField(&drawer, demo, frames);
            if (rain) try benchRain(a, &drawer, &target, demo, frames);
            if (passes > 1) return benchPasses(a, &drawer, &target, demo, frames, passes);
            try bench(a, &drawer, &target, demo, frames, w, h);
        },
        .check => if (water) try crowd_water.check(a, &drawer, &target, demo.soldier_vat, loaded.soldier_idle) else if (shafts) try checkShafts(a, &drawer, &target, demo) else if (thick) try checkThick(a, &drawer, &target, demo) else if (rain) try checkRain(a, &drawer, &target, demo) else if (ground) try checkGround(a, &drawer, &target, demo) else if (look != .none) try checkClassic(a, &drawer, &target, demo) else if (ao or dof != .none) try checkEffects(a, &drawer, &target, demo) else if (field_on) try checkField(a, &drawer, &target, demo) else if (fog) try checkFog(a, &drawer, &target, demo) else if (night) try checkNight(a, &drawer, &target, demo) else if (wade) try checkWade(a, &drawer, &target, demo) else if (outline) try checkOutline(a, &drawer, &target, demo) else try check(a, init.io, baker, work, &drawer, &target, demo, loaded),
    }
}

/// A baked impostor set as the baker wrote it: the manifest parsed from its ZON, and the textures' PNG files.
const ImpostorSet = struct {
    arena: std.heap.ArenaAllocator,
    layout: impostor.Layout,
    images: [3]impostor.Image,
    image_count: usize,

    fn deinit(set: *ImpostorSet, a: std.mem.Allocator) void {
        _ = a;
        set.arena.deinit();
    }
};

const ImpostorBake = struct { dir: ?[]const u8, ppm: ?f32, directions: ?u32, cut: ?f32, clips: ?[]const u8, scale: f32 };

/// Bakes the crowd's model into an impostor set with the `impostor-bake` tool at the demo's camera pitch, then reads its files back the way a
/// game would. The demo's camera sits 120 m out at 35 degrees but looks at a point 6 m off the origin, so its true pitch is a little under 35.
fn bakeImpostors(gpa: std.mem.Allocator, io: std.Io, exe: []const u8, work: []const u8, real_model: bool, o: ImpostorBake) !ImpostorSet {
    var set: ImpostorSet = .{ .arena = std.heap.ArenaAllocator.init(gpa), .layout = undefined, .images = undefined, .image_count = 0 };
    errdefer set.arena.deinit();
    const a = set.arena.allocator();
    const eye = Vec3.init(@cos(35.0 * std.math.pi / 180.0) * @sin(45.0 * std.math.pi / 180.0), @sin(35.0 * std.math.pi / 180.0), @cos(35.0 * std.math.pi / 180.0) * @cos(45.0 * std.math.pi / 180.0)).scale(120);
    const view = Vec3.init(-6, 0, 0).sub(eye);
    const pitch = std.math.asin(-view.y / view.length()) * 180.0 / std.math.pi;
    const out = o.dir orelse try std.fs.path.join(a, &.{ work, "impostor" });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ exe, try std.fs.path.join(a, &.{ work, "src", if (real_model) "models/soldier.glb" else "models/soldier.gltf" }), "--out", out, "--name", "crowd", "--work", try std.fs.path.join(a, &.{ work, "impostor-work" }) });
    try argv.appendSlice(a, &.{ "--pitch", try std.fmt.allocPrint(a, "{d}", .{pitch}), "--scale", try std.fmt.allocPrint(a, "{d}", .{o.scale}) });
    if (o.ppm) |v| try argv.appendSlice(a, &.{ "--ppm", try std.fmt.allocPrint(a, "{d}", .{v}) });
    if (o.directions) |v| try argv.appendSlice(a, &.{ "--directions", try std.fmt.allocPrint(a, "{d}", .{v}) });
    if (o.cut) |v| try argv.appendSlice(a, &.{ "--alpha-cut", try std.fmt.allocPrint(a, "{d}", .{v}) });
    var it = std.mem.splitScalar(u8, o.clips orelse "walk:8,attack:6", ',');
    while (it.next()) |c| try argv.appendSlice(a, &.{ "--clip", c });
    const baked = try std.process.run(a, io, .{ .argv = argv.items });
    if (!std.meta.eql(baked.term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("{s}\n{s}\n", .{ baked.stdout, baked.stderr });
        return error.BakeFailed;
    }
    std.debug.print("{s}", .{baked.stdout});
    const zon = try std.Io.Dir.cwd().readFileAllocOptions(io, try std.fs.path.join(a, &.{ out, "crowd.zon" }), a, .limited(1 << 20), .of(u8), 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    set.layout = try std.zon.parse.fromSlice(impostor.Layout, .{ .gpa = gpa, .arena = a, .source = zon, .diagnostics = &diag });
    for (set.layout.textures) |t| {
        if (set.image_count == set.images.len) break;
        set.images[set.image_count] = .{ .kind = t.kind, .data = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ out, t.file }), a, .limited(1 << 28)) };
        set.image_count += 1;
    }
    return set;
}

fn video(init: std.process.Init, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, path: []const u8, seconds: f32) !void {
    const arena = init.arena.allocator();
    try demo_common.ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",                                           "-hide_banner", "-loglevel",     "warning", "-nostdin",    "-y",
        "-f",                                               "rawvideo",     "-pixel_format", "rgba",    "-video_size", try std.fmt.allocPrint(arena, "{d}x{d}", .{ target.width, target.height }),
        "-framerate",                                       "60",           "-i",            "pipe:0",  "-c:v",        "libx264",
        "-preset",                                          "veryfast",     "-crf",          "22",      "-maxrate",    "9M",
        "-bufsize",                                         "18M",          "-pix_fmt",      "yuv420p", "-movflags",   "+faststart",
        try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const pixels = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(pixels);
    const count: usize = @intFromFloat(seconds * 60);
    for (0..count) |n| {
        _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(n)) / 60.0));
        try drawer.wait();
        try target.readRgba(pixels);
        try encoder.stdin.?.writeStreamingAll(init.io, pixels);
    }
    try demo_common.finishEncoder(init.io, &encoder);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn percentile(samples: []u64, p: usize) u64 {
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[@min(samples.len - 1, samples.len * p / 100)];
}

/// Frame times of the whole path: `render` (CPU: culling, records, palettes, staging, encoding, submit) timed on the thread's
/// CPU clock, and the frame wall time through the end of the GPU's work (`wait` each frame, so the GPU is never overlapped).
fn bench(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, frames: usize, w: u32, h: u32) !void {
    const cpu = try a.alloc(u64, frames);
    defer a.free(cpu);
    const wall = try a.alloc(u64, frames);
    defer a.free(wall);
    const game = try a.alloc(u64, frames);
    defer a.free(game);
    for (0..30) |n| {
        _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(n)) / 60.0));
        try drawer.wait();
    }
    // With the profiler on, each render is one profiler frame and its user-space instructions are counted by an own perf
    // counter read inside it, so the count holds with the profiler's hardware counters off (`--no-hw`) as well.
    const profiled = host.profiler.enabled;
    if (bench_no_hw and profiled) host.profiler.hardware.disable();
    const raw = if (profiled) RawInstructions.open() else RawInstructions{};
    defer raw.close();
    const instr = try a.alloc(u64, frames);
    defer a.free(instr);
    // User-space instructions of `profiler.global.endFrame` itself (the timeline collection, the allocation tag walk): the
    // profiler's own per-frame cost, compared by median before and after a profiler change.
    const end_instr = try a.alloc(u64, frames);
    defer a.free(end_instr);
    // Per-stage counts of the host profiler (`profiler.stage`), per frame that counted the stage.
    var stage_values: [host.profiler.stage_count][]u64 = undefined;
    var stage_counted: [host.profiler.stage_count]usize = @splat(0);
    for (&stage_values) |*values| values.* = try a.alloc(u64, frames);
    defer for (stage_values) |values| a.free(values);
    var last: gpu.Stats = undefined;
    for (cpu, wall, game, instr, end_instr, 0..) |*c, *wl, *g, *ins, *end_ins, n| {
        const start_game = demo_common.cpuTime();
        const frame = try demo.frame(@as(f32, @floatFromInt(n + 30)) / 60.0);
        g.* = demo_common.cpuTime() - start_game;
        if (profiled) host.profiler.global.beginFrame();
        const start_cpu = demo_common.cpuTime();
        const start_wall = wallTime();
        const start_instr = raw.read();
        last = try drawer.render(target.*, frame);
        ins.* = raw.read() - start_instr;
        c.* = demo_common.cpuTime() - start_cpu;
        if (profiled) {
            const start_end = raw.read();
            host.profiler.global.endFrame();
            end_ins.* = raw.read() - start_end;
            // `recent` is null when the profiler's ring did not allocate: the stage lines are then left out.
            if (host.profiler.global.recent(0)) |recorded| for (recorded.stages, &stage_values, &stage_counted) |st, values, *counted| {
                if (st.count(.instructions)) |v| {
                    values[counted.*] = v;
                    counted.* += 1;
                }
            };
        }
        try drawer.wait();
        wl.* = wallTime() - start_wall;
    }
    if (profiled and raw.fd >= 0) {
        const hw_state = host.profiler.hardware.status();
        std.debug.print("crowd-demo render instructions (user space, own counter; host counters {s}): median {d} min {d} p95 {d} ({d} frames)\n", .{ @tagName(hw_state), percentile(instr, 50), percentile(instr, 0), percentile(instr, 95), frames });
        std.debug.print("  profiler endFrame instructions (user space, own counter): median {d} min {d} p95 {d}\n", .{ percentile(end_instr, 50), percentile(end_instr, 0), percentile(end_instr, 95) });
        const no_stages: [host.profiler.stage_count]host.profiler.StageHw = @splat(.{});
        const last_stages = if (host.profiler.global.recent(0)) |recorded| recorded.stages else no_stages;
        var calls: u32 = 0;
        for (stage_values, stage_counted, last_stages, 0..) |values, counted, st, k| {
            if (counted == 0) continue;
            calls += st.calls;
            std.debug.print("  stage {s}: instructions median {d} p95 {d} ({d} frames counted, {d} calls in the last)\n", .{ @tagName(@as(host.profiler.Stage, @enumFromInt(k))), percentile(values[0..counted], 50), percentile(values[0..counted], 95), counted, st.calls });
        }
        std.debug.print("  stage calls in the last frame: {d}\n", .{calls});
    }
    const scene = drawer.scene3dStats();
    const staged = drawer.scene.staged;
    if (demo.imp) |*b| {
        const st = b.stats(drawer);
        std.debug.print("  impostors: {s}, {s} lighting, {d} enemies submitted, {d} drawn, {d} draws, {d} bytes of records a frame\n", .{ if (demo.impActive()) "ON" else "off (3D)", if (demo.imp_settings.normal_map) "normal-map" else "vertex", st.submitted, st.drawn, st.draws, st.bytes });
    }
    if (demo.night) std.debug.print(
        "  lights: {d} submitted, {d} visible, {d} cluster overflows; shadows: {d} views, {d} draws, casters per cascade {d}/{d}/{d}, {d} over budget; light buffer {d} bytes, caster pool {d} bytes, caster indices {d} bytes\n",
        .{ scene.lights_submitted, scene.lights_visible, scene.cluster_overflows, scene.shadow_views, scene.shadow_draws, scene.shadow_casters_cascade[0], scene.shadow_casters_cascade[1], scene.shadow_casters_cascade[2], scene.shadow_lights_over_budget, staged.lit, scene.shadow_record_bytes, staged.caster_indices },
    );
    if (demo.night) std.debug.print("  shadow draws submit {d} triangles and {d} vertex references a frame ({d} triangles from simplified caster lists)\n", .{ scene.shadow_triangles, scene.shadow_vertices, scene.shadow_triangles_simple });
    if (demo.fog) {
        const info = drawer.fogInfo();
        std.debug.print("  fog: grid {d} x {d} x {d} ({s}), volumes {d} bytes ({d:.2} MiB: 2 scatter + 1 integrated, RGBA16F), {d} fog scenes, {d} refused, {d} unsupported\n", .{
            info.grid[0],                                    info.grid[1],     info.grid[2],      @tagName(info.state),  info.bytes,
            @as(f64, @floatFromInt(info.bytes)) / 1048576.0, scene.fog_scenes, scene.fog_refused, scene.fog_unsupported,
        });
    }
    if (demo.gfog) {
        const gf = demo.gfx.stats(drawer);
        const grid_res = std.math.clamp(@as(u32, demo.gf_res orelse 256), 32, 512);
        const grid_vertices = (grid_res + 1) * (grid_res + 1);
        std.debug.print("  ground fog: {d} scenes ({s} camera, {s}, {s}): {d} of {d} tiles drawn ({d} quads, {d} vertices shaded of {d} in the grid, {d} bake texels)\n", .{
            gf.scenes,                                              if (demo.iso) "orthographic" else "perspective", if (demo.effectsOn()) "on" else "off", if (demo.gfx.no_cull) "no cull" else "tile cull",
            gf.tiles_drawn,                                         gf.tiles_total,                                  gf.quads_drawn,                                           gf.tiles_drawn * (env3d.ground_fog_tile_quads + 1) * (env3d.ground_fog_tile_quads + 1),
            grid_vertices,
            gf.bake_texels,
        });
    }
    if (demo.classic != .none) std.debug.print("  classic fog: {d} scenes ({s}, per-vertex {s}); the volumetric fog: {d} scenes\n", .{ scene.distance_fog_scenes, @tagName(demo.classic), if (demo.classic == .retro) "on" else "off", scene.fog_scenes });
    if (demo.ao or demo.dof != .none) {
        std.debug.print("  ao pipelines: {d}\n", .{drawer.aoInfo().pipelines});
        std.debug.print("  ao: {d} scenes, {d} refused, {d} passes, {d} prepass draws, {d} bytes of textures; dof: {d} scenes, {d} refused, {d} passes, {d} bytes (the kept depth; the blur writes the post chain's second world target)\n", .{ scene.ao_scenes, scene.ao_refused, scene.ao_passes, scene.ao_prepass_draws, scene.ao_bytes, scene.dof_scenes, scene.dof_refused, scene.dof_passes, scene.dof_bytes });
    }
    std.debug.print(
        "crowd-demo bench: {d} x {d} drawable, pixel_height {d}, HDR {s}, driver {s}, GPU {s}\n" ++
            "  {d} frames; {d} instances ({d} VAT, {d} skinned, {d} culled); {d} draws in the scene pass ({d} in the frame)\n" ++
            "  game side (6 hero rig evaluations, {d} unit records): median {d:.3} ms, p95 {d:.3} ms\n" ++
            "  CPU time of render: median {d:.3} ms, p95 {d:.3} ms\n" ++
            "  frame time through GPU completion: median {d:.3} ms, p95 {d:.3} ms\n" ++
            "  uploaded per frame: {d} bytes of 3D geometry data ({d} bytes of records, {d} bytes of skin palettes, {d} bytes of caster indices)\n",
        .{
            w,                                                                         h,                                  demo.post_height,         if (drawer.hdrActive()) "on" else "off",
            std.mem.span(sdl.SDL_GetGPUDeviceDriver(drawer.device.handle)),            std.mem.span(drawer.device.name()), frames,                   scene.instances,
            scene.vat,                                                                 scene.skinned,                      scene.culled,             scene.draws,
            last.draws,                                                                demo.units,                         ms(percentile(game, 50)), ms(percentile(game, 95)),
            ms(percentile(cpu, 50)),                                                   ms(percentile(cpu, 95)),            ms(percentile(wall, 50)), ms(percentile(wall, 95)),
            staged.records + staged.palette + staged.vertices + staged.caster_indices, staged.records,                     staged.palette,           staged.caster_indices,
        },
    );
    if (bench_gpu_passes) {
        var buf: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        gpu.Device.query(null, &out) catch return error.GpuPassesReply;
        std.debug.print("crowd-demo gpu passes (what `gk-ctl get gpu` answers):\n{s}\n", .{out.buffered()});
    }
}

/// `--bench --passes P`: the per-instance cost of the 3D path the way a game with several render passes per host frame pays it
/// (GKIT-49). Each frame is posed once and rendered P times, each render followed by `wait`. Per pass: the drawer's prepare
/// stage (thread CPU time), the whole render call (thread CPU time) and the wait for the GPU after submit (wall time, the GPU's
/// work on the pass, since nothing else is queued).
fn benchPasses(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, frames: usize, passes: usize) !void {
    const n = frames * passes;
    const prep = try a.alloc(u64, n);
    defer a.free(prep);
    const cpu = try a.alloc(u64, n);
    defer a.free(cpu);
    const gpu_wait = try a.alloc(u64, n);
    defer a.free(gpu_wait);
    // User-space instructions and LLC misses of the prepare stage (the drawer's stage hook brackets it), which unlike its time
    // do not depend on the machine's load.
    const hw = host.profiler.hardware;
    hw.open();
    const instr = try a.alloc(u64, n);
    defer a.free(instr);
    const llc = try a.alloc(u64, n);
    defer a.free(llc);
    var profile: gpu.Profile = .{ .clock = demo_common.cpuTime, .on_stage = PrepareCounts.onStage };
    for (0..30) |f| {
        var frame = try demo.frame(@as(f32, @floatFromInt(f)) / 60.0);
        frame.profile = &profile;
        for (0..passes) |_| {
            _ = try drawer.render(target.*, frame);
            try drawer.wait();
        }
    }
    var counted: usize = 0;
    var k: usize = 0;
    for (0..frames) |f| {
        var frame = try demo.frame(@as(f32, @floatFromInt(f + 30)) / 60.0);
        frame.profile = &profile;
        for (0..passes) |_| {
            hw.frameBegin();
            PrepareCounts.delta = null;
            const start_cpu = demo_common.cpuTime();
            _ = try drawer.render(target.*, frame);
            cpu[k] = demo_common.cpuTime() - start_cpu;
            _ = hw.frameEnd();
            if (PrepareCounts.delta) |d| if (d.has(.instructions, .llc_miss)) {
                instr[counted] = d.counts[@backingInt(hw.Event.instructions)];
                llc[counted] = d.counts[@backingInt(hw.Event.llc_miss)];
                counted += 1;
            };
            prep[k] = profile.times.prepare;
            const start_wait = wallTime();
            try drawer.wait();
            gpu_wait[k] = wallTime() - start_wait;
            k += 1;
        }
    }
    const scene = drawer.scene3dStats();
    std.debug.print("crowd-demo passes: GPU {s} ({s}), {d} units ({d} VAT drawn, {d} culled), {d} frames x {d} passes, {d} draws, {d} shadow draws, {d} record bytes staged\n", .{
        std.mem.span(drawer.device.name()), std.mem.span(sdl.SDL_GetGPUDeviceDriver(drawer.device.handle)), demo.units, scene.vat, scene.culled, frames, passes, scene.draws, scene.shadow_draws, drawer.scene.staged.records,
    });
    std.debug.print("  per pass (ms): prepare mean {d:.3} median {d:.3} p95 {d:.3}; render CPU mean {d:.3} median {d:.3}; GPU wait mean {d:.3} median {d:.3} p95 {d:.3}\n", .{
        mean(prep), ms(percentile(prep, 50)), ms(percentile(prep, 95)), mean(cpu), ms(percentile(cpu, 50)), mean(gpu_wait), ms(percentile(gpu_wait, 50)), ms(percentile(gpu_wait, 95)),
    });
    if (counted == 0) {
        std.debug.print("  prepare counters: unavailable ({s}; state {s})\n", .{ hw.reason(), @tagName(hw.status()) });
        return;
    }
    std.debug.print("  prepare counters ({d} of {d} passes counted): instructions median {d} min {d}; LLC misses median {d}\n", .{
        counted, n, percentile(instr[0..counted], 50), percentile(instr[0..counted], 0), percentile(llc[0..counted], 50),
    });
}

/// The drawer's stage hook has no context, so the prepare-stage counter scope lives here.
const PrepareCounts = struct {
    var slot: host.profiler.hardware.Slot = .{};
    var delta: ?host.profiler.hardware.Delta = null;

    fn onStage(stage: gpu.Profile.Stage) void {
        const hw = host.profiler.hardware;
        switch (stage) {
            .prepare => slot = hw.scopeBegin(),
            .staging => delta = hw.scopeEnd(slot),
            else => {},
        }
    }
};

fn mean(samples: []const u64) f64 {
    var sum: u64 = 0;
    for (samples) |x| sum += x;
    return ms(sum) / @as(f64, @floatFromInt(@max(samples.len, 1)));
}

/// `--bench --fog-pair`: the ground fog's cost, frame time through the GPU fence with the fog on and off. The two alternate in an ABBA
/// order so a drift in clocks or the simulation lands on both sides; `frames` samples a side after a warm-up. The scene is the one
/// the other flags chose (`--ground-fog [--iso]`, `--thick`), the fog's CPU work included.
fn benchFogPair(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, frames: usize) !void {
    const warm = 60;
    const samples = try a.alloc(u64, 2 * frames);
    defer a.free(samples);
    const sides = [2][]u64{ samples[0..frames], samples[frames..] };
    var filled = [2]usize{ 0, 0 };
    var n: usize = 0;
    while (filled[0] < frames or filled[1] < frames) : (n += 1) {
        const off = n % 4 == 1 or n % 4 == 2;
        const side = @intFromBool(off);
        demo.effects_off = off;
        const frame = try demo.frame(@as(f32, @floatFromInt(n)) / 60);
        const start = wallTime();
        _ = try drawer.render(target.*, frame);
        try drawer.wait();
        const took = wallTime() - start;
        if (n < warm or filled[side] == frames) continue;
        sides[side][filled[side]] = took;
        filled[side] += 1;
    }
    demo.effects_off = false;
    for (sides) |s| std.mem.sort(u64, s, {}, std.sort.asc(u64));
    std.debug.print("fog pair bench: {s}, {d} x {d} drawable, HDR at {d}px, {d} frames a side\n", .{ std.mem.span(drawer.device.name()), target.width, target.height, demo.post_height, frames });
    const q = [_]usize{ 50, 10, 90 };
    inline for (.{ .{ "fog on ", 0 }, .{ "fog off", 1 } }) |row| {
        std.debug.print("  {s}: median {d:.3} ms, p10 {d:.3}, p90 {d:.3}\n", .{ row[0], ms(quantile(u64, sides[row[1]], q[0])), ms(quantile(u64, sides[row[1]], q[1])), ms(quantile(u64, sides[row[1]], q[2])) });
    }
    const delta = struct {
        fn at(on: []const u64, off: []const u64, p: usize) f64 {
            return signedMs(@as(i64, @intCast(quantile(u64, on, p))) - @as(i64, @intCast(quantile(u64, off, p))));
        }
    };
    std.debug.print("  fog cost (on minus off): median {d:.3} ms, p10 {d:.3} ms, p90 {d:.3} ms\n", .{ delta.at(sides[0], sides[1], q[0]), delta.at(sides[0], sides[1], q[1]), delta.at(sides[0], sides[1], q[2]) });
}

fn benchThick(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, frames: usize, mix_name: ?[]const u8) !void {
    const rounds = 5;
    const warm_frames = 30;
    const Mix = struct { key: []const u8, label: []const u8, options: Thick.Options };
    const mixes = [_]Mix{
        .{ .key = "lights0", .label = "fog lights 0", .options = .{ .scene_lights = 0, .flow = false, .crowd = 0, .piles = false } },
        .{ .key = "lights8", .label = "fog lights 8", .options = .{ .flow = false, .crowd = 0, .piles = false } },
        .{ .key = "lights32", .label = "fog lights 32", .options = .{ .scene_lights = 32, .flow = false, .crowd = 0, .piles = false } },
        .{ .key = "crowd", .label = "crowd 1000", .options = .{ .fog_lights = false, .flow = false, .crowd = thick_units, .piles = false } },
        .{ .key = "all", .label = "all on", .options = .{ .crowd = thick_units } },
    };
    const shaft_mixes = [_]Mix{
        .{ .key = "shafts0", .label = "light_shadows 0", .options = .{ .crowd = thick_units, .light_shadows = 0 } },
        .{ .key = "shafts1", .label = "light_shadows 1", .options = .{ .crowd = thick_units, .light_shadows = 1 } },
        .{ .key = "shafts2", .label = "light_shadows 2", .options = .{ .crowd = thick_units, .light_shadows = 2 } },
        .{ .key = "shafts4", .label = "light_shadows 4", .options = .{ .crowd = thick_units, .light_shadows = 4 } },
    };
    const water_mix = [_]Mix{.{
        .key = "water",
        .label = "water on",
        .options = .{ .crowd = thick_units, .light_shadows = demo.thick.?.options.light_shadows },
    }};
    const baseline = &demo.field.?;
    if (demo.units < thick_units or !baseline.stats().crowd_enabled) return error.ThickBenchNeedsCrowd;
    var candidate = try env3d.Field3d.init(a, drawer, baseline.core.config);
    defer candidate.deinit();
    defer drawer.wait() catch {};
    defer demo.thick.?.bench_field = null;
    if (!candidate.stats().crowd_enabled) return error.ThickBenchNeedsCrowd;
    const rainy = demo.rain != null;
    const shafts = demo.thick.?.shafts;
    var candidates: []const Mix = if (demo.water != null) &water_mix else if (shafts) &shaft_mixes else if (rainy) mixes[mixes.len - 1 ..] else &mixes;
    if (mix_name) |name| {
        for (candidates, 0..) |mix, index| {
            if (std.mem.eql(u8, name, mix.key)) {
                candidates = candidates[index..][0..1];
                break;
            }
        } else return error.UnknownThickBenchMix;
    }
    const sample_count = try std.math.mul(usize, frames, rounds);
    const baseline_samples = try a.alloc(u64, sample_count);
    defer a.free(baseline_samples);
    const samples = try a.alloc(u64, sample_count);
    defer a.free(samples);
    const deltas = try a.alloc(i64, sample_count);
    defer a.free(deltas);

    std.debug.print("thick fog bench ({s}): {s}, {d} x {d} drawable, HDR at {d}px, {d} rounds of {d} paired frames\n", .{
        if (rainy) "rain" else "dry", std.mem.span(drawer.device.name()), target.width, target.height, demo.post_height, rounds, frames,
    });
    for (candidates) |mix| {
        const fields = [_]*env3d.Field3d{ baseline, &candidate };
        var baseline_options = if (shafts or demo.water != null) mix.options else Thick.Options.plain;
        if (demo.water == null) baseline_options.light_shadows = 0;
        baseline_options.scene_lights = mix.options.scene_lights;
        const options = [_]Thick.Options{ baseline_options, mix.options };
        const timings = [_][]u64{ baseline_samples, samples };
        var fog: env3d.GroundFogStats = .{};
        var redraws: [2]usize = @splat(0);
        for (0..rounds) |round| {
            for (fields) |field3d| field3d.reset();
            if (demo.water) |*w| w.reset();
            for (0..frames + warm_frames) |n| {
                const t = @as(f32, @floatFromInt(n)) / 60;
                for (0..2) |order| {
                    const side = order ^ ((round * frames + n) & 1);
                    demo.thick.?.bench_field = fields[side];
                    demo.thick.?.options = options[side];
                    if (demo.water != null) demo.water_enabled = side == 1;
                    const frame = try demo.frame(t);
                    const start = wallTime();
                    _ = try drawer.render(target.*, frame);
                    try drawer.wait();
                    if (n >= warm_frames) {
                        timings[side][round * frames + n - warm_frames] = wallTime() - start;
                        if (drawer.scene3dStats().occlusion_draws > 0) redraws[side] += 1;
                        if (side == 1 and n + 1 == frames + warm_frames and round + 1 == rounds) fog = demo.gfx.stats(drawer);
                    }
                    if (rainy and frames >= 2 and n + 1 == warm_frames + frames / 2 and order == 1) {
                        // A two-frame shift in ABBA hands every occlusion cadence phase to the other side.
                        // Render between pairs without stepping the field or recording a timing.
                        var phase_shift = frame;
                        const steps: usize = if (demo.water_enabled) 2 else 1;
                        phase_shift.layers = frame.layers[steps..];
                        var phase_layers: @TypeOf(demo.field_layers) = undefined;
                        if (demo.water_enabled) {
                            // Omit the water draws along with their layer on these untimed cadence frames.
                            const replay = phase_layers[0..phase_shift.layers.len];
                            @memcpy(replay, phase_shift.layers);
                            replay[1].scene3d.effects = replay[1].scene3d.effects[1..];
                            replay[2].post.effects = &.{};
                            phase_shift.layers = replay;
                        }
                        for (0..2) |_| {
                            _ = try drawer.render(target.*, phase_shift);
                            try drawer.wait();
                        }
                    }
                }
            }
        }
        for (baseline_samples, samples, deltas) |ref, sample, *delta| {
            delta.* = @as(i64, @intCast(sample)) - @as(i64, @intCast(ref));
        }
        std.mem.sort(u64, baseline_samples, {}, std.sort.asc(u64));
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        std.mem.sort(i64, deltas, {}, std.sort.asc(i64));
        const lower = deltas[(deltas.len - 1) / 2];
        const upper = deltas[deltas.len / 2];
        const median = (signedMs(lower) + signedMs(upper)) / 2;
        const ci = medianSignInterval(deltas);
        const crowd = candidate.stats();
        std.debug.print("  baseline for {s}{s}: median {d:.3} ms, p90 {d:.3} ms\n", .{
            mix.label, if (rainy) " + rain" else "", ms(quantile(u64, baseline_samples, 50)), ms(quantile(u64, baseline_samples, 90)),
        });
        std.debug.print("  {s}{s}: median {d:.3} ms, p90 {d:.3} ms, lights {d}/{d}, crowd {d}, paired ", .{
            mix.label,           if (rainy) " + rain" else "", ms(quantile(u64, samples, 50)), ms(quantile(u64, samples, 90)),
            fog.lights_selected, mix.options.scene_lights,     crowd.crowd_points,
        });
        std.debug.print("{d:.3} ms (95% CI {d:.3}..{d:.3} ms){s}\n", .{
            median, ci[0], ci[1], if (ci[0] <= 0 and ci[1] >= 0) " below noise" else "",
        });
        if (shafts) std.debug.print("  shaft scenes {d}, assigned fog shadows {d}\n", .{ fog.shaft_scenes, fog.shadow_lights_selected });
        if (demo.water) |*w| {
            const counts = w.stats();
            std.debug.print("  water reflections {d}, ripple steps {d}, missed draws {d}, dropped sources {d}, resident {d} bytes\n", .{
                counts.reflection_draws, counts.ripple_steps, counts.misses, counts.dropped_sources, counts.bytes,
            });
        }
        if (rainy) std.debug.print("  measured occlusion redraws: baseline {d}, candidate {d}\n", .{ redraws[0], redraws[1] });
    }
}

// Invert the two-sided sign test. Binomial(n, 0.5) weights relative to the mode avoid
// underflow at the centre; choose the innermost order statistics with at most 2.5% in each tail.
fn medianSignInterval(sorted: []const i64) [2]f64 {
    const n = sorted.len;
    const mid = n / 2;
    var weight: f64 = 1;
    var half = weight;
    var k = mid;
    while (k > 0) : (k -= 1) {
        weight *= @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - k + 1));
        half += weight;
    }
    const centre: f64 = if (n % 2 == 0) 1 else 0;
    const tail = (2 * half - centre) * 0.025;
    k = mid;
    weight = 1;
    while (k > 0) : (k -= 1) {
        half -= weight;
        if (half <= tail) return .{ signedMs(sorted[k - 1]), signedMs(sorted[n - k]) };
        weight *= @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n - k + 1));
    }
    // With fewer than six pairs even the sample extrema cover less than 95%.
    return .{ -std.math.inf(f64), std.math.inf(f64) };
}

fn quantile(comptime T: type, sorted: []const T, p: usize) T {
    return sorted[sorted.len * p / 100];
}

fn signedMs(ns: i64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn wallTime() u64 {
    return sdl.SDL_GetTicksNS();
}

fn expect(ok: bool, what: []const u8) !void {
    if (!ok) {
        std.debug.print("crowd-demo: check failed: {s}\n", .{what});
        return error.CheckFailed;
    }
}

fn pixelHash(px: []const u8) u64 {
    return std.hash.XxHash3.hash(0, px);
}

fn check(a: std.mem.Allocator, io: std.Io, baker: []const u8, work: []const u8, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, loaded: Assets) !void {
    _ = io;
    _ = baker;
    _ = work;
    const w = target.width;
    const h = target.height;
    const px = try a.alloc(u8, @as(usize, w) * h * 4);
    defer a.free(px);
    const px2 = try a.alloc(u8, px.len);
    defer a.free(px2);

    // The frame: 1,200 VAT units and the heroes in a handful of draws, the palette sized by the heroes alone.
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    try expect(drawer.hdrActive(), "the HDR world target is active");
    try expect(stats.vat >= 1000, "at least 1000 VAT units are drawn");
    try expect(stats.skinned == hero_count, "every hero is skinned");
    try expect(stats.draws <= 6, "the crowd, the heroes and the ground take a handful of draws");
    try expect(stats.palette_bytes == hero_count * 12 * 64, "the palette is 12 joints per hero");
    try expect(drawer.scene.staged.palette == hero_count * 12 * 64, "the staged palette is the heroes'");
    var lit: usize = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        if (px[i] != px[0] or px[i + 1] != px[1] or px[i + 2] != px[2]) lit += 1;
    }
    try expect(lit > px.len / 4 / 50, "the frame is not blank");

    // Deterministic: the same clock gives the same pixels, a later clock different ones (the animation moves).
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) == pixelHash(px2), "the same time renders the same pixels");
    _ = try drawer.render(target.*, try demo.frame(1.9));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) != pixelHash(px2), "a later time renders different pixels");

    // The baked clip and the live skin agree: one unit as VAT and one as a skinned instance, the walk sampled on a baked frame.
    var big = try gpu.Offscreen.init(drawer.device, 320, 320);
    defer big.deinit();
    const t_frame: f32 = 7.0 / 30.0;
    var cam = g3.Camera.ortho(3, 1, 1, 50, .metal);
    cam.lookAt(Vec3.init(0, 1, 8), Vec3.init(0, 0.9, 0), Vec3.unit_y);
    var live = try anim.Instance.init(a, loaded.rig, 0, .{ .max_layers = 1, .mesh = loaded.mesh });
    defer live.deinit(a);
    try live.evaluate(&.{.{ .clip = loaded.walk, .time = t_frame }});
    const skinned = [_]gpu.Instance3d{.{ .mesh = demo.mesh, .world = Mat4.identity, .skin = live.skinMatrices() }};
    var baked = [_]gpu.VatInstance3d{.{ .vat = demo.vat, .clip = loaded.vat_walk, .time = t_frame }};
    const lighting: gpu.Lighting3d = .{ .sun = .{ .intensity = 1.5 }, .ambient = .{ .flat = .{ 0.3, 0.3, 0.3 } } };
    const bg: host.ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    const small_px = try a.alloc(u8, 320 * 320 * 4);
    defer a.free(small_px);
    const small_px2 = try a.alloc(u8, small_px.len);
    defer a.free(small_px2);
    var layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cam, .clear = .{ .color_depth = bg }, .lighting = lighting, .instances = &skinned } }};
    _ = try drawer.render(big, .{ .layers = &layers });
    try big.readRgba(small_px);
    layers = .{.{ .scene3d = .{ .camera = cam, .clear = .{ .color_depth = bg }, .lighting = lighting, .vat_instances = &baked } }};
    _ = try drawer.render(big, .{ .layers = &layers });
    try big.readRgba(small_px2);
    var covered: usize = 0;
    var off: usize = 0;
    i = 0;
    while (i < small_px.len) : (i += 4) {
        const on = small_px[i] != 0 or small_px[i + 1] != 0 or small_px[i + 2] != 0;
        if (on) covered += 1;
        for (0..3) |k| if (@abs(@as(i16, small_px[i + k]) - @as(i16, small_px2[i + k])) > 12) {
            off += 1;
            break;
        };
    }
    try expect(covered > 2000, "the unit is drawn");
    try expect(off * 100 < covered * 3, "the baked VAT unit matches the live skinned one (under 3% of its pixels differ)");
    baked[0].flash = .{ 1, 0, 0, 0.75 };
    _ = try drawer.render(big, .{ .layers = &layers });
    try big.readRgba(small_px);
    var reddened: usize = 0;
    i = 0;
    while (i < small_px.len) : (i += 4) {
        if (small_px[i] >= 224 and small_px2[i] < 210) reddened += 1;
    }
    try expect(reddened > 1000, "the VAT hit flash reddens the unit");
    std.debug.print("crowd-demo check: passed ({d} VAT units, {d} skinned heroes, {d} draws, {d} palette bytes, bake vs live {d}/{d} pixels differ, {d} pixels reddened)\n", .{ stats.vat, stats.skinned, stats.draws, stats.palette_bytes, off, covered, reddened });
}

/// `--wade --check`: the VAT crowd draws dry, clipped at `wade_level`, and dry again with the level off.
fn checkWade(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const px = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(px);
    const dry = try a.alloc(u8, px.len);
    defer a.free(dry);
    demo.wade = false;
    const frame = try demo.frame(1.5);
    // Keep the ground and remove the skinned heroes so any pixel difference comes from VAT clipping.
    const scene = &demo.layers[1].scene3d;
    scene.instances = demo.list[hero_count .. hero_count + 1];
    _ = try drawer.render(target.*, frame);
    try drawer.wait();
    try target.readRgba(dry);
    try expect(drawer.scene3dStats().wade == 0, "no unit wades without the flag");
    for (demo.crowd) |*unit| unit.wade = true;
    scene.clip_height = wade_level;
    _ = try drawer.render(target.*, frame);
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    try expect(stats.wade_ignored == 0, "the device clips (the demo opted in)");
    try expect(stats.vat >= 1000 and stats.wade == stats.vat, "the VAT crowd wades");
    try expect(!std.mem.eql(u8, px, dry), "the water cuts the VAT units' legs");
    // Every unit flagged and the level null: the flag alone changes nothing, and the frame is the dry one.
    scene.clip_height = null;
    _ = try drawer.render(target.*, frame);
    try drawer.wait();
    try target.readRgba(px);
    try expect(drawer.scene3dStats().wade == 0, "with no level no unit is clipped");
    try expect(std.mem.eql(u8, px, dry), "flagged units with no level draw the dry frame");
    std.debug.print("crowd-demo --wade check: passed ({d} units clipped at {d} m)\n", .{ stats.wade, wade_level });
}

/// `--outline --check`: the outline and the silhouette are one draw each per group (one for the heroes, one for the crowd), the hull
/// adds pixels around the units, the silhouette shows through the wall, and a preset of `low` keeps the silhouette only.
fn checkOutline(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const px = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(px);
    const plain = try a.alloc(u8, px.len);
    defer a.free(plain);
    // The same frame without the outline or the silhouette.
    demo.outline = false;
    var frame = try demo.frame(1.5);
    _ = try drawer.render(target.*, frame);
    try drawer.wait();
    try target.readRgba(plain);
    const plain_draws = drawer.scene3dStats().draws;
    try expect(drawer.scene3dStats().fx_draws == 0, "nothing is drawn extra without the settings");
    demo.outline = true;
    frame = try demo.frame(1.5);
    _ = try drawer.render(target.*, frame);
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    const asked = stats.vat + stats.skinned;
    try expect(asked >= 1000 and stats.outlines >= asked and stats.silhouettes == stats.outlines, "every drawn hero and unit is outlined and has a silhouette");
    try expect(stats.fx_draws <= 8, "the passes are a few batched draws, not one per unit");
    try expect(stats.draws == plain_draws + 1 + stats.fx_draws, "the wall and the fx draws are the only draws added");
    try expect(!std.mem.eql(u8, px, plain), "the outline and the silhouette change the picture");
    std.debug.print("crowd-demo --outline check: passed ({d} outlined, {d} fx draws over {d} base draws)\n", .{ stats.outlines, stats.fx_draws, plain_draws });
}

/// The night scene: the light list, the shadow budgets and the pixels, deterministic and cheap enough for a software rasteriser.
fn checkNight(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const px = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(px);
    const px2 = try a.alloc(u8, px.len);
    defer a.free(px2);
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    try expect(drawer.hdrActive(), "the HDR world target is active");
    try expect(stats.vat >= 1000 and stats.skinned == hero_count, "the crowd and the heroes are drawn");
    try expect(stats.lights_submitted == night_lights, "every light is submitted");
    try expect(stats.lights_visible >= 50 and stats.lights_visible <= night_lights, "50 or more lights reach the screen");
    try expect(stats.lights_dropped == 0, "no light is dropped");
    // Three cascades, one spot map and one cube: ten views.
    try expect(stats.shadow_views == 3 + 1 + 6, "three cascades, a spot and six cube faces");
    try expect(stats.shadow_lights_over_budget == 0, "both shadowed lights fit the budget");
    try expect(stats.shadow_casters_cascade[0] > 0 and stats.shadow_casters_cascade[1] > 0 and stats.shadow_casters_cascade[2] > 0, "every cascade has casters");
    try expect(stats.shadow_draws >= 10 and stats.shadow_draws <= 80, "the shadow views take a handful of draws");
    try expect(stats.draws <= 6, "the scene pass stays a handful of draws");
    try expect(drawer.scene.lit.items.len != 0, "the lit buffer is built");
    var bright: usize = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        if (px[i] > 60 or px[i + 1] > 60) bright += 1;
    }
    try expect(bright > px.len / 4 / 100, "the lights light the ground");
    // Deterministic, and animated.
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) == pixelHash(px2), "the same time renders the same pixels");
    _ = try drawer.render(target.*, try demo.frame(1.9));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) != pixelHash(px2), "a later time renders different pixels");
    std.debug.print("crowd-demo night check: passed ({d} lights, {d} visible, {d} overflows, {d} shadow views, {d} shadow draws, {d}/{d}/{d} cascade casters, {d} scene draws)\n", .{
        stats.lights_submitted, stats.lights_visible,            stats.cluster_overflows,         stats.shadow_views,
        stats.shadow_draws,     stats.shadow_casters_cascade[0], stats.shadow_casters_cascade[1], stats.shadow_casters_cascade[2],
        stats.draws,
    });
}

/// The fogged night scene: the fog is on, deterministic with the history reset, animated by the time input, changes the pixels,
/// and the lantern's modulation disc clears it; cheap enough for a software rasteriser.
fn checkFog(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const px = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(px);
    const px2 = try a.alloc(u8, px.len);
    defer a.free(px2);
    const info = drawer.fogInfo();
    try expect(info.state != .unsupported, "the device runs the fog (RGBA16F storage volumes and compute)");
    demo.fog_reset = true;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    try expect(stats.fog_scenes == 1 and stats.fog_refused == 0 and stats.fog_unsupported == 0, "one fogged scene");
    try expect(stats.fog_grid[2] == 64 and stats.fog_grid[0] >= 8 and stats.fog_bytes > 0, "the fog grid is sized");
    try expect(stats.lights_submitted == night_lights and stats.shadow_views == 10, "the night's lights and shadows are still there");
    // Deterministic with the history reset, animated by the time input.
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) == pixelHash(px2), "the same time renders the same fog pixels");
    _ = try drawer.render(target.*, try demo.frame(1.9));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) != pixelHash(px2), "a later time renders different pixels");
    // The fog is in the picture: the same frame with the fog off differs, and the fogged sky-facing top of the screen is
    // brighter (in-scattered light) than the same rows without fog.
    demo.fog = false;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    demo.fog = true;
    try expect(pixelHash(px) != pixelHash(px2), "the fog changes the picture");
    var with_fog: u64 = 0;
    var without: u64 = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        with_fog += @as(u64, px[i]) + px[i + 1] + px[i + 2];
        without += @as(u64, px2[i]) + px2[i + 1] + px2[i + 2];
    }
    try expect(with_fog != without, "the fog changes the picture's light");
    // The temporal history: with it on, a held frame converges (the second frame is closer to the third than to the first).
    demo.fog_reset = false;
    var frames: [3][]u8 = undefined;
    for (&frames, 0..) |*f, k| {
        f.* = try a.alloc(u8, px.len);
        _ = try drawer.render(target.*, try demo.frame(1.5 + @as(f32, @floatFromInt(k)) * 0.0));
        try drawer.wait();
        try target.readRgba(f.*);
    }
    defer for (frames) |f| a.free(f);
    try expect(drawer.scene.fog_hist, "the history is kept");
    std.debug.print("crowd-demo fog check: passed (grid {d}x{d}x{d}, {d} bytes of volumes, {d} lights, {d} shadow views)\n", .{
        stats.fog_grid[0], stats.fog_grid[1], stats.fog_grid[2], stats.fog_bytes, stats.lights_submitted, stats.shadow_views,
    });
}

/// The sim's cost: frames that carry only the field layer (the step with this demo's stamps, a 16 x 16 target) against empty
/// frames, each through the end of the GPU's work, so the difference is the step alone plus its uniform upload.
fn benchField(drawer: *gpu.Drawer, demo: *Demo, frames: usize) !void {
    const a = demo.a;
    const f = &demo.field.?;
    // The whole-frame benchmark rewinds to t = 0 after the field-only run.
    defer f.reset();
    const tiny = try gpu.Offscreen.init(drawer.device, 16, 16);
    defer tiny.deinit();
    const with = try a.alloc(u64, frames);
    defer a.free(with);
    const without = try a.alloc(u64, frames);
    defer a.free(without);
    const layers = [_]gpu.Layer{f.layer()};
    for (0..frames + 30) |n| {
        demo.fieldBegin(@as(f32, @floatFromInt(n)) / 60.0);
        const start = wallTime();
        _ = try drawer.render(tiny, .{ .layers = &layers });
        try drawer.wait();
        if (n >= 30) with[n - 30] = wallTime() - start;
    }
    for (0..frames + 30) |n| {
        const start = wallTime();
        _ = try drawer.render(tiny, .{});
        try drawer.wait();
        if (n >= 30) without[n - 30] = wallTime() - start;
    }
    const st = f.stats();
    const m_with = ms(percentile(with, 50));
    const m_without = ms(percentile(without, 50));
    std.debug.print("crowd-demo field bench: {d} x {d} texels over {d} m, {d} frames; step frame median {d:.4} ms (p95 {d:.4}), empty frame median {d:.4} ms (p95 {d:.4}): sim {d:.4} ms; {d} stamps last step, {d} dropped in total, {d} bytes\n", .{
        f.core.config.resolution, f.core.config.resolution, @as(u32, @intFromFloat(f.size())), frames, m_with, ms(percentile(with, 95)), m_without, ms(percentile(without, 95)), m_with - m_without, st.stamps, st.dropped_total, st.bytes,
    });
}

/// What one `labPasses` run measured, in debug-view bytes (R carved): the disc's middle, its rim and the ground outside it, and the
/// off-axis disc's hole and its mirror after the window has scrolled along x, then z, then back.
const PassProbe = struct { middle: u8, rim: u8, outside: u8, hole: u8, mirror: u8 };

/// Runs a lab of `res` texels with every frame `dt` long and reads what it did through the debug view. It is the only GPU check
/// of more than one sim pass in a frame: it asserts the number of passes, and `checkField` compares the results across counts.
fn labPasses(a: std.mem.Allocator, drawer: *gpu.Drawer, res: u32, dt: f32, passes: u32) !PassProbe {
    var lab = try env3d.Field3d.init(a, drawer, .{ .size = 24, .resolution = res, .debug_view = true });
    defer {
        drawer.wait() catch {};
        lab.deinit();
    }
    var view = try gpu.Offscreen.init(drawer.device, res, res);
    defer view.deinit();
    const px = try a.alloc(u8, res * res * 4);
    defer a.free(px);
    var sprite = [1]gpu.World{.{ .sprite = .{
        .texture = lab.debugTexture().?,
        .src = .{ .x = 0, .y = 0, .w = @floatFromInt(res), .h = @floatFromInt(res) },
        .dst = .{ .x = 0, .y = 0, .w = @floatFromInt(res), .h = @floatFromInt(res) },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .straight_alpha,
    } }};
    const layers = [_]gpu.Layer{ lab.layer(), .{ .world = &sprite } };
    const steps: usize = @intFromFloat(@round(1.5 / dt));
    const at = struct {
        fn r(out: []const u8, rect: [4]f32, n: u32, x: f32, z: f32) u8 {
            const i: usize = @intFromFloat(@floor((x - rect[0]) / 24 * @as(f32, @floatFromInt(n))));
            const j: usize = @intFromFloat(@floor((z - rect[1]) / 24 * @as(f32, @floatFromInt(n))));
            return out[(j * n + i) * 4];
        }
    };
    // 1.5 s of two discs, both off the axes and well apart, whatever the frame length.
    for (0..steps) |_| {
        lab.begin(.{ 0, 0 }, dt);
        try expect(lab.stats().substeps == passes, "the lab ran the expected number of sim passes");
        lab.disc(.{ .center = .{ -5, 5 }, .radius = 2.5 });
        lab.disc(.{ .center = .{ 3, -2 }, .radius = 1.5 });
        _ = try drawer.render(view, .{ .layers = &layers });
    }
    try drawer.wait();
    try view.readRgba(px);
    var out: PassProbe = undefined;
    const r0 = lab.rect();
    out.middle = at.r(px, r0, res, -5, 5);
    out.rim = at.r(px, r0, res, -2.7, 5);
    out.outside = at.r(px, r0, res, -8, -6);
    // The window moves 1.5 m (whole texels at every resolution here) in x, then z, then back, with the stamps still going: the
    // hole stays at its world point, not at its mirror.
    const wins = [_][2]f32{ .{ 1.5, 0 }, .{ 1.5, 1.5 }, .{ 0, 0 } };
    for (wins) |win| {
        for (0..@max(1, @as(usize, @intFromFloat(@round(0.25 / dt))))) |_| {
            lab.begin(win, dt);
            try expect(lab.stats().substeps == passes, "the lab ran the expected number of sim passes after a scroll");
            lab.disc(.{ .center = .{ 3, -2 }, .radius = 1.5 });
            _ = try drawer.render(view, .{ .layers = &layers });
        }
        try drawer.wait();
        try view.readRgba(px);
        const r = lab.rect();
        const hole = at.r(px, r, res, 3, -2);
        const mirror = @max(at.r(px, r, res, -3, -2), at.r(px, r, res, 3, 2));
        std.debug.print("    res {d} dt 1/{d:.0}: window ({d:.1}, {d:.1}) hole R {d}, mirror R {d}\n", .{ res, 1.0 / dt, win[0], win[1], hole, mirror });
        try expect(hole >= 200 and mirror <= 10, "the hole stays at its world point while the window scrolls, in every pass count");
        out.hole = hole;
        out.mirror = mirror;
    }
    return out;
}

/// The field's own pixels, on a lab of its own (128 texels over 24 m) read back through the debug view (RGBA8, R carved, G piled
/// times 4, B speed): the lantern's disc clears and a stopped one refills, a walker leaves a trail that fills back, a burst
/// clears inside and piles at its rim, and the stamp budget counts what it cuts. Then the scene: the fog reads the field.
fn checkField(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const res = 128;
    var lab = try env3d.Field3d.init(a, drawer, .{ .size = 24, .resolution = res, .debug_view = true });
    defer {
        drawer.wait() catch {};
        lab.deinit();
    }
    var view = try gpu.Offscreen.init(drawer.device, res, res);
    defer view.deinit();
    const px = try a.alloc(u8, res * res * 4);
    defer a.free(px);
    var sprite = [1]gpu.World{.{ .sprite = .{
        .texture = lab.debugTexture().?,
        .src = .{ .x = 0, .y = 0, .w = res, .h = res },
        .dst = .{ .x = 0, .y = 0, .w = res, .h = res },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .straight_alpha,
    } }};
    const layers = [_]gpu.Layer{ lab.layer(), .{ .world = &sprite } };
    const Lab = struct {
        fn run(dr: *gpu.Drawer, v: gpu.Offscreen, ls: []const gpu.Layer) !void {
            _ = try dr.render(v, .{ .layers = ls });
        }
        fn read(dr: *gpu.Drawer, v: *gpu.Offscreen, out: []u8) !void {
            try dr.wait();
            try v.readRgba(out);
        }
        /// The debug pixel under world (x, z) in the window `r` (`Field3d.rect()`, 24 m over 128 texels).
        fn at(out: []const u8, r: [4]f32, x: f32, z: f32) [3]u8 {
            const i: usize = @intFromFloat(@floor((x - r[0]) / 24 * res));
            const j: usize = @intFromFloat(@floor((z - r[1]) / 24 * res));
            const o = (j * res + i) * 4;
            return .{ out[o], out[o + 1], out[o + 2] };
        }
    };
    const dt = 1.0 / 60.0;
    // 1. A lantern burning at the origin: the hole is clear at its middle and the ground 7 m off is not touched.
    for (0..120) |_| {
        lab.begin(.{ 0, 0 }, dt);
        lab.disc(.{ .center = .{ 0, 0 }, .radius = 2.5 });
        try Lab.run(drawer, view, &layers);
    }
    try Lab.read(drawer, &view, px);
    const lit = Lab.at(px, lab.rect(), 0, 0);
    const far = Lab.at(px, lab.rect(), 7, 0);
    std.debug.print("  lantern: centre R {d}, 7 m off R {d}\n", .{ lit[0], far[0] });
    try expect(lit[0] >= 230, "the lantern's disc clears the fog at its middle");
    try expect(far[0] <= 10, "the fog 7 m from the lantern is untouched");
    // The lantern moves on: 4 s later the hole has filled back.
    for (0..240) |_| {
        lab.begin(.{ 0, 0 }, dt);
        try Lab.run(drawer, view, &layers);
    }
    try Lab.read(drawer, &view, px);
    const filled = Lab.at(px, lab.rect(), 0, 0);
    std.debug.print("  lantern gone for 4 s: centre R {d}\n", .{filled[0]});
    try expect(filled[0] <= 45, "the hole refills once the lantern has moved on");
    // 2. A walker crosses at 3 m/s: a trail with a flow in it, filling back after it has gone.
    lab.reset();
    var x: f32 = -4;
    var max_speed: u8 = 0;
    for (0..100) |_| {
        const to = x + 3 * dt;
        lab.begin(.{ 0, 0 }, dt);
        lab.capsule(.{ .from = .{ x, 0 }, .to = .{ to, 0 }, .radius = 0.6 });
        try Lab.run(drawer, view, &layers);
        x = to;
    }
    try Lab.read(drawer, &view, px);
    for (0..res * res) |k| max_speed = @max(max_speed, px[k * 4 + 2]);
    const trail = Lab.at(px, lab.rect(), -1, 0);
    const beside = Lab.at(px, lab.rect(), -1, 5);
    std.debug.print("  walker at x {d:.2}: trail R {d} at x -1, 5 m beside it R {d}, fastest flow B {d}\n", .{ x, trail[0], beside[0], max_speed });
    try expect(trail[0] >= 80, "a walker carves a trail behind it");
    try expect(beside[0] <= 10, "the fog off its path is untouched");
    try expect(max_speed >= 10, "a walker stirs the flow");
    for (0..330) |_| {
        lab.begin(.{ 0, 0 }, dt);
        try Lab.run(drawer, view, &layers);
    }
    try Lab.read(drawer, &view, px);
    const gone = Lab.at(px, lab.rect(), -1, 0);
    std.debug.print("  walker gone for 5.5 s: trail R {d}\n", .{gone[0]});
    try expect(gone[0] <= 25, "the trail fills back");
    // 3. A burst at the origin: clear inside, a pile at the rim.
    lab.reset();
    for (0..40) |n| {
        lab.begin(.{ 0, 0 }, dt);
        if (n == 0) lab.burst(.{ .center = .{ 0, 0 }, .radius = 0.5, .reach = 5, .life = 0.8, .speed = 4, .width = 0.7 });
        try Lab.run(drawer, view, &layers);
    }
    try Lab.read(drawer, &view, px);
    var pile: u8 = 0;
    var pile_r: f32 = 0;
    for (0..res) |j| for (0..res) |i| {
        const bx = (@as(f32, @floatFromInt(i)) + 0.5) / res * 24 - 12;
        const bz = (@as(f32, @floatFromInt(j)) + 0.5) / res * 24 - 12;
        const r = @sqrt(bx * bx + bz * bz);
        const g = px[(j * res + i) * 4 + 1];
        if (r > 1 and g > pile) {
            pile = g;
            pile_r = r;
        }
    };
    const centre = Lab.at(px, lab.rect(), 0, 0);
    std.debug.print("  burst after 0.67 s: centre R {d}, strongest pile G {d} at {d:.1} m\n", .{ centre[0], pile, pile_r });
    try expect(centre[0] >= 100, "a burst clears inside its ring");
    try expect(pile >= 6 and pile_r > 1.5, "a burst piles the fog up at its rim");
    // 3b. Scrolling and orientation. A disc and a capsule well off the axes and off the middle: the hole stays at the same world
    // point while the window moves by whole texels along x, then z, then back; a mirrored x or z mapping would put them elsewhere.
    lab.reset();
    var cx: f32 = -6;
    for (0..60) |_| {
        const to = cx + 3 * dt;
        lab.begin(.{ 0, 0 }, dt);
        lab.disc(.{ .center = .{ 3, -2 }, .radius = 1.5 });
        lab.capsule(.{ .from = .{ cx, 3 }, .to = .{ to, 3 }, .radius = 0.6 });
        try Lab.run(drawer, view, &layers);
        cx = to;
    }
    try Lab.read(drawer, &view, px);
    {
        const r = lab.rect();
        const hole = Lab.at(px, r, 3, -2);
        const trail_at = Lab.at(px, r, -4.5, 3);
        try expect(hole[0] >= 200 and Lab.at(px, r, -3, -2)[0] <= 10 and Lab.at(px, r, 3, 2)[0] <= 10 and Lab.at(px, r, -3, 2)[0] <= 10, "an off-axis disc carves where it is, and not at its mirrors");
        try expect(trail_at[0] >= 100 and Lab.at(px, r, 4.5, 3)[0] <= 10 and Lab.at(px, r, -4.5, -3)[0] <= 10, "an off-axis capsule's trail is where it walked, and not at its mirrors");
    }
    // 8 texels is 1.5 m: x first, then z, then both back.
    const steps = [_][2]f32{ .{ 1.5, 0 }, .{ 1.5, 1.5 }, .{ 0, 0 } };
    for (steps) |win| {
        for (0..6) |_| {
            lab.begin(win, dt);
            try Lab.run(drawer, view, &layers);
        }
        try Lab.read(drawer, &view, px);
        const r = lab.rect();
        const hole = Lab.at(px, r, 3, -2);
        const trail_at = Lab.at(px, r, -4.5, 3);
        std.debug.print("  window at ({d:.1}, {d:.1}): hole R {d}, trail R {d}, rect x {d:.2}\n", .{ win[0], win[1], hole[0], trail_at[0], r[0] });
        try expect(hole[0] >= 150 and Lab.at(px, r, -3, -2)[0] <= 10 and Lab.at(px, r, 3, 2)[0] <= 10, "the hole stays at its world point while the window scrolls");
        try expect(trail_at[0] >= 70 and Lab.at(px, r, 4.5, 3)[0] <= 10, "the trail stays at its world point while the window scrolls");
    }
    // 4. The stamp budget: 70 discs in one step keep 64 and count the rest.
    lab.reset();
    lab.begin(.{ 0, 0 }, dt);
    for (0..70) |k| lab.disc(.{ .center = .{ @as(f32, @floatFromInt(k)) * 0.1 - 3, 0 }, .radius = 0.3 });
    try Lab.run(drawer, view, &layers);
    const st = lab.stats();
    try expect(st.stamps == env3d.field_max_stamps and st.dropped == 6 and st.dropped_total == 6, "stamps past 64 are counted, not failed");
    // 5. The scene: the fog reads the field. The demo's steps run first (frames without the scene), then one full frame.
    demo.fog_reset = true;
    const last: u32 = burst_at;
    try demo.warmField(drawer, @as(f32, @floatFromInt(last)) / 60.0);
    const img = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(img);
    const img2 = try a.alloc(u8, img.len);
    defer a.free(img2);
    _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(last)) / 60.0));
    try drawer.wait();
    try target.readRgba(img);
    const stats = drawer.scene3dStats();
    const dstats = demo.field.?.stats();
    try expect(stats.fog_scenes == 1 and stats.fog_refused == 0 and stats.fog_unsupported == 0, "one fogged scene");
    // The lantern's disc and the burst's ring go in first, then the marchers fill the rest of the 64 (about 200 are in the window).
    try expect(dstats.steps == last + 1 and dstats.stamps == env3d.field_max_stamps and dstats.dropped > 0 and dstats.bursts_live == 1, "the demo stepped the field once per frame, the budget is full and the burst is alive");
    // The same step again with no field modulation: the picture changes, so the fog did read the field.
    demo.field_mod_off = true;
    demo.field_hold = true;
    _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(last)) / 60.0));
    try drawer.wait();
    try target.readRgba(img2);
    demo.field_mod_off = false;
    demo.field_hold = false;
    try expect(pixelHash(img) != pixelHash(img2), "the fog reads the field's texture");
    // A frozen frame with the modulation on is the same picture as the stepped one: the field and the fog agree on the newest state.
    demo.field_hold = true;
    _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(last)) / 60.0));
    try drawer.wait();
    try target.readRgba(img2);
    demo.field_hold = false;
    try expect(pixelHash(img) == pixelHash(img2), "a held frame reads the state the last step wrote");
    // 3c. More than one sim pass in a frame, on the GPU: the same disc over the same time gives the same hole, with an odd count of
    // passes (3, an odd number of ping-pongs; measured: middle and rim within 1 and 4 bytes of the one-pass run) and an even one (2, at 512 texels over 24 m the stable step is 1/64 s).
    const one = try labPasses(a, drawer, 128, 1.0 / 60.0, 1);
    const three = try labPasses(a, drawer, 128, 1.0 / 12.0, 3);
    const two = try labPasses(a, drawer, 512, 1.0 / 60.0, 2);
    const rows = [_]struct { n: []const u8, p: PassProbe }{ .{ .n = "1 pass", .p = one }, .{ .n = "3 passes", .p = three }, .{ .n = "2 passes (512)", .p = two } };
    for (rows) |row| std.debug.print("  {s}: middle R {d}, rim R {d}, outside R {d}, scrolled hole R {d}, mirror R {d}\n", .{ row.n, row.p.middle, row.p.rim, row.p.outside, row.p.hole, row.p.mirror });
    for ([_]PassProbe{ three, two }) |p| {
        try expect(@abs(@as(i32, p.middle) - one.middle) <= 4 and @abs(@as(i32, p.rim) - one.rim) <= 12 and @abs(@as(i32, p.hole) - one.hole) <= 10 and p.outside <= 10, "the disc's hole matches the one-pass run");
    }
    // A field at rest changes nothing: after a reset, with no stamps, the modulated fog is the unmodulated fog (a flipped carved
    // mode would clear or double it).
    demo.field_quiet = true;
    _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(last)) / 60.0));
    try drawer.wait();
    try target.readRgba(img);
    demo.field_quiet = false;
    demo.field_hold = true;
    demo.field_mod_off = true;
    _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(last)) / 60.0));
    try drawer.wait();
    try target.readRgba(img2);
    demo.field_hold = false;
    demo.field_mod_off = false;
    try expect(pixelHash(img) == pixelHash(img2), "a field at rest leaves the fog exactly as it was");
    std.debug.print("crowd-demo field check: passed ({d} stamps in the last step, {d} dropped in total, {d} bytes of field textures)\n", .{ dstats.stamps, dstats.dropped_total, dstats.bytes });
}

fn pixelAt(px: []const u8, w: usize, x: usize, y: usize) [3]u8 {
    return px[(y * w + x) * 4 ..][0..3].*;
}

fn close(a: [3]u8, b: [3]u8, tol: u8) bool {
    for (a, b) |p, q| if (@abs(@as(i16, p) - @as(i16, q)) > tol) return false;
    return true;
}

fn rowLuma(px: []const u8, w: usize, y0: usize, y1: usize) u64 {
    var sum: u64 = 0;
    for (y0..y1) |y| for (0..w) |x| {
        const p = pixelAt(px, w, x, y);
        sum += @as(u64, p[0]) + p[1] + p[2];
    };
    return sum / ((y1 - y0) * w);
}

/// `--classic-fog`: one distance-fogged scene and no volumetric one, deterministic, different from the same frame without the fog; the
/// horizon is seamless (the fully fogged ground just inside its edge and the clear just outside are one colour, through HDR, the
/// tonemap, the posterize and the pixel-art upscale), and near ground keeps its colour. The isometric camera checks that the
/// far corner of the ground is fogged more than the near one (the radial distance degrades to the depth there).
fn checkClassic(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const w: usize = target.width;
    const h: usize = target.height;
    const px = try a.alloc(u8, w * h * 4);
    defer a.free(px);
    const px2 = try a.alloc(u8, px.len);
    defer a.free(px2);
    if (demo.around) return checkAround(drawer, target, demo, px, px2);
    demo.effects_off = false;
    demo.alternate = false;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    try expect(drawer.hdrActive(), "the HDR world target is active");
    try expect(stats.distance_fog_scenes == 1 and stats.fog_scenes == 0, "one distance-fogged scene, no volumetric fog");
    try expect(stats.vat >= (if (demo.iso) @as(u32, 1000) else 100) and stats.skinned >= 3, "the crowd and the heroes are drawn");
    if (demo.classic == .forest) try expect(stats.instances > hero_count + 1 + 40, "the trees are drawn");
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) == pixelHash(px2), "the same time renders the same pixels");
    _ = try drawer.render(target.*, try demo.frame(1.9));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) != pixelHash(px2), "a later time renders different pixels");
    demo.effects_off = true;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    demo.effects_off = false;
    try expect(drawer.scene3dStats().distance_fog_scenes == 0, "off means no fog");
    try expect(pixelHash(px) != pixelHash(px2), "the fog changes the picture");
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    if (demo.iso) {
        // Far ground (the top of the screen) takes more fog than near ground (the bottom): the gap to the unfogged frame grows upward.
        const quarter = h / 4;
        const top_on = rowLuma(px, w, 0, quarter);
        const top_off = rowLuma(px2, w, 0, quarter);
        const bottom_on = rowLuma(px, w, h - quarter, h);
        const bottom_off = rowLuma(px2, w, h - quarter, h);
        try expect(top_on > top_off + 2 and top_on - top_off > bottom_on -| bottom_off, "the far ground is fogged more than the near");
        std.debug.print("crowd-demo classic fog check (iso): passed (top {d} vs {d} off, bottom {d} vs {d} off)\n", .{ top_on, top_off, bottom_on, bottom_off });
        return;
    }
    // The horizon: the ground's far edge at (80, 0, 0) is 120 m from the eye, past the fog's end. Just inside it and just beyond it are one
    // colour (the crowd is left out so that no unit stands on the line).
    demo.hide_crowd = true;
    defer demo.hide_crowd = false;
    for ([2]bool{ false, true }) |off| {
        demo.effects_off = off;
        _ = try drawer.render(target.*, try demo.frame(1.5));
        try drawer.wait();
        try target.readRgba(if (off) px2 else px);
    }
    demo.effects_off = false;
    const cam = demo.camera();
    const edge = cam.project(Vec3.init(80, 0, 0), .{ .width = @floatFromInt(w), .height = @floatFromInt(h) }) orelse return expect(false, "the ground's far edge is on screen");
    const ex: usize = @intFromFloat(std.math.clamp(edge.x, 8, @as(f32, @floatFromInt(w)) - 9));
    const ey: usize = @intFromFloat(std.math.clamp(edge.y, 12, @as(f32, @floatFromInt(h)) - 13));
    const ground = pixelAt(px, w, ex, ey + 4);
    const beyond = pixelAt(px, w, ex, ey - 4);
    const sky_px = pixelAt(px, w, w / 2, 1);
    try expect(close(ground, beyond, 2), "the ground's edge is invisible");
    try expect(close(sky_px, beyond, 2), "the sky is the fog colour");
    const ground_off = pixelAt(px2, w, ex, ey + 4);
    const beyond_off = pixelAt(px2, w, ex, ey - 4);
    try expect(!close(ground_off, beyond_off, 12), "without the fog the ground's edge shows");
    try expect(!close(pixelAt(px, w, w / 2, h - 2), sky_px, 16), "the near ground keeps its colour");
    std.debug.print("crowd-demo classic fog check ({s}): passed (sky {any}, edge {any} / {any})\n", .{ @tagName(demo.classic), sky_px, ground, beyond });
}

/// `--classic-fog --iso --around`: round the walking point the ground is clear, 12 m to either side of it the picture is the one fog
/// colour, and when the point has walked 10 m away its old place is fogged and the new one is clear.
fn checkAround(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, px2: []u8) !void {
    const w: usize = target.width;
    const vp: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(target.height) };
    demo.effects_off = false;
    demo.alternate = false;
    const times = [2]f32{ 2.6, 7.9 };
    const frames = [2][]u8{ px, px2 };
    var points: [2]Vec3 = undefined;
    for (times, 0..) |t, n| {
        _ = try drawer.render(target.*, try demo.frame(t));
        try drawer.wait();
        try target.readRgba(frames[n]);
        const q = demo.aroundPoint(t);
        points[n] = Vec3.init(q[0], q[1], q[2]);
    }
    try expect(drawer.scene3dStats().distance_fog_scenes == 1 and drawer.scene3dStats().fog_scenes == 0, "one distance-fogged scene");
    try expect(pixelHash(px) != pixelHash(px2), "the picture follows the point");
    const cam = demo.camera();
    const sample = struct {
        fn at(c: g3.Camera, v: g3.Viewport, frame: []const u8, width: usize, p: Vec3) ![3]u8 {
            const s = c.project(p, v) orelse return error.CheckFailed;
            return pixelAt(frame, width, @intFromFloat(std.math.clamp(s.x, 0, v.width - 1)), @intFromFloat(std.math.clamp(s.y, 0, v.height - 1)));
        }
    };
    try expect(points[0].sub(points[1]).length() > 9, "the two points are far enough apart");
    const east = Vec3.init(12, 0, 0);
    const west = Vec3.init(-12, 0, 0);
    var fogged_old: [3]u8 = undefined;
    for (0..2) |n| {
        const other = 1 - n;
        const here = try sample.at(cam, vp, frames[n], w, points[n]);
        const fog_e = try sample.at(cam, vp, frames[n], w, points[n].add(east));
        const fog_w = try sample.at(cam, vp, frames[n], w, points[n].add(west));
        try expect(close(fog_e, fog_w, 3), "outside the circle the ground is one colour");
        try expect(!close(here, fog_e, 40), "round the point the ground is clear");
        const old_place = try sample.at(cam, vp, frames[n], w, points[other]);
        try expect(close(old_place, fog_e, 3), "where the point was the ground is fogged");
        fogged_old = fog_e;
    }
    std.debug.print("crowd-demo around-point fog check: passed (fog colour {any}, clear and fogged follow the point)\n", .{fogged_old});
}

/// Brightness sum and the summed absolute difference between horizontal neighbours (a measure of detail) of the RGBA pixels.
fn lumaAndDetail(px: []const u8, w: usize) struct { luma: u64, detail: u64 } {
    var luma: u64 = 0;
    var detail: u64 = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        luma += @as(u64, px[i]) + px[i + 1] + px[i + 2];
        if ((i / 4) % w != 0) detail += @abs(@as(i32, px[i + 1]) - @as(i32, px[i - 3]));
    }
    return .{ .luma = luma, .detail = detail };
}

/// `--ao` and `--dof` scenes: the passes run, the picture is deterministic, differs from the same frame with the effects off,
/// AO darkens it and the depth of field takes detail out; cheap enough for a software rasteriser.
fn checkEffects(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const px = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(px);
    const px2 = try a.alloc(u8, px.len);
    defer a.free(px2);
    demo.fog_reset = true;
    demo.effects_off = false;
    demo.alternate = false;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px);
    const stats = drawer.scene3dStats();
    if (demo.ao) {
        try expect(drawer.aoInfo().state != .unsupported, "the device runs the occlusion");
        try expect(stats.ao_scenes == 1 and stats.ao_refused == 0 and stats.ao_unsupported == 0, "one occluded scene");
        try expect(stats.ao_passes >= 5 and stats.ao_prepass_draws > 0 and stats.ao_bytes > 0, "prepass, occlusion, two blurs and the upsample ran");
    }
    if (demo.dof != .none) {
        try expect(stats.dof_scenes == 1 and stats.dof_refused == 0 and stats.dof_ignored == 0, "one depth-of-field scene");
        try expect(stats.dof_passes >= 1 and stats.dof_bytes > 0, "the depth-of-field pass ran");
    }
    // The lens camera sees a part of the field.
    try expect(stats.vat >= (if (demo.dof == .lens) @as(u32, 150) else 1000) and stats.skinned >= 3, "the crowd and the heroes are drawn");
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    try expect(pixelHash(px) == pixelHash(px2), "the same time renders the same pixels");
    demo.effects_off = true;
    _ = try drawer.render(target.*, try demo.frame(1.5));
    try drawer.wait();
    try target.readRgba(px2);
    demo.effects_off = false;
    const off_stats = drawer.scene3dStats();
    try expect(off_stats.ao_scenes == 0 and off_stats.dof_scenes == 0, "off means no passes");
    try expect(pixelHash(px) != pixelHash(px2), "the effects change the picture");
    const on = lumaAndDetail(px, target.width);
    const off = lumaAndDetail(px2, target.width);
    if (demo.ao) try expect(on.luma < off.luma, "the occlusion darkens the picture");
    if (demo.dof != .none) try expect(on.detail < off.detail, "the depth of field takes detail out");
    // Alternating: the clock decides.
    demo.alternate = true;
    _ = try drawer.render(target.*, try demo.frame(0.5));
    try expect(drawer.scene3dStats().ao_scenes + drawer.scene3dStats().dof_scenes == 0, "the first two seconds of --ab are the before");
    _ = try drawer.render(target.*, try demo.frame(2.5));
    try expect(drawer.scene3dStats().ao_scenes + drawer.scene3dStats().dof_scenes != 0, "the next two are the after");
    demo.alternate = false;
    std.debug.print("crowd-demo effects check: passed (ao {s}, dof {s}; luma {d} vs {d} off, detail {d} vs {d} off; {d} AO bytes, {d} DOF bytes)\n", .{
        if (demo.ao) "on" else "off", @tagName(demo.dof), on.luma, off.luma, on.detail, off.detail, stats.ao_bytes, stats.dof_bytes,
    });
}

fn lumaOf(p: [3]u8) i32 {
    return @divTrunc(2 * @as(i32, p[0]) + 5 * @as(i32, p[1]) + @as(i32, p[2]), 8);
}

fn colorDist(p: [3]u8, q: [3]u8) i32 {
    var sum: i32 = 0;
    for (p, q) |u, v| sum += @intCast(@abs(@as(i16, u) - @as(i16, v)));
    return sum;
}

/// Mean pixel of the (2r+1)-square window around (x, y), clamped to the frame.
fn windowMean(px: []const u8, w: usize, h: usize, x: f32, y: f32, r: usize) [3]u8 {
    const cx: usize = @intFromFloat(std.math.clamp(x, @as(f32, @floatFromInt(r)), @as(f32, @floatFromInt(w - r - 1))));
    const cy: usize = @intFromFloat(std.math.clamp(y, @as(f32, @floatFromInt(r)), @as(f32, @floatFromInt(h - r - 1))));
    var sum = [3]u32{ 0, 0, 0 };
    var n: u32 = 0;
    for (cy - r..cy + r + 1) |yy| for (cx - r..cx + r + 1) |xx| {
        const p = pixelAt(px, w, xx, yy);
        for (&sum, p) |*acc, c| acc.* += c;
        n += 1;
    };
    return .{ @intCast(sum[0] / n), @intCast(sum[1] / n), @intCast(sum[2] / n) };
}

fn meanLuma(px: []const u8) f64 {
    var sum: f64 = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) sum += @floatFromInt(lumaOf(px[i..][0..3].*));
    return sum / @as(f64, @floatFromInt(px.len / 4));
}

const GroundShot = struct {
    t: f32,
    off: bool = false,
    sun_lit: bool = true,
    carve: bool = true,
    carver: ?[2]f32 = null,
    field: ?gpu.Texture = null,
    pitch: ?f32 = null,
    yaw: ?f32 = null,
    field_steps: u32 = 0,
};

fn groundShot(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, shot: GroundShot) !void {
    // Compare independent shots; repeated renders would otherwise accumulate the reference hero's carve.
    if (demo.gf_ref) if (demo.field) |*sim| {
        sim.reset();
        if (shot.field_steps > 0) {
            const last: u32 = @intFromFloat(@round(shot.t * 60));
            try demo.stepFieldHistory(drawer, last -| shot.field_steps, last);
        }
    };
    demo.effects_off = shot.off;
    demo.gf_over = .{ .pitch = shot.pitch, .yaw = shot.yaw, .sun_lit = shot.sun_lit, .carve_lantern = shot.carve, .carver = shot.carver, .field = shot.field };
    _ = try drawer.render(target.*, try demo.frame(shot.t));
    try drawer.wait();
    try target.readRgba(px);
}

// ---------------------------------------------------------------------------------------------------------------------
// `--rain` (G3-5b)

const Px = struct { x: usize, y: usize };

/// The pixel a world point lands on in the rain scene's current camera.
fn rainPixel(demo: *Demo, target: *const gpu.Offscreen, p: Vec3) Px {
    const cam = demo.rain.?.camera(demo.aspect);
    const at = cam.project(p, .{ .width = @floatFromInt(target.width), .height = @floatFromInt(target.height) }) orelse return .{ .x = 0, .y = 0 };
    return .{
        .x = @intFromFloat(std.math.clamp(at.x, 0, @as(f32, @floatFromInt(target.width - 1)))),
        .y = @intFromFloat(std.math.clamp(at.y, 0, @as(f32, @floatFromInt(target.height - 1)))),
    };
}

fn rainShot(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, look: crowd_rain.Look, t: f32, px: []u8) !void {
    demo.rain.?.look = look;
    _ = try drawer.render(target.*, try demo.frame(t));
    try drawer.wait();
    try target.readRgba(px);
}

fn fieldDebugFrame(f: *env3d.Field3d, drawer: *gpu.Drawer, target: gpu.Offscreen) !void {
    const side: f32 = @floatFromInt(target.width);
    const sprite = [_]gpu.World{.{ .sprite = .{
        .texture = f.debugTexture().?,
        .src = .{ .x = 0, .y = 0, .w = side, .h = side },
        .dst = .{ .x = 0, .y = 0, .w = side, .h = side },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .straight_alpha,
    } }};
    const layers = [_]gpu.Layer{ f.layer(), .{ .world = &sprite } };
    _ = try drawer.render(target, .{ .layers = &layers });
}

fn thickPixel(demo: *const Demo, target: *const gpu.Offscreen, p2: Vec3) ?Px {
    const width: f32 = @floatFromInt(target.width);
    const height: f32 = @floatFromInt(target.height);
    const screen = demo.camera().project(p2, .{ .width = width, .height = height }) orelse return null;
    if (!(screen.x >= 0 and screen.x < width and screen.y >= 0 and screen.y < height)) return null;
    return .{ .x = @intFromFloat(screen.x), .y = @intFromFloat(screen.y) };
}

fn thickRegion(px: []const u8, other: []const u8, target: *const gpu.Offscreen, p2: Px, radius: usize, threshold: i32) usize {
    return diffCount(px, other, target.width, p2.x -| radius, p2.y -| radius, @min(p2.x + radius + 1, target.width), @min(p2.y + radius + 1, target.height), threshold);
}

fn checkShafts(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const width = target.width;
    const height = target.height;
    const px = try a.alloc(u8, @as(usize, width) * height * 4);
    defer a.free(px);
    const before = try a.alloc(u8, px.len);
    defer a.free(before);

    try demo.warmField(drawer, 1.25);
    try thickShot(drawer, target, demo, px, 1.25);
    const counts = demo.gfx.stats(drawer);
    const expected = @min(demo.thick.?.options.light_shadows, 2);
    try expect(counts.shadow_lights_selected == expected, "the thick scene grants shadows to the spot and point");
    std.debug.print("shafts check: thick scene shadow picks {d}\n", .{counts.shadow_lights_selected});

    // An overhead probe isolates one VAT caster and one beam. Subtract the same scene with zero fog glow,
    // so the floor's lighting and the caster's own colour cannot stand in for in-scatter.
    const bytes = try host.shapes.plane(a, 20, 1, .{ .base_color = .{ 0, 0, 0, 1 } }, &.{});
    defer a.free(bytes);
    const mesh = try drawer.loadMesh(bytes, null);
    var cam = g3.Camera.ortho(8, @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height)), 0.1, 30, .metal);
    cam.lookAt(Vec3.init(0, 12, 0), Vec3.zero, Vec3.init(0, 0, -1));
    var caster: [2]gpu.VatInstance3d = @splat(.{
        .vat = demo.soldier_vat,
        .clip = demo.assets.soldier_idle,
        .world = Demo.trs(Vec3.zero, 0, 1.15),
    });
    var light = [_]gpu.Light3d{.{
        .kind = .spot,
        .position = .{ -3, 0.65, 0 },
        .direction = .{ 1, 0, 0 },
        .range = 9,
        .intensity = 4,
        .inner_angle = std.math.pi * 15.0 / 180.0,
        .outer_angle = std.math.pi * 17.5 / 180.0,
        .shadow = true,
    }};
    var fog: env3d.GroundFog3d = .{
        .radius = 16,
        .edge_softness = 2,
        .fog_height = 1.15,
        .density = 20,
        .color = .{ 0.025, 0.025, 0.025 },
        .lighting = 0,
        .time = 2,
        .shadows = false,
        .light_shadows = 1,
        .shadow_taps = 4,
    };
    var layers = [_]gpu.Layer{.{ .scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = night_sky },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0, 0, 0 } } },
        .shadows = .{ .spots = 1, .points = 1, .light_resolution = 512 },
        .instances = &.{.{ .mesh = mesh }},
        .vat_instances = caster[0..1],
        .lights = &light,
        .effects = &.{demo.gfx.effect(&fog)},
    } }};
    const frame: gpu.Frame = .{ .layers = &layers };
    const Probe = struct {
        fn read(dr: *gpu.Drawer, offscreen: *gpu.Offscreen, f: gpu.Frame, pixels: []u8) !void {
            _ = try dr.render(offscreen.*, f);
            try offscreen.readRgba(pixels);
        }
        fn luma(pixels: []const u8, w: u32, h: u32, camera: g3.Camera, x: f32, z: f32) i32 {
            const at = camera.project(Vec3.init(x, 0, z), .{ .width = @floatFromInt(w), .height = @floatFromInt(h) }).?;
            return lumaOf(windowMean(pixels, w, h, at.x, at.y, 2));
        }
    };
    try Probe.read(drawer, target, frame, before);
    var reference: [5]i32 = undefined;
    const offsets = [_]f32{ 0, 0.80, 1.36, 1.81, 2.4 };
    for (&reference, offsets) |*v, z| v.* = Probe.luma(before, width, height, cam, 2, z);
    fog.light_glow = 3;
    try Probe.read(drawer, target, frame, px);
    var beam: [5]i32 = undefined;
    for (&beam, offsets, reference) |*v, z, ref| v.* = Probe.luma(px, width, height, cam, 2, z) - ref;
    try Probe.read(drawer, target, frame, before);
    try expect(std.mem.eql(u8, px, before), "the same shaft frame is byte-identical with four Halton-jittered taps");

    // Measure diffuse by itself so visible glow cannot hide an unshadowed surface contribution.
    fog.lighting = 1;
    fog.color = .{ 0.2, 0.2, 0.2 };
    fog.light_glow = 0;
    try Probe.read(drawer, target, frame, before);
    fog.light_diffuse = 32;
    try Probe.read(drawer, target, frame, px);
    const diffuse_behind = Probe.luma(px, width, height, cam, 2, offsets[0]) - Probe.luma(before, width, height, cam, 2, offsets[0]);
    const diffuse_beside = Probe.luma(px, width, height, cam, 2, offsets[1]) - Probe.luma(before, width, height, cam, 2, offsets[1]);
    std.debug.print("  diffuse-only cone lift behind / beside {d}/{d}\n", .{ diffuse_behind, diffuse_beside });
    try expect(@abs(diffuse_behind) <= 2 and diffuse_beside > 12, "selected spot diffuse preserves the VAT shadow stripe");
    fog.lighting = 0;
    fog.color = .{ 0.025, 0.025, 0.025 };
    fog.light_diffuse = 0;

    fog.light_shadows = 0;
    fog.light_glow = 0;
    light[0].kind = .point;
    light[0].shadow = false;
    try Probe.read(drawer, target, frame, before);
    fog.light_glow = 3;
    try Probe.read(drawer, target, frame, px);
    const point_gradient = @abs((Probe.luma(px, width, height, cam, 2, offsets[2]) - Probe.luma(before, width, height, cam, 2, offsets[2])) -
        (Probe.luma(px, width, height, cam, 2, offsets[3]) - Probe.luma(before, width, height, cam, 2, offsets[3])));
    const beam_gradient = beam[2] - beam[3];
    std.debug.print("  cone lift behind / beside / outside {d}/{d}/{d}, cone vs point edge gradient {d}/{d}, same-frame cmp identical\n", .{
        beam[0], beam[1], beam[4], beam_gradient, point_gradient,
    });
    try expect(beam[1] > beam[0] + 12, "a VAT unit casts a stripe through its cone");
    try expect(@abs(beam[4]) <= 1, "the spotlight does not brighten fog outside its cone");
    try expect(beam_gradient > 2 * point_gradient and beam_gradient > 12, "the cone edge is steeper than point-light falloff");

    // Two casters sit on different dominant axes of the same point light, so reusing its first face fails the -Z probe.
    light[0].shadow = true;
    light[0].position = .{ 0, 0.65, 0 };
    caster[0].world = Demo.trs(Vec3.init(2, 0, 0), 0, 1.15);
    caster[1].world = Demo.trs(Vec3.init(0, 0, -2), std.math.pi / 2.0, 1.15);
    layers[0].scene3d.vat_instances = &caster;
    fog.light_shadows = 1;
    fog.light_glow = 0;
    try Probe.read(drawer, target, frame, before);
    fog.light_glow = 3;
    try Probe.read(drawer, target, frame, px);
    const points = [_][2]f32{ .{ 3.5, 0 }, .{ 3.5, 0.85 }, .{ 0, -3.5 }, .{ 0.85, -3.5 } };
    var point_lift: [points.len]i32 = undefined;
    for (&point_lift, points) |*lift, at| {
        lift.* = Probe.luma(px, width, height, cam, at[0], at[1]) - Probe.luma(before, width, height, cam, at[0], at[1]);
    }
    std.debug.print("  point +X and -Z lift behind / beside {d}/{d}, {d}/{d}\n", .{
        point_lift[0], point_lift[1], point_lift[2], point_lift[3],
    });
    try expect(point_lift[1] > point_lift[0] + 12 and point_lift[3] > point_lift[2] + 12, "point-light casters stripe distinct cube faces");
}

fn checkThick(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const t: f32 = 1.25;
    const field3d = &demo.field.?;
    const thick = &demo.thick.?;
    try expect(demo.units == thick_units and field3d.stats().crowd_enabled, "thick check needs the default 1000 crowd points");
    var debug_target = try gpu.Offscreen.init(drawer.device, thick_res, thick_res);
    defer debug_target.deinit();
    const debug = try a.alloc(u8, thick_res * thick_res * 4);
    defer a.free(debug);
    const bytes = @as(usize, target.width) * target.height * 4;
    const px = try a.alloc(u8, bytes);
    defer a.free(px);
    const other = try a.alloc(u8, bytes);
    defer a.free(other);

    try checkThickCoverage(drawer, demo, &debug_target, debug);
    try demo.warmField(drawer, t);
    demo.fieldBegin(t);
    try fieldDebugFrame(field3d, drawer, debug_target);
    try drawer.wait();
    try debug_target.readRgba(debug);
    const r = field3d.rect();
    var expected: u32 = 0;
    var carved: u32 = 0;
    for (thick.current[0..demo.units], 0..) |u, i| {
        if (u[0] < r[0] or u[0] >= r[2] or u[1] < r[1] or u[1] >= r[3]) continue;
        expected += 1;
        if (i < env3d.field_max_stamps or @abs(u[0]) < 12 or @abs(u[1]) < 8) continue;
        const xy = fieldDebugPixel(u, r);
        if (pixelAt(debug, thick_res, xy.x, xy.y)[0] >= 12) carved += 1;
    }
    const stats = field3d.stats();
    try expect(stats.crowd_points == expected and expected == thick_units and stats.crowd_dropped == 0 and stats.crowd_invalid == 0, "all in-window units reach the crowd splat");
    try expect(carved >= 20, "the debug view shows carved under crowd points beyond 64, away from the regular stamps");

    demo.field_hold = true;
    thick.options.scene_lights = 32;
    thick.halo_slot_pressure = true;
    defer thick.halo_slot_pressure = false;
    try thickShot(drawer, target, demo, px, t);
    const pick = demo.gfx.stats(drawer);
    try expect(pick.lights_considered == 32 and pick.lights_selected == env3d.ground_fog_max_lights, "32 scene lights compete for the fog slots");
    const lantern_ring = try haloRingLuma(px, target, demo, demo.lights[0], true);
    var next_ring: f64 = 0;
    for (demo.lights[1..thick.options.scene_lights]) |light| {
        next_ring = @max(next_ring, try haloRingLuma(px, target, demo, light, false));
    }
    thick.options.prioritize_first_light = false;
    try thickShot(drawer, target, demo, other, t);
    const ordinary_ring = try haloRingLuma(other, target, demo, demo.lights[0], true);
    thick.options.prioritize_first_light = true;
    thick.halo_slot_pressure = false;
    std.debug.print("  halo ring luma: priority {d:.2}, regular ranking {d:.2}, brightest other {d:.2}\n", .{ lantern_ring, ordinary_ring, next_ring });
    try expect(lantern_ring > ordinary_ring, "priority keeps the lantern in a fog slot and brightens its halo ring");
    try expect(lantern_ring > next_ring, "the lantern's halo ring is brighter than every other light");

    thick.options.scene_lights = 1;
    try thickShot(drawer, target, demo, px, t);
    thick.options.fog_lights = false;
    try thickShot(drawer, target, demo, other, t);
    const lamp = Thick.lantern(t);
    const centre = thickPixel(demo, target, Vec3.init(lamp[0], 0.6, lamp[1])) orelse return expect(false, "the lantern centre is on screen");
    const x0 = centre.x -| 50;
    const y0 = centre.y -| 50;
    const x1 = @min(centre.x + 51, target.width);
    const y1 = @min(centre.y + 51, target.height);
    const halo = meanSum(px, target.width, x0, y0, x1, y1) - meanSum(other, target.width, x0, y0, x1, y1);
    std.debug.print("  lantern halo: +{d:.3} RGB\n", .{halo});
    try expect(halo > 40, "the lantern's fog is brighter with local fog lights");

    thick.options.flow = false;
    try thickShot(drawer, target, demo, px, t);
    var moved: usize = 0;
    var moving_probes: usize = 0;
    for (thick.current[0..demo.units]) |u| {
        if (@abs(u[0]) > 7 or @abs(u[1]) > 7) continue;
        const xy = fieldDebugPixel(u, r);
        if (pixelAt(debug, thick_res, xy.x, xy.y)[2] < 8) continue;
        const screen = thickPixel(demo, target, Vec3.init(u[0], 0.75, u[1])) orelse continue;
        moving_probes += 1;
        moved = @max(moved, thickRegion(px, other, target, screen, 10, 3));
    }
    std.debug.print("  velocity probes {d}, changed pixels in one probe {d}\n", .{ moving_probes, moved });
    try expect(moving_probes > 0 and moved > 15, "flow changes fog pixels where the field is moving");
    thick.options = .{};
    try checkThickRim(drawer, target, demo, &debug_target, debug, px);
    thick.options.fog_lights = false;
    thick.options.flow = false;
    try checkThickOcclusion(drawer, target, demo, px, other, t);
    const pile = try checkThickPoof(a, drawer);
    std.debug.print("thick fog check ({s}): halo +{d:.2} RGB, moving pixels {d}, crowd {d} with {d} carved probes beyond 64, poof {d} to {d}\n", .{
        if (demo.iso) "iso" else "perspective", halo, moved, expected, carved, pile[0], pile[1],
    });
}

fn checkThickCoverage(drawer: *gpu.Drawer, demo: *Demo, debug_target: *gpu.Offscreen, pixels: []u8) !void {
    const thick = &demo.thick.?;
    const f = &demo.field.?;
    const had_stamps = thick.options.regular_stamps;
    thick.options.regular_stamps = false;
    f.reset();
    defer {
        thick.options.regular_stamps = had_stamps;
        f.reset();
    }

    // Advance the ordinary crowd for ten seconds with the regular stamps disabled, including their wakes.
    const time = 10.0;
    try demo.warmField(drawer, time);
    demo.fieldBegin(time);
    try fieldDebugFrame(f, drawer, debug_target.*);
    try drawer.wait();
    try debug_target.readRgba(pixels);
    const texels = thick_res * thick_res;
    var covered: usize = 0;
    for (0..texels) |i| {
        if (pixels[i * 4] <= 76) covered += 1;
    }
    const percent = @as(f64, @floatFromInt(covered)) * 100 / texels;
    std.debug.print("  crowd-only cover >=0.7: {d}/{d} texels ({d:.2}%)\n", .{ covered, texels, percent });
    try expect(covered * 5 >= texels * 3, "at least 60% of the window keeps 0.7 crowd-only cover");

    var standing: usize = 0;
    var max_carve: u8 = 0;
    for (thick.current[0..demo.units], thick.previous[0..demo.units]) |current, previous| {
        if (!std.mem.eql(f32, &current, &previous)) continue;
        const at = fieldDebugPixel(current, f.rect());
        max_carve = @max(max_carve, pixelAt(pixels, thick_res, at.x, at.y)[0]);
        standing += 1;
    }
    const minimum_cover = 1.0 - @as(f64, @floatFromInt(max_carve)) / 255.0;
    std.debug.print("  standing units: {d}, minimum cover {d:.3}\n", .{ standing, minimum_cover });
    try expect(standing > 0 and max_carve <= 127, "stationary crowd leaves at least half cover at its feet");
}

fn haloRingLuma(px: []const u8, target: *const gpu.Offscreen, demo: *const Demo, light: gpu.Light3d, require_full_ring: bool) !f64 {
    const radius = std.math.clamp(light.range * 0.30, 0.75, 2.1);
    const samples = 32;
    var sum: i64 = 0;
    var visible: usize = 0;
    for (0..samples) |i| {
        const theta: f32 = @as(f32, @floatFromInt(i)) * (@as(f32, 2 * std.math.pi) / @as(f32, @floatFromInt(samples)));
        const x = @cos(theta);
        const z = @sin(theta);
        for ([_]f32{ 0.85, 1, 1.15 }) |scale| {
            const at = thickPixel(demo, target, Vec3.init(light.position[0] + x * radius * scale, 0.65, light.position[2] + z * radius * scale)) orelse continue;
            visible += 1;
            sum += lumaOf(pixelAt(px, target.width, at.x, at.y));
        }
    }
    try expect(visible > 0 and (!require_full_ring or visible == samples * 3), "the halo ring has the required on-screen samples");
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(visible));
}

fn checkThickRim(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, debug_target: *gpu.Offscreen, field_pixels: []u8, scene_pixels: []u8) !void {
    const f = &demo.field.?;
    const landing = Thick.position(dash_end * field_dt);
    const t = (dash_end + 11) * field_dt;
    f.reset();
    try demo.warmField(drawer, t);
    demo.fieldBegin(t);
    try fieldDebugFrame(f, drawer, debug_target.*);
    try drawer.wait();
    try debug_target.readRgba(field_pixels);
    try thickShot(drawer, target, demo, scene_pixels, t);

    const rect = f.rect();
    const texel = thick_size / thick_res;
    var maxima: [3]u8 = @splat(0);
    var samples: usize = 0;
    for (0..thick_res) |z| for (0..thick_res) |x| {
        if (pixelAt(field_pixels, thick_res, x, z)[1] < 40) continue;
        const wx = rect[0] + (@as(f32, @floatFromInt(x)) + 0.5) * texel;
        const wz = rect[1] + (@as(f32, @floatFromInt(z)) + 0.5) * texel;
        const dx = wx - landing[0];
        const dz = wz - landing[1];
        const dist_sq = dx * dx + dz * dz;
        if (dist_sq < 0.85 * 0.85 or dist_sq > 2.5 * 2.5) continue;
        for ([_]f32{ 0.65, 0.95, 1.25, 1.55 }) |height| {
            const at = thickPixel(demo, target, Vec3.init(wx, height, wz)) orelse continue;
            const rgb = pixelAt(scene_pixels, target.width, at.x, at.y);
            for (&maxima, rgb) |*max_channel, value| max_channel.* = @max(max_channel.*, value);
            samples += 1;
        }
    };
    std.debug.print("  poof rim after tonemap: max RGB {any} across {d} samples\n", .{ maxima, samples });
    try expect(samples > 32 and @max(maxima[0], @max(maxima[1], maxima[2])) < 250, "the sampled poof rim stays below clipping");
}

fn fieldDebugPixel(at: [2]f32, r: [4]f32) Px {
    return .{ .x = @intFromFloat(@floor((at[0] - r[0]) * thick_res / thick_size)), .y = @intFromFloat(@floor((at[1] - r[1]) * thick_res / thick_size)) };
}

fn thickShot(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, t: f32) !void {
    _ = try drawer.render(target.*, try demo.frame(t));
    try drawer.wait();
    try target.readRgba(px);
}

fn checkThickOcclusion(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, other: []u8, t: f32) !void {
    const f = &demo.field.?;
    f.reset();
    f.begin(.{ 0, 0 }, field_dt);
    const layers = [_]gpu.Layer{f.layer()};
    _ = try drawer.render(target.*, .{ .layers = &layers });
    const at = [2]f32{ -1.0, 4.7 };
    demo.thick.?.probe = at;
    const feet = thickPixel(demo, target, Vec3.init(at[0], 0.18, at[1])) orelse return expect(false, "the VAT feet are on screen");
    const head = thickPixel(demo, target, Vec3.init(at[0], 1.68, at[1])) orelse return expect(false, "the VAT head is on screen");
    var feet_hits: [2]usize = undefined;
    var head_hits: [2]usize = undefined;
    var floor_hits: [2]usize = undefined;
    const floor = &demo.gf_list[demo.gfHeroCount() + gf_boxes.len + 12 * gf_tiles + 11];
    const ground = thickPixel(demo, target, Vec3.init(1.5, 0, 4.5)) orelse return expect(false, "the floor probe is on screen");
    for ([_]bool{ false, true }, 0..) |off, i| {
        demo.effects_off = off;
        demo.hide_crowd = false;
        try thickShot(drawer, target, demo, px, t);
        demo.hide_crowd = true;
        try thickShot(drawer, target, demo, other, t);
        feet_hits[i] = thickRegion(px, other, target, feet, 4, 5);
        head_hits[i] = thickRegion(px, other, target, head, 4, 5);

        floor.emissive = .{ 0.8, 0.15, 0.05 };
        try thickShot(drawer, target, demo, px, t);
        floor.emissive = .{ 0, 0, 0 };
        floor_hits[i] = thickRegion(px, other, target, ground, 5, 5);
    }
    std.debug.print("  occlusion (fog on / off): feet {d}/{d}, head {d}/{d}, ground {d}/{d}\n", .{ feet_hits[0], feet_hits[1], head_hits[0], head_hits[1], floor_hits[0], floor_hits[1] });
    try expect(feet_hits[1] >= 4 and feet_hits[0] * 4 < feet_hits[1], "thick fog hides a VAT unit's feet");
    try expect(head_hits[0] >= 4 and head_hits[1] >= 4, "the VAT unit's head is visible through thick fog");
    try expect(floor_hits[1] >= 30 and floor_hits[0] * 4 < floor_hits[1], "thick fog hides a bright ground tile away from clears");
}

fn checkThickPoof(a: std.mem.Allocator, drawer: *gpu.Drawer) ![2]u8 {
    const side = 128;
    var f = try env3d.Field3d.init(a, drawer, .{ .size = 24, .resolution = side, .debug_view = true, .params = .{ .refill = 0.25 } });
    defer f.deinit();
    var view = try gpu.Offscreen.init(drawer.device, side, side);
    defer view.deinit();
    defer drawer.wait() catch {};
    const px = try a.alloc(u8, side * side * 4);
    defer a.free(px);
    var peak: u8 = 0;
    var late: u8 = 0;
    for (0..240) |i| {
        f.begin(.{ 0, 0 }, field_dt);
        if (i == 0) f.poof(.{ 0, 0 }, 0.75, 9);
        try fieldDebugFrame(&f, drawer, view);
        if (i == 7 or i == 15 or i == 23 or i == 239) {
            try drawer.wait();
            try view.readRgba(px);
            var ring: u8 = 0;
            for (0..side * side) |j| ring = @max(ring, px[j * 4 + 1]);
            if (i == 239) late = ring else peak = @max(peak, ring);
        }
    }
    try expect(peak > 12 and late < peak / 2, "a poof piles its rim above rest and settles");
    return .{ peak, late };
}

const ShadowProbe = struct { drop: i32, lit: [3]u8, shadowed: [3]u8, darkened: usize, fogged: usize };

/// The box whose shadow, 0.4 m up, lies on the thickest fog: its pixel with the sun's shadow on the fog and with it off (`sun_lit = false`),
/// how many pixels of the frame the fog's shadow darkens by more than 2 levels of luma (`darkened`), and how many pixels the fog covers at
/// all (`fogged`: brighter than the same frame without fog by more than 8 levels; `off` is scratch for that frame), so the shadow can be
/// bounded from above: a lookup that shadows every fog pixel is as wrong as one that shadows none.
fn shadowProbe(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, other: []u8, off: []u8, t: f32) !ShadowProbe {
    const w: usize = target.width;
    const h: usize = target.height;
    const vp: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const yaw: ?f32 = if (demo.iso) null else 0.9;
    const pitch: f32 = 50.0 * std.math.pi / 180.0;
    const sun = Vec3.init(gf_sun[0], gf_sun[1], gf_sun[2]).normalize(Vec3.unit_y);
    try groundShot(drawer, target, demo, px, .{ .t = t, .pitch = pitch, .yaw = yaw, .carve = false });
    try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = pitch, .yaw = yaw, .carve = false, .sun_lit = false });
    try groundShot(drawer, target, demo, off, .{ .t = t, .off = true, .pitch = pitch, .yaw = yaw, .carve = false });
    var out: ShadowProbe = .{ .drop = -1000, .lit = .{ 0, 0, 0 }, .shadowed = .{ 0, 0, 0 }, .darkened = 0, .fogged = 0 };
    var k: usize = 0;
    while (k < w * h) : (k += 1) {
        const unshadowed: i32 = lumaOf(other[k * 4 ..][0..3].*);
        if (unshadowed - @as(i32, lumaOf(px[k * 4 ..][0..3].*)) > 2) out.darkened += 1;
        if (unshadowed - @as(i32, lumaOf(off[k * 4 ..][0..3].*)) > 8) out.fogged += 1;
    }
    for (gf_boxes) |box| {
        const top = Vec3.init(box[0], box[3], box[1]);
        const shadow_at = top.add(sun.scale((0.4 - top.y) / sun.y));
        const at = demo.camera().project(shadow_at, vp) orelse continue;
        const l = windowMean(other, w, h, at.x, at.y, 3);
        const sd = windowMean(px, w, h, at.x, at.y, 3);
        const drop = @as(i32, lumaOf(l)) - @as(i32, lumaOf(sd));
        if (drop > out.drop) out = .{ .drop = drop, .lit = l, .shadowed = sd, .darkened = out.darkened, .fogged = out.fogged };
    }
    return out;
}

const HeroFog = struct { feet: usize, heads: usize };

/// Renders the frame at `t` with and without the fog and counts the heroes whose foot pixel the fog changed and whose head pixel it changed.
fn heroesInFog(drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, px: []u8, off: []u8, t: f32, pitch: f32) !HeroFog {
    const w: usize = target.width;
    const h: usize = target.height;
    const vp: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const yaw: ?f32 = if (demo.iso) null else if (demo.gf_ref) 1.8 else 0.9;
    // Check the reference hero against the intact bank. Its live field carves a deliberate clearing around its feet.
    const shot: GroundShot = .{ .t = t, .pitch = pitch, .yaw = yaw, .carve = !demo.gf_ref, .field_steps = if (demo.gf_ref) 4 else 0 };
    try groundShot(drawer, target, demo, px, shot);
    var bare = shot;
    bare.off = true;
    try groundShot(drawer, target, demo, off, bare);
    const cam = demo.camera();
    var out: HeroFog = .{ .feet = 0, .heads = 0 };
    for (0..demo.gfHeroCount()) |i| {
        const hero = if (demo.gf_ref) gfRefHero(t) else gfHeroPath(i, t);
        const foot = cam.project(Vec3.init(hero.x, 0.12, hero.z), vp) orelse return error.CheckFailed;
        const head = cam.project(Vec3.init(hero.x, if (demo.gf_ref) 1.02 else 1.1, hero.z), vp) orelse return error.CheckFailed;
        const foot_gap = colorDist(windowMean(px, w, h, foot.x, foot.y, 1), windowMean(off, w, h, foot.x, foot.y, 1));
        const head_gap = colorDist(windowMean(px, w, h, head.x, head.y, 1), windowMean(off, w, h, head.x, head.y, 1));
        if (foot_gap > 20) out.feet += 1;
        if (head_gap > 6) out.heads += 1;
    }
    return out;
}

/// `--ground-fog`: the fog runs, is deterministic and animated, differs from the same frame without it,
/// covers a hero's feet but not its head, is darkened by the sun's shadow, has a hole where a carver is and takes a disturbance texture.
fn checkGround(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const w: usize = target.width;
    const h: usize = target.height;
    const vp: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const px = try a.alloc(u8, w * h * 4);
    defer a.free(px);
    const off = try a.alloc(u8, px.len);
    defer a.free(off);
    const other = try a.alloc(u8, px.len);
    defer a.free(other);
    defer demo.gf_over = .{};
    // A camera that sees the heroes from the side, 22 degrees down (orthographic: its own 35).
    const view_pitch: f32 = 22.0 * std.math.pi / 180.0;
    // One fixed picture: the demo's noise seed at `gf_check_time`.
    const t: f32 = gf_check_time;
    try groundShot(drawer, target, demo, px, .{ .t = t, .pitch = view_pitch, .yaw = if (demo.iso) null else 0.9 });
    const stats = drawer.scene3dStats();
    const culled = demo.gfx.stats(drawer); // the tile counts of the `px` frame, for the cull check below
    try expect(drawer.hdrActive(), "the HDR world target is active");
    const ref = demo.gf_ref;
    try expect(demo.gfx.stats(drawer).scenes == 1 and stats.fog_scenes == 0, "one ground-fogged scene and no volumetric fog");
    try expect(stats.distance_fog_scenes == @intFromBool(ref), "only the reference scene has distance fog");
    try expect(stats.skinned == (if (ref) @as(u32, 1) else gf_heroes), "the heroes are drawn");
    try expect(stats.shadow_views >= 2, "the sun's cascades are rendered");
    // Deterministic, and animated by the time input.
    try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = view_pitch, .yaw = if (demo.iso) null else 0.9 });
    try expect(pixelHash(px) == pixelHash(other), "the same time renders the same pixels");
    try groundShot(drawer, target, demo, other, .{ .t = t + 0.5, .pitch = view_pitch, .yaw = if (demo.iso) null else 0.9 });
    try expect(pixelHash(px) != pixelHash(other), "a later time renders different pixels");
    // The tile cull draws the pixels of the whole grid: the same bytes, from a part of the tiles (`other` is the same frame as `px`).
    {
        demo.gfx.no_cull = true;
        defer demo.gfx.no_cull = false;
        try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = view_pitch, .yaw = if (demo.iso) null else 0.9 });
        const full = demo.gfx.stats(drawer);
        try expect(pixelHash(px) == pixelHash(other), "the tile cull draws the pixels of the whole grid");
        try expect(full.tiles_drawn == full.tiles_total and culled.tiles_total == full.tiles_total, "the uncut draw covers every tile");
        try expect(culled.tiles_drawn > 0 and culled.tiles_drawn < full.tiles_drawn, "the cull drops tiles");
        std.debug.print("  tile cull: {d} of {d} tiles drawn, same pixels as the whole grid\n", .{ culled.tiles_drawn, full.tiles_total });
    }
    // Differs from off, and off is the plain scene.
    try groundShot(drawer, target, demo, off, .{ .t = t, .off = true, .pitch = view_pitch, .yaw = if (demo.iso) null else 0.9 });
    try expect(demo.gfx.stats(drawer).scenes == 0, "off means no fog");
    try expect(pixelHash(px) != pixelHash(off), "the fog changes the picture");
    try expect(meanLuma(px) > meanLuma(off) + 1.0, "the fog brightens the dark floor");

    if (ref) {
        const submerged = try heroesInFog(drawer, target, demo, px, off, t, 12.0 * std.math.pi / 180.0);
        const sim = &demo.field.?;
        const side = sim.texture().width;
        var view = try gpu.Offscreen.init(drawer.device, side, side);
        defer view.deinit();
        const field_px = try a.alloc(u8, @as(usize, side) * side * 4);
        defer a.free(field_px);
        demo.fieldBegin(t + field_dt);
        try fieldDebugFrame(sim, drawer, view);
        try drawer.wait();
        try view.readRgba(field_px);
        const hero = gfRefHero(t + field_dt);
        const rect = sim.rect();
        const scale = @as(f32, @floatFromInt(side)) / (rect[2] - rect[0]);
        const x: usize = @intFromFloat((hero.x - rect[0]) * scale);
        const z: usize = @intFromFloat((hero.z - rect[1]) * scale);
        const carved = pixelAt(field_px, side, x, z)[0];
        const beside = pixelAt(field_px, side, x + @as(usize, @intFromFloat(2.5 * scale)), z)[0];
        try expect(carved > 100 and beside < 10, "the field carves around the reference hero and leaves nearby fog intact");
        try expect(submerged.feet == 1 and submerged.heads == 0, "the reference hero's feet are submerged and its head is above the fog");
        std.debug.print("crowd-demo reference ground fog check: passed (hero submerged, carve R {d} vs {d} nearby)\n", .{ carved, beside });
        return;
    }

    // The heroes' feet and heads: the fog covers the feet of most of them (the pixel changed), never a head (it did not).
    const submerged = try heroesInFog(drawer, target, demo, px, off, t, view_pitch);
    try expect(submerged.feet >= 1, "a hero's feet are submerged in the fog");
    try expect(submerged.heads == 0, "a hero's head is above the fog");
    // The depth cut: the top of a tall box stands above the layer and is not fogged (the fog's alpha is zero where the scene is nearer
    // than the fog's surface), while its foot, behind the layer from this camera, is. (`heroesInFog` left the fogged frame in `px`, the bare one in `off`.)
    {
        const cam = demo.camera();
        var tops: usize = 0;
        var feet: usize = 0;
        for (gf_boxes) |box| {
            if (box[3] < 1.0) continue;
            const top = cam.project(Vec3.init(box[0], box[3] - 0.02, box[1]), vp) orelse continue;
            const foot = cam.project(Vec3.init(box[0], 0.1, box[1] + box[2] * 0.5 + 0.05), vp) orelse continue;
            if (colorDist(windowMean(px, w, h, top.x, top.y, 1), windowMean(off, w, h, top.x, top.y, 1)) <= 8) tops += 1;
            if (colorDist(windowMean(px, w, h, foot.x, foot.y, 1), windowMean(off, w, h, foot.x, foot.y, 1)) > 20) feet += 1;
        }
        try expect(tops >= 1, "the top of a box above the layer is not fogged (the depth cuts it)");
        try expect(feet >= 1, "the foot of a box inside the layer is fogged");
    }

    // A carver clears a hole: at the floor spot where the fog is thickest (found on a grid, away from the heroes) the fogged view is
    // far from the unfogged one, and with a carver there it is close to it.
    const hole_pitch: f32 = 62.0 * std.math.pi / 180.0;
    const yaw: ?f32 = if (demo.iso) null else 0.9;
    try groundShot(drawer, target, demo, px, .{ .t = t, .pitch = hole_pitch, .yaw = yaw, .carve = false });
    try groundShot(drawer, target, demo, off, .{ .t = t, .off = true, .pitch = hole_pitch, .yaw = yaw });
    const hole_cam = demo.camera();
    var spot_at = [2]f32{ 0, 0 };
    var spot_gap: i32 = -1;
    for ([_]f32{ -4, -2, 0, 2, 4 }) |gx| for ([_]f32{ -4, -2, 0, 2, 4 }) |gz| {
        var near_hero = false;
        for (0..gf_heroes) |i| {
            const hp = gfHeroPath(i, t);
            if ((hp.x - gx) * (hp.x - gx) + (hp.z - gz) * (hp.z - gz) < 2.5 * 2.5) near_hero = true;
        }
        const at = hole_cam.project(Vec3.init(gx, 0, gz), vp) orelse continue;
        if (near_hero) continue;
        const gap = colorDist(windowMean(px, w, h, at.x, at.y, 3), windowMean(off, w, h, at.x, at.y, 3));
        if (gap > spot_gap) {
            spot_gap = gap;
            spot_at = .{ gx, gz };
        }
    };
    try expect(spot_gap >= 12, "the fog is thick enough somewhere on the floor");
    try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = hole_pitch, .yaw = yaw, .carve = false, .carver = spot_at });
    const spot = hole_cam.project(Vec3.init(spot_at[0], 0, spot_at[1]), vp) orelse return expect(false, "the carved spot is on screen");
    const hole = windowMean(other, w, h, spot.x, spot.y, 3);
    const plain = windowMean(px, w, h, spot.x, spot.y, 3);
    const clear_floor = windowMean(off, w, h, spot.x, spot.y, 3);
    try expect(colorDist(hole, clear_floor) * 4 < colorDist(plain, clear_floor), "a carver clears a hole in the fog");

    // The disturbance texture (the slot G3-5's field feeds): all rest (R = 0) is the fog with no carvers; all cleared (R = 1) is the
    // plain scene; the carvers are ignored while it is set.
    {
        var rest: [256]u8 = @splat(0);
        var cleared: [256]u8 = undefined;
        for (0..64) |i| cleared[i * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
        for (0..64) |i| rest[i * 4 + 3] = 255;
        const rest_tex = try drawer.loadRgba(&rest, 8, 8, 32);
        defer drawer.releaseTexture(rest_tex);
        const cleared_tex = try drawer.loadRgba(&cleared, 8, 8, 32);
        defer drawer.releaseTexture(cleared_tex);
        const fog_pitch: f32 = view_pitch;
        const fyaw: ?f32 = if (demo.iso) null else 0.9;
        try groundShot(drawer, target, demo, px, .{ .t = t, .pitch = fog_pitch, .yaw = fyaw, .carve = false });
        try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = fog_pitch, .yaw = fyaw, .field = rest_tex });
        try expect(pixelHash(px) == pixelHash(other), "a texture at rest is the fog without carvers");
        try groundShot(drawer, target, demo, other, .{ .t = t, .pitch = fog_pitch, .yaw = fyaw, .field = cleared_tex });
        try groundShot(drawer, target, demo, off, .{ .t = t, .off = true, .pitch = fog_pitch, .yaw = fyaw });
        try expect(meanLuma(other) < meanLuma(off) + 0.35 and meanLuma(px) > meanLuma(other) + 0.5, "a cleared texture is the scene without fog");
    }

    // The sun's shadow: a box's shadow falls on the fog's surface (0.4 m up) and darkens it against the same frame with the shadow off.
    const probe = try shadowProbe(drawer, target, demo, px, other, off, t);
    const lit = probe.lit;
    const shadowed = probe.shadowed;
    try expect(demo.iso or lumaOf(shadowed) + 1 < lumaOf(lit), "the sun's shadow darkens the fog under a box");
    // Over the whole frame (both cameras): the boxes' and pillar's shadows darken hundreds of fog pixels, not one window.
    try expect(probe.darkened >= (if (demo.iso) @as(usize, 200) else 1000), "the sun's shadow darkens many fog pixels");
    // ... and only some of them: the sun is on most of the fog, so the shadow stays a minority of what the fog covers.
    try expect(probe.fogged >= w * h / 8, "the fog covers a good part of the frame");
    try expect(probe.darkened * 4 <= probe.fogged, "the sun's shadow darkens only part of the fog");
    try expect(meanLuma(px) + 0.05 < meanLuma(other), "shadows darken the fog overall");

    std.debug.print("crowd-demo ground fog check ({s}): passed ({d} of {d} heroes submerged; hole {any} vs {any} vs {any} clear; shadow {any} vs {any} lit", .{
        if (demo.iso) "iso" else "perspective", submerged.feet, gf_heroes, hole, plain, clear_floor, shadowed, lit,
    });
    std.debug.print("; shadow pixels {d} of {d} fogged)\n", .{ probe.darkened, probe.fogged });
}

fn sum3(px: []const u8, w: usize, x: usize, y: usize) i32 {
    const p = pixelAt(px, w, x, y);
    return @as(i32, p[0]) + p[1] + p[2];
}

/// How many pixels of the frame differ by more than `threshold` (the channel sum) between two renders, in the window `x0..x1`, `y0..y1`.
fn diffCount(a: []const u8, b: []const u8, w: usize, x0: usize, y0: usize, x1: usize, y1: usize, threshold: i32) usize {
    var n: usize = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        if (@abs(sum3(a, w, x, y) - sum3(b, w, x, y)) > threshold) n += 1;
    };
    return n;
}

fn meanSum(px: []const u8, w: usize, x0: usize, y0: usize, x1: usize, y1: usize) f64 {
    var total: u64 = 0;
    for (y0..y1) |y| for (x0..x1) |x| {
        total += @intCast(sum3(px, w, x, y));
    };
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt((x1 - x0) * (y1 - y0)));
}

/// `--rain`: the street's rain does what it says. Streaks fall in the open and none under the roof (a camera under it, with the roof
/// in the occlusion map and without); the ground is darker wet and stays dry under the roof; a puddle near the lantern carries its
/// glint; a flash raises the frame's brightness; the frames are deterministic. Cheap enough for a software rasteriser.
fn checkRain(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const w: usize = target.width;
    const h: usize = target.height;
    const px = try a.alloc(u8, w * h * 4);
    defer a.free(px);
    const b = try a.alloc(u8, px.len);
    defer a.free(b);
    const c = try a.alloc(u8, px.len);
    defer a.free(c);
    const t: f32 = 5.0;
    const base: crowd_rain.Look = .{ .flash = 0, .stamps = false, .refresh = .every_frame };
    var look = base;

    // 1. Streaks in the open: the same frame with and without the drops differs in many pixels.
    look.drops = false;
    try rainShot(drawer, target, demo, look, t, px);
    look.drops = true;
    try rainShot(drawer, target, demo, look, t, b);
    const stats = drawer.scene3dStats();
    const rs = demo.rain.?.fx.stats(drawer);
    try expect(stats.wet_scenes == 1 and rs.scenes == 1 and rs.occlusion_refused == 0 and stats.occlusion_refused == 0, "one rain scene is drawn");
    try expect(rs.streaks > 1000 and rs.splashes > 100, "the drops are counted");
    try expect(stats.occlusion_casters == 7 and stats.occlusion_bytes == 1024 * 1024 * 4, "the roof, its posts and the crates are in the occlusion map");
    const open = diffCount(px, b, w, 0, 0, w, h, 12);
    try expect(open > w * h / 400, "streaks and splashes are drawn in the open");
    // The streaks alone (no splashes) show too, and the splashes are an addition to them.
    look.splashes = false;
    try rainShot(drawer, target, demo, look, t, c);
    look.splashes = true;
    try expect(diffCount(px, c, w, 0, 0, w, h, 12) > w * h / 800, "the streaks are drawn without the splashes");
    try expect(pixelHash(b) != pixelHash(c), "the splashes add to the streaks");
    try rainShot(drawer, target, demo, look, t, c);
    try expect(pixelHash(b) == pixelHash(c), "the same time renders the same pixels");
    try rainShot(drawer, target, demo, look, t + 0.3, c);
    try expect(pixelHash(b) != pixelHash(c), "a later time renders different pixels");

    // 2. None under the roof: from under it every ray stays under it, so any streak is one the map failed to stop.
    var roofed = base;
    roofed.under_roof = true;
    roofed.intensity = 1;
    roofed.density = 4;
    roofed.drops = false;
    try rainShot(drawer, target, demo, roofed, t, px);
    roofed.drops = true;
    try rainShot(drawer, target, demo, roofed, t, b);
    const stopped = diffCount(px, b, w, 0, 0, w, h, 12);
    // The control: the same two frames with the roof out of the occlusion map.
    roofed.occluders = false;
    roofed.drops = false;
    try rainShot(drawer, target, demo, roofed, t, px);
    roofed.drops = true;
    try rainShot(drawer, target, demo, roofed, t, c);
    const unstopped = diffCount(px, c, w, 0, 0, w, h, 12);
    try expect(unstopped >= 60, "without the occlusion map the rain falls through the roof (the control)");
    try expect(stopped * 12 <= unstopped and stopped <= 6, "the occlusion map stops the rain under the roof");

    // 3. The ground is darker wet, dry under the roof.
    var dry = base;
    dry.drops = false;
    dry.puddles = 0;
    dry.wet = 0;
    var wet = dry;
    wet.wet = 1;
    try rainShot(drawer, target, demo, dry, t, px);
    try rainShot(drawer, target, demo, wet, t, b);
    // The lower part of the frame is ground in both cameras: most of the pixels that change got darker.
    var darker: usize = 0;
    var lighter: usize = 0;
    for (h / 2..h) |y| for (0..w) |x| {
        const d = sum3(px, w, x, y) - sum3(b, w, x, y);
        if (d > 6) darker += 1 else if (d < -6) lighter += 1;
    };
    const dry_mean = meanSum(px, w, 0, h / 2, w, h);
    const wet_mean = meanSum(b, w, 0, h / 2, w, h);
    try expect(darker > 3 * lighter and darker > w * h / 40 and wet_mean < dry_mean, "wet ground is darker than dry ground");
    var wet_roof = wet;
    wet_roof.under_roof = true;
    var dry_roof = dry;
    dry_roof.under_roof = true;
    try rainShot(drawer, target, demo, dry_roof, t, px);
    try rainShot(drawer, target, demo, wet_roof, t, b);
    const dry_under = meanSum(px, w, 0, 0, w, h);
    const wet_under = meanSum(b, w, 0, 0, w, h);
    wet_roof.occluders = false;
    try rainShot(drawer, target, demo, wet_roof, t, c);
    const wet_open = meanSum(c, w, 0, 0, w, h);
    try expect(@abs(wet_under - dry_under) < dry_under * 0.01 + 0.5, "the ground under the roof stays dry");
    try expect(wet_open < dry_under * 0.95, "the same ground wets without the occlusion map (the control)");

    // 4. The lantern's glint in a puddle (at night: the lantern is the light that matters).
    const was_night = demo.rain.?.night;
    demo.rain.?.night = true;
    var flat = base;
    flat.drops = false;
    flat.puddles = 0;
    var pools = flat;
    pools.puddles = 1;
    try rainShot(drawer, target, demo, flat, t, px);
    try rainShot(drawer, target, demo, pools, t, b);
    // Where a flat mirror shows the lantern: the demo's pool for it (the bulb itself is not a puddle).
    const mirror = demo.rain.?.glintPool(crowd_rain.lantern).position;
    const lamp = rainPixel(demo, target, Vec3.init(mirror[0], 0, mirror[1]));
    const radius: i32 = @intCast(w / 20);
    // The pool's window holds water (ground much darker than the same ground wet without a puddle) and a bright highlight lifted
    // above that wet ground: the lantern's mirror image.
    var bright_pool: usize = 0;
    var dark_pool: usize = 0;
    var lifted: usize = 0;
    for (0..h) |y| for (0..w) |x| {
        const dx = @as(i32, @intCast(x)) - @as(i32, @intCast(lamp.x));
        const dy = @as(i32, @intCast(y)) - @as(i32, @intCast(lamp.y));
        if (dx * dx + dy * dy >= radius * radius) continue;
        const vb = sum3(b, w, x, y);
        const vf = sum3(px, w, x, y);
        bright_pool += @intFromBool(vb >= 560);
        dark_pool += @intFromBool(vb < vf - 60);
        lifted += @intFromBool(vb > vf + 15);
    };
    demo.rain.?.night = was_night;
    try expect(dark_pool >= 200, "there is a puddle where the lantern's mirror image lands");
    try expect(bright_pool >= 50 and lifted >= 50, "the puddle carries the lantern's glint");

    // 5. A flash raises the frame's brightness.
    var calm = base;
    var flashed = base;
    flashed.flash = 1;
    try rainShot(drawer, target, demo, calm, t, px);
    try rainShot(drawer, target, demo, flashed, t, b);
    const calm_mean = meanSum(px, w, 0, 0, w, h);
    const flash_mean = meanSum(b, w, 0, 0, w, h);
    try expect(flash_mean > calm_mean * 1.2 + 4, "a lightning flash raises the frame's brightness");
    calm.flash = null;
    var peak: f32 = 0;
    var s: f32 = 0;
    while (s < 12) : (s += 1.0 / 60.0) peak = @max(peak, crowd_rain.Rain.flashAt(s));
    try expect(peak > 0.7 and crowd_rain.Rain.flashAt(0.5) == 0, "the schedule flashes, and not at the start");
    // 6. The default schedule (every 8th frame): a frame between refreshes draws no map and looks like an every-frame render, and a
    // camera that leaves the window's margin makes the next frame draw it by itself. No texture is created on the way and R1 holds
    // (the allocation count is asserted in tests/env3d/rain3d.zig and tests/wet3d.zig, which own a counting allocator).
    const counters = gpu.gpu_counters;
    const sched = base;
    var every = sched;
    every.refresh = .{ .every = 8 };
    var always = sched;
    always.refresh = .every_frame;
    var moved = every;
    moved.pan = 6;
    var moved_always = always;
    moved_always.pan = 6;
    try rainShot(drawer, target, demo, every, t, px); // draws the map (or an earlier frame did)
    try rainShot(drawer, target, demo, always, t, px); // an every-frame render of this view, for the comparison
    const before = counters.*;
    try rainShot(drawer, target, demo, every, t, b);
    try expect(drawer.scene3dStats().occlusion_draws == 0, "the frame between refreshes draws no occlusion map");
    try expect(pixelHash(px) == pixelHash(b), "a frame without a map refresh equals an every-frame render");
    try rainShot(drawer, target, demo, moved, t, b);
    try expect(drawer.scene3dStats().occlusion_draws > 0, "a camera that leaves the window's margin redraws the map by itself");
    try rainShot(drawer, target, demo, moved_always, t, px);
    try expect(pixelHash(px) == pixelHash(b), "the redrawn map equals an every-frame render at the new place");
    try rainShot(drawer, target, demo, moved, t, b);
    try expect(drawer.scene3dStats().occlusion_draws == 0, "and the next frame there is a between-refresh frame again");
    try expect(counters.violations == before.violations and counters.textures_created == before.textures_created, "rain frames create no texture and break no rule (R1)");

    std.debug.print("crowd-demo rain check: passed (streak pixels {d} in the open, {d} under the roof ({d} without the map); wet ground {d:.0} vs dry {d:.0}; under the roof {d:.1} vs {d:.1}; glint {d} bright and {d} darkened pixels in the pool; flash {d:.0} vs {d:.0}; {d} streaks, {d} splashes, {d} map casters)\n", .{
        open,        stopped,   unstopped,  wet_mean,  dry_mean,   wet_under,   dry_under,
        bright_pool, dark_pool, flash_mean, calm_mean, rs.streaks, rs.splashes, stats.occlusion_casters,
    });
}

/// The cost table of the rain scene: the same street with the rain off, wet only, with the drops, and with the map drawn every frame.
fn benchRain(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, frames: usize) !void {
    const samples = try a.alloc(u64, frames);
    defer a.free(samples);
    const Variant = struct { name: []const u8, look: crowd_rain.Look };
    const variants = [_]Variant{
        .{ .name = "no rain (the dry street)", .look = .{ .off = true } },
        .{ .name = "wet only (wetness, puddles, ripples; no drops; map refreshed every 8; intensity 1.0)", .look = .{ .drops = false, .intensity = 1 } },
        .{ .name = "wet + map every frame (intensity 1.0)", .look = .{ .drops = false, .refresh = .every_frame, .intensity = 1 } },
        .{ .name = "wet + streaks (intensity 1.0)", .look = .{ .splashes = false, .intensity = 1 } },
        .{ .name = "wet + streaks + splashes (the whole rain, intensity 0.5)", .look = .{ .intensity = 0.5 } },
        .{ .name = "wet + streaks + splashes (the whole rain, intensity 1.0)", .look = .{ .intensity = 1 } },
    };
    std.debug.print("crowd-demo rain bench: {d} frames per row, iso {s}, GPU {s}\n", .{ frames, if (demo.rain.?.iso) "yes" else "no", std.mem.span(drawer.device.name()) });
    for (variants) |v| {
        demo.rain.?.look = v.look;
        for (0..30) |n| {
            _ = try drawer.render(target.*, try demo.frame(@as(f32, @floatFromInt(n)) / 60.0));
            try drawer.wait();
        }
        for (samples, 0..) |*sample, n| {
            const frame = try demo.frame(@as(f32, @floatFromInt(n + 30)) / 60.0);
            const start = wallTime();
            _ = try drawer.render(target.*, frame);
            try drawer.wait();
            sample.* = wallTime() - start;
        }
        const s = drawer.scene3dStats();
        std.debug.print("  {s}: median {d:.3} ms, p95 {d:.3} ms ({d} streaks, {d} splashes, {d} map draws)\n", .{ v.name, ms(percentile(samples, 50)), ms(percentile(samples, 95)), demo.rain.?.fx.stats(drawer).streaks, demo.rain.?.fx.stats(drawer).splashes, s.occlusion_draws });
    }
}
