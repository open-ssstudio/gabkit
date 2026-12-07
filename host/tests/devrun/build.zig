//! The device run APK (GKIT-11, docs/host.md "Device runs"): `dev.gabkit.devrun`. `zig build devrun-apk` (from host/)
//! installs `dev.gabkit.devrun.apk`: Fast, frame profiler on (per-pass GPU timing), the dev profile (live control and capture, for the `live` modes), arm64 only.
//! `-Dsurface-scale=0.8` sets `Config.android.surface_scale`; it is an option of this package only, so run `zig build -Dsurface-scale=0.8` here
//! (`zig build devrun-apk` in host/ does not pass it through). The assets and the impostor set are baked here, at build time, from the generated
//! humanoid glTF.
const std = @import("std");
const host = @import("gabkit_host");
const app_id = "dev.gabkit.devrun";
const Identity = @FieldType(host.AndroidApkOptions, "identity");
const icons: @FieldType(Identity, "icons") = &.{
    .{ .density = .mdpi, .path = "icons/mdpi.png" },
    .{ .density = .hdpi, .path = "icons/hdpi.png" },
    .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
    .{ .density = .xxhdpi, .path = "icons/xxhdpi.png" },
    .{ .density = .xxxhdpi, .path = "icons/xxxhdpi.png" },
};

var impostor_sources: std.Build.LazyPath = undefined;
var core_dep: *std.Build.Dependency = undefined;
var surface_scale: f32 = 1;
var notifications = false;

pub fn build(b: *std.Build) void {
    notifications = b.option(bool, "notifications", "Build with Glue.notifications (the local notification check of the live scenes: get notify, call notify.*)") orelse false;
    surface_scale = b.option(f32, "surface-scale", "Config.android.surface_scale of the app (0.5 to 1, default 1 = off)") orelse 1;
    const dep = b.dependency("gabkit_host", .{ .target = b.graph.host, .optimize = .fast });
    // The pack: the generator writes the glTF and its import settings, the baker turns them into main.gkpack (a mesh and a vertex-animation texture).
    core_dep = dep.builder.dependency("gabkit", .{ .target = b.graph.host, .optimize = .ReleaseSafe, .mesh = true, .anim3d = true });
    const core = core_dep;
    const gen = b.addExecutable(.{ .name = "devrun-gen", .root_module = b.createModule(.{
        .root_source_file = dep.path("tools/devrun-gen.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "fixture_gltf", .module = b.createModule(.{ .root_source_file = core.path("tools/asset-bake/fixture_gltf.zig") }) }},
    }) });
    const sources = b.addRunArtifact(gen).addOutputDirectoryArg("devrun-sources");
    impostor_sources = sources.path(b, "models");
    const bake = b.addRunFile(core.namedLazyPath("gk-asset-bake"));
    bake.addDirectoryArg(sources);
    const baked = bake.addOutputDirectoryArg("devrun-baked");
    const staged = b.addWriteFiles();
    _ = staged.addCopyFile(baked.path(b, "main.gkpack"), "devrun/main.gkpack");

    // The timing build: Fast, the frame profiler on (per-pass GPU timing needs it), agent control on for the live modes (`gk-ctl --adb dev.gabkit.devrun`), arm64 only (the phone).
    const apk = host.addAndroidApk(b, dep, .{
        .optimize = .fast,
        .profile = .dev,
        .host = .{ .profiler = true },
        .abis = &.{.arm64_v8a},
        .create_game = game,
        .assets = staged.getDirectory(),
        .symbols_dir = "devrun-symbols",
        .identity = .{
            .application_id = app_id,
            .label = "GabKit Device Run",
            .version_code = 1,
            .version_name = "1.0",
            .orientation = .unspecified,
            .vibrate = true,
            .icons = icons,
        },
        // The local notification check (docs/host.md "Local notifications"): the glue through Gradle, with POST_NOTIFICATIONS as its one
        // permission. Off by default, so the timing builds keep their Gradle-free packaging.
        .maven = .{ .glue = .{ .notifications = notifications } },
    });
    b.getInstallStep().dependOn(&b.addInstallFile(apk, app_id ++ ".apk").step);
}

fn game(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    // gk_impostor for this ABI, over the host module of the same ABI; the baked set's typed module takes its manifest type from it.
    const impostor = b.createModule(.{
        .root_source_file = dep.path("impostor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_host", .module = modules.gk_host },
            .{ .name = "gk_impostor_layout", .module = modules.gk_host.import_table.get("gk_impostor_layout").? },
        },
    });
    const set = host.gabkit_build.addImpostors(b, core_dep, .{
        .name = "devrun",
        .source = impostor_sources,
        .model = "soldier.gltf",
        .runtime = impostor,
        .clips = &.{ "walk:8", "attack:6" },
        .scale = 0.8,
        .emission = true,
    });
    // gk_env3d over the same host: the live phone scene's rain.
    const env3d = b.createModule(.{
        .root_source_file = dep.path("env3d.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_host", .module = modules.gk_host },
            .{ .name = "gk_rng", .module = modules.gk_host.import_table.get("gk_rng").? },
        },
    });
    // The 2D effects scene: stateless particles and the reward flight, over the host's own `gk_motion`, `gk_rng` and `gk_collections` (one copy of each module).
    const gabkit = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const motion = modules.gk_host.import_table.get("gk_ui").?.import_table.get("gk_motion").?;
    const options = b.addOptions();
    options.addOption(f32, "surface_scale", surface_scale);
    const root = b.createModule(.{
        .root_source_file = dep.path("tools/devrun.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_assets", .module = modules.gk_host.import_table.get("gk_assets").? },
            .{ .name = "gk_mesh", .module = modules.gk_host.import_table.get("gk_mesh").? },
            .{ .name = "gk_impostor", .module = impostor },
            .{ .name = "gk_env3d", .module = env3d },
            .{ .name = "devrun_imp", .module = set.zig_module },
            .{ .name = "gk_particles", .module = addParticles(b, gabkit, modules.gk_host, motion) },
            .{ .name = "gk_motion", .module = motion },
        },
    });
    root.addAnonymousImport("devrun-imp-color.png", .{ .root_source_file = set.color });
    root.addAnonymousImport("devrun-imp-normal.png", .{ .root_source_file = set.normal.? });
    root.addAnonymousImport("devrun-imp-emission.png", .{ .root_source_file = set.emission.? });
    root.addOptions("devrun_options", options);
    return root;
}

/// `gk_particles` over the host's own `gk_rng`, `gk_collections` (through `gk_world`) and the given `gk_motion`: one file may belong to only one module of a build.
fn addParticles(b: *std.Build, gabkit: *std.Build.Dependency, gk_host: *std.Build.Module, motion: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = gabkit.path("src/particles/root.zig"),
        .target = gk_host.resolved_target.?,
        .optimize = gk_host.optimize.?,
        .imports = &.{
            .{ .name = "gk_anim", .module = gabkit.module("gk_anim") },
            .{ .name = "gk_collections", .module = gk_host.import_table.get("gk_world").?.import_table.get("gk_collections").? },
            .{ .name = "gk_rng", .module = gk_host.import_table.get("gk_rng").? },
            .{ .name = "gk_motion", .module = motion },
        },
    });
}
