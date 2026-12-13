const std = @import("std");
const sdl_vulkan_patch = @import("third_party/sdl-vulkan/patch.zig");
const ios_app = @import("ios_app.zig");
const Ios = @import("sdl_ios.zig");
// Public so a game that fetched the release tarball reaches the core and UI build helpers through `@import("gabkit_host")`.
pub const gabkit_build = @import("gabkit");
pub const gabkit_ui_build = @import("gabkit_ui");

/// `-Dhistory-seconds` and `-Dhistory-mb`: the rewind history's defaults (D1), read once in `build` and given to every host
/// module's `host_options` by `addHost`.
var history_seconds: u16 = 30;
var history_mb: u32 = 256;
/// `-Dharden`, read once in `build` and given to every host module's `host_options` by `addHost` (docs/host.md "Hardened builds").
var harden: bool = false;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Host tool optimization") orelse .fast;
    const effekseer = b.option(bool, "effekseer", "Build the parked Effekseer runtime and expose host.efk (see docs/host.md)") orelse false;
    const agent_control = b.option(bool, "agent-control", "Compile live agent control (--gk-listen, gk-ctl); default on for debug builds only, off for safe, fast and small (see docs/host.md)");
    const check_revision = b.option(bool, "check-revision", "Make the drawer verify that a UI or sprite layer's revision advanced whenever its contents changed (fingerprints every layer each frame); default on for debug builds only, off for safe, fast and small. The combat bench's check enables it");
    const asset_hot_reload = b.option(bool, "asset-hot-reload", "Compile host.asset_reload, the asset watcher and live `push` (docs/assets.md \"Hot reload (A3)\"); default on for debug builds only");
    const ui_hot_reload = b.option(bool, "ui-hot-reload", "Compile host.ui_reload, the .ui.zon hot reload helper; default on for debug builds only (see docs/host.md)");
    // `suite/build.zig` passes `.suite = true` so the root-only steps (tests, tools, demos) exist although this package is a
    // dependency there: the whole suite then runs as one build graph with one cache.
    const suite = b.option(bool, "suite", "Define this package's root-only steps when it is a dependency (set by suite/build.zig)") orelse false;
    const as_root = b.isRoot() or suite;
    const test_step = b.step("test", "Test host timing, batching, uploads and shader artifacts");
    const shaders = b.step("shaders", "Regenerate the committed SPIR-V and MSL");
    const cross = b.step("cross", "Build Android libraries and compile-check the iOS host, plus the Android and iOS Debug host with agent control (compile only)");
    if (b.isRoot() and (b.option(bool, "regenerate-shaders", "Enable shader tool dependencies") orelse false)) {
        const glslang = b.lazyDependency("glslang", .{});
        const spirv_cross = b.lazyDependency("spirv_cross", .{});
        if (glslang != null and spirv_cross != null) {
            const generate = b.addSystemCommand(&.{"sh"});
            generate.addFileArg(b.path("scripts/shaders.sh"));
            generate.addDirectoryArg(glslang.?.path("."));
            generate.addDirectoryArg(spirv_cross.?.path("."));
            generate.has_side_effects = true;
            shaders.dependOn(&generate.step);
        }
    } else {
        shaders.dependOn(&b.addFail("Run zig build shaders -Dregenerate-shaders=true to enable shader dependencies").step);
    }
    const profiler = b.option(bool, "profiler", "Compile the frame profiler (CPU scopes, per-frame counters, overlay, gk-ctl profile, profile expects); default on for debug builds only. Off, every profiler call is a no-op with no storage");
    history_seconds = b.option(u16, "history-seconds", "Rewind history depth in seconds for dev builds (D1, docs/dev-loop.md \"Rewind\"); `Config.history` and --gk-history override it. Default 30") orelse 30;
    history_mb = b.option(u32, "history-mb", "Rewind history memory cap in MiB for the ring of World images in dev builds; `Config.history` overrides it. Default 256") orelse 256;
    const capture = b.option(bool, "capture", "Compile --gk-capture, --gk-record, the live `record` command and the media_start / media_stop script steps (docs/host.md \"Capture video and audio\"); default on for debug builds only, off for safe, fast and small. Off, they are refused and none of their code is compiled");
    // A game sets it through `addGame`; the host's own build (tests, tools, demos) is never hardened.
    harden = !as_root and (b.option(bool, "harden", "Release builds only: link no unsaved World names, error names or debug log strings; errors print as E<code> and `gk-crash` decodes them with the unstripped binary (docs/host.md \"Hardened builds\"). Refused with agent-control, profiler or capture") orelse false);
    const native = addHost(b, target, optimize, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, false) orelse return;
    b.modules.put(b.allocator, "gk_host", native.host) catch @panic("out of memory");
    _ = b.addModule("gk_devtools", .{
        .root_source_file = b.path("src/devtools/api.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_host", .module = native.host }},
    });
    // The optional environment module (ground fog, the interaction field): a game imports it beside gk_host; a game that does not compiles none of it.
    b.modules.put(b.allocator, "gk_env3d", addEnv3d(b, native)) catch @panic("out of memory");
    // The optional impostor module (pre-rendered crowds, docs/impostors.md): the same contract.
    b.modules.put(b.allocator, "gk_impostor", addImpostor(b, native)) catch @panic("out of memory");
    // The offline profiler CLI for the build machine, so `addGame`'s `gk-prof` step finds it as `dep.artifact("gk-prof")`. Built only
    // when a step that runs it is requested. Installed only as a dependency: in this package's own build the root-only `gk-prof`
    // step below owns zig-out/bin/gk-prof.
    const gk_prof_native = b.addExecutable(.{ .name = "gk-prof", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gk-prof.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = &.{.{ .name = "profile_capture", .module = profileCapture(b, b.graph.host, .safe) }},
    }) });
    if (!as_root) b.installArtifact(gk_prof_native);
    // The crash report decoder, found by `addGame`'s `gk-crash` step as `dep.artifact("gk-crash")`.
    const gk_crash_native = b.addExecutable(.{ .name = "gk-crash", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gk-crash.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    }) });
    if (!as_root) b.installArtifact(gk_crash_native);
    // `addGame`'s hardened release installs the binary stripped by this (`zig objcopy` is not implemented in Zig 0.17).
    const gk_strip = b.addExecutable(.{ .name = "gk-strip", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gk-strip.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    }) });
    if (!as_root) b.installArtifact(gk_strip);
    // The gate's image tool is part of the package so a consumer's `addShotGate` finds it as `dep.artifact("shot-diff")`.
    const shot_diff = addShotDiff(b, b.lazyDependency("stb", .{}) orelse return, test_step);
    if (!as_root) return;

    const gk_prof_tests = b.addTest(.{ .root_module = profileCapture(b, b.graph.host, .debug) });
    const run_gk_prof_tests = b.addRunArtifact(gk_prof_tests);
    const test_gk_prof_step = b.step("test-gk-prof", "Test the gk-prof capture codec, reports and file safety");
    test_gk_prof_step.dependOn(&run_gk_prof_tests.step);
    test_step.dependOn(&run_gk_prof_tests.step);
    // Plain Zig, so it runs on any host: the iOS bundle step's `__TEXT` padding (tools/macho-pad-text.zig).
    const macho_pad_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tools/macho-pad-text.zig"), .target = b.graph.host }) });
    test_step.dependOn(&b.addRunArtifact(macho_pad_tests).step);
    const gk_prof_tool_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gk-prof.zig"),
        .target = b.graph.host,
        .optimize = .debug,
        .imports = &.{.{ .name = "profile_capture", .module = profileCapture(b, b.graph.host, .debug) }},
    }) });
    gk_prof_tool_tests.root_module.addAnonymousImport("horde.gkprof", .{
        .root_source_file = b.path("tests/data/profiler/horde.gkprof"),
    });
    const run_gk_prof_tool_tests = b.addRunArtifact(gk_prof_tool_tests);
    run_gk_prof_tool_tests.setCwd(b.path("."));
    test_gk_prof_step.dependOn(&run_gk_prof_tool_tests.step);
    test_step.dependOn(&run_gk_prof_tool_tests.step);

    const debug = addHost(b, target, .debug, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, false) orelse return;
    const tests = b.addTest(.{ .root_module = debug.host });
    const run_tests = b.addRunArtifact(tests);
    // Tests open fixtures by path relative to the package, also when `suite/` builds this package as a dependency.
    run_tests.setCwd(b.path("."));
    test_step.dependOn(&run_tests.step);
    // The capture-off side: the same host with `capture` off runs only the tests that name that case (the others check the on side).
    const capture_off = addHost(b, target, .debug, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, false, false, false) orelse return;
    const capture_off_tests = b.addTest(.{ .name = "capture-off-tests", .root_module = capture_off.host, .filters = &.{"capture is not compiled"} });
    const run_capture_off_tests = b.addRunArtifact(capture_off_tests);
    b.step("test-capture-off", "Run the tests of a host built without -Dcapture").dependOn(&run_capture_off_tests.step);
    test_step.dependOn(&run_capture_off_tests.step);
    // The profiler-off side: the stage scopes and the hardware scope hooks must compile to nothing.
    const profiler_off = addHost(b, target, .debug, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, false, capture, false, false) orelse return;
    const profiler_off_tests = b.addTest(.{ .name = "profiler-off-tests", .root_module = profiler_off.host, .filters = &.{"without the profiler"} });
    const run_profiler_off_tests = b.addRunArtifact(profiler_off_tests);
    b.step("test-profiler-off", "Run the tests of a host built with -Dprofiler=false").dependOn(&run_profiler_off_tests.step);
    test_step.dependOn(&run_profiler_off_tests.step);
    const devtools_tests = b.step("test-devtools", "Test reflected settings and the development overlay");
    if (agent_control orelse true) {
        const devtools_ui_test = b.addTest(.{ .root_module = debug.host, .filters = &.{ "devtools panel", "devtools registers", "devtools builtins", "devtools app", "devtools tune-file", "devtools console", "devtools log", "devtools windows", "devtools game", "devtools mark", "devtools bookmarks", "devtools motions", "devtools touch" } });
        devtools_tests.dependOn(&b.addRunArtifact(devtools_ui_test).step);
    }
    // `console` and `log` import the agent's wire helpers, so they run inside the host module (the filters above).
    for ([_][]const u8{ "tune_test", "overrides_test" }) |name| {
        const module = b.createModule(.{ .root_source_file = b.path(b.fmt("src/devtools/{s}.zig", .{name})), .target = b.graph.host, .optimize = .debug });
        const unit = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        devtools_tests.dependOn(&unit.step);
        test_step.dependOn(&unit.step);
    }
    const lighting_tests = b.addTest(.{ .name = "lighting-tests", .root_module = debug.host, .filters = &.{"tests.lighting.test."} });
    b.step("test-lighting", "Run the 2D lighting and light contribution tests").dependOn(&b.addRunArtifact(lighting_tests).step);
    const drawer_tests = b.addTest(.{ .name = "drawer-tests", .root_module = debug.host, .filters = &.{ "tests.drawer.test.", "gpu.batch.test.", "tests.shape2d.test.", "gpu.shape2d.test.", "gpu.drawer.test.", "surface.test." } });
    b.step("test-drawer", "Run the drawer pixel tests (sprites, sprite layers, particles, materials, masks, shapes, UI cache) and the batch unit tests").dependOn(&b.addRunArtifact(drawer_tests).step);
    const particles_adapter_tests = b.addTest(.{ .name = "particles-adapter-tests", .root_module = debug.host, .filters = &.{"tests.particles.test."} });
    b.step("test-particles-adapter", "Run the particle adapter tests (host/src/particles.zig: instances to sprite, shape and particle-layer records)").dependOn(&b.addRunArtifact(particles_adapter_tests).step);
    const sharp_tests = b.addTest(.{ .name = "sharp-tests", .root_module = debug.host, .filters = &.{ "tests.sharp.test.", "sharp samples carry the source bounds" } });
    b.step("test-sharp", "Run the sharp sprite filter tests: reference maths, shader model pixels, atlas edge and fallbacks").dependOn(&b.addRunArtifact(sharp_tests).step);
    const view2d_tests = b.addTest(.{ .name = "view2d-tests", .root_module = debug.host, .filters = &.{"view2d.test."} });
    b.step("test-view2d", "Run the 2D camera and world view tests").dependOn(&b.addRunArtifact(view2d_tests).step);
    const process_env_tests = b.addTest(.{ .name = "process-env-tests", .root_module = debug.host, .filters = &.{"process_env.test."} });
    b.step("test-process-env", "Run the process environment test (SDL_getenv keeps its own copy)").dependOn(&b.addRunArtifact(process_env_tests).step);
    const notifications_tests = b.addTest(.{ .name = "notifications-tests", .root_module = debug.host, .filters = &.{ "notifications.test.", "open_url.test.", "glue_wire.test.notification" } });
    b.step("test-notifications", "Run the local notification, open-URL and glue record tests").dependOn(&b.addRunArtifact(notifications_tests).step);
    const locale_tests = b.addTest(.{ .name = "locale-tests", .root_module = debug.host, .filters = &.{"locale.test."} });
    b.step("test-locale", "Run the device language tests").dependOn(&b.addRunArtifact(locale_tests).step);
    const scene_draw_tests = b.addTest(.{ .name = "scene-draw-tests", .root_module = debug.host, .filters = &.{"scene.test."} });
    b.step("test-scene-draw", "Run the host scene draw rows and scene hot reload tests").dependOn(&b.addRunArtifact(scene_draw_tests).step);
    const world_text_tests = b.addTest(.{ .name = "world-text-tests", .root_module = debug.host, .filters = &.{"world_text.test."} });
    b.step("test-world-text", "Run the world text tests").dependOn(&b.addRunArtifact(world_text_tests).step);
    const preset_tests = b.addTest(.{ .name = "preset-tests", .root_module = debug.host, .filters = &.{"graphics preset"} });
    const shader_live_tests = b.addTest(.{ .name = "shader-live-tests", .root_module = debug.host, .filters = &.{ "shader_reload.test.", "gpu.builtin_shaders.test.", "gpu.hookpost.test.live reload", "tests.shader_live.test." } });
    b.step("test-shader-live", "Run the live shader reload tests: the reloader against a stub compiler, the override table, the stale marks and a rebuild on a real device").dependOn(&b.addRunArtifact(shader_live_tests).step);
    b.step("test-preset", "Run the graphics preset tests").dependOn(&b.addRunArtifact(preset_tests).step);
    const ao_tests = b.addTest(.{ .name = "ao-tests", .root_module = debug.host, .filters = &.{ "tests.ao3d.test.", "tests.flat3d.test.", "tests.scene3d.test.", "tests.cards3d.test.", "tests.scene3d_cpu.test.", "tests.outline3d.test.", "tests.blob3d.test.", "tests.lights3d.test.", "tests.wet3d.test.", "tests.post_hooks.test.depth of field", "tests.post_hooks.test.a game-owned Dof", "tests.post_hooks.test.keep_depth", "tests.post_hooks.test.PassParams.depth" } });
    b.step("test-ao", "Run the 3D scene, lights, ambient occlusion and depth of field (with its post hooks) pixel tests").dependOn(&b.addRunArtifact(ao_tests).step);
    const lights3d_tests = b.addTest(.{ .name = "lights3d-tests", .root_module = debug.host, .filters = &.{"gpu.lights3d.test."} });
    b.step("test-lights3d", "Run the cluster grid, light assignment, cascade fit and shadow atlas unit tests").dependOn(&b.addRunArtifact(lights3d_tests).step);
    const classic_fog_tests = b.addTest(.{ .name = "classic-fog-tests", .root_module = debug.host, .filters = &.{"tests.classic_fog3d.test."} });
    b.step("test-classic-fog", "Run the classic distance fog tests: the CPU maths and the pixels of every metric").dependOn(&b.addRunArtifact(classic_fog_tests).step);
    const pipeline_cache_tests = b.addTest(.{ .name = "pipeline-cache-tests", .root_module = debug.host, .filters = &.{ "pipeline_cache.test.", "the pipeline cache is saved" } });
    b.step("test-pipeline-cache", "Run the Vulkan pipeline cache tests: blob check, atomic write, save and load on a real device").dependOn(&b.addRunArtifact(pipeline_cache_tests).step);
    const gpu_timing_tests = b.addTest(.{ .name = "gpu-timing-tests", .root_module = debug.host, .filters = &.{ "gpu_timing.test.", "gpu.clock.test.", "GPU pass timing", "live control answers over a real socket" } });
    b.step("test-gpu-timing", "Run the per-pass GPU timing tests: the rolling store, timestamps on a real Vulkan device, and the live-control test (its gpu_passes actions)").dependOn(&b.addRunArtifact(gpu_timing_tests).step);
    const profiler_tests = b.addTest(.{ .root_module = debug.host, .filters = &.{ "profiler.test", "profile_timeline.test", "hw_counters.test", "cache_topology.test", "allocations in an event handler", "profiler budget fails", "window present records", "power.test", "thermal.test", "haptics.test", "exit.test" } });
    b.step("test-profiler", "Run the frame profiler tests").dependOn(&b.addRunArtifact(profiler_tests).step);
    const bench_host = addHost(b, target, .fast, effekseer, false, false, false, false, profiler orelse true, capture orelse false, false, false) orelse return;
    // The rewind history (D1) without agent control: compiled out, `--gk-history` rejected, a dev image still restores.
    if (addHost(b, target, .debug, effekseer, false, false, false, false, profiler, capture, false, false)) |release_like| {
        const history_release = b.addTest(.{ .name = "history-release", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/history_release.zig"),
            .target = release_like.host.resolved_target.?,
            .optimize = .debug,
            .imports = &.{.{ .name = "gk_host", .module = release_like.host }},
        }) });
        const run_history_release = b.addRunArtifact(history_release);
        b.step("test-history-release", "Check the rewind history is compiled out without agent control").dependOn(&run_history_release.step);
        test_step.dependOn(&run_history_release.step);
    }
    const profiler_bench = b.step("profiler-bench", "Measure the CPU time to record zones and scopes in Debug and ReleaseFast");
    for ([_]Modules{ debug, bench_host }) |mode| {
        const exe = executable(b, mode, "profiler-bench", "tools/profiler-bench.zig");
        const run = b.addRunArtifact(exe);
        run.stdio = .inherit;
        profiler_bench.dependOn(&run.step);
    }
    const hw_proof = b.step("hw-proof", "Run the hardware counter proof (array of structs against struct of arrays) and measure the counter overhead");
    const hw_proof_run = b.addRunArtifact(executable(b, bench_host, "hw-proof", "tools/hw-proof.zig"));
    hw_proof_run.stdio = .inherit;
    hw_proof.dependOn(&hw_proof_run.step);
    // The environment module's own tests (its shader digests, the field's core and the ground fog's CPU and GPU checks) run on the debug host.
    const env3d_tests = b.addTest(.{ .root_module = addEnv3d(b, debug) });
    const run_env3d_tests = b.addRunArtifact(env3d_tests);
    test_step.dependOn(&run_env3d_tests.step);
    b.step("test-env3d", "Run the optional environment module checks").dependOn(&run_env3d_tests.step);
    // The impostor module's pixel tests: the cell of a clip, the flash, the distance fog and the record buffer (lavapipe in CI).
    const run_impostor_tests = b.addRunArtifact(b.addTest(.{ .root_module = addImpostor(b, debug) }));
    test_step.dependOn(&run_impostor_tests.step);
    b.step("test-impostor", "Run the impostor module's pixel tests").dependOn(&run_impostor_tests.step);

    // Release guard: every committed compiled shader matches its sources. It reads the shader files at run time, which the
    // build cache cannot see, so the step always runs (std only; milliseconds).
    const shader_digests = b.addRunArtifact(b.addTest(.{ .name = "shader-digests", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/shader_digests.zig"),
        .target = b.graph.host,
    }) }));
    shader_digests.setCwd(b.path("."));
    shader_digests.has_side_effects = true;
    test_step.dependOn(&shader_digests.step);
    b.step("test-shaders", "Check every committed compiled shader against its sources and SHA256SUMS").dependOn(&shader_digests.step);

    // Pure checks of the build-time glue helpers (android_gradle.zig).
    const gradle_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("android_gradle.zig"), .target = b.graph.host }) });
    const run_gradle_tests = b.addRunArtifact(gradle_tests);
    test_step.dependOn(&run_gradle_tests.step);
    // The profile rules (validateProfile), the ABI defaults and the Android option types.
    const apk_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("android_apk.zig"), .target = b.graph.host }) });
    const run_apk_tests = b.addRunArtifact(apk_tests);
    test_step.dependOn(&run_apk_tests.step);
    const android_build_tests = b.step("test-android-build", "Unit tests of the Android packaging helpers (android_apk.zig, android_gradle.zig)");
    android_build_tests.dependOn(&run_gradle_tests.step);
    android_build_tests.dependOn(&run_apk_tests.step);

    // The iOS notification opt-in links with and without the game's export. Zig's Mach-O linker is the same for macOS, which
    // links on Linux without an SDK, so a weak reference that stays undefined (the C4 bug) fails here. Link only, nothing runs.
    const ios_optin = b.step("test-ios-optin", "Link the iOS notification opt-in (ios_optin.c) with and without the game's export, as macOS");
    for ([_][]const u8{ "without", "with" }) |name| {
        const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/ios_optin/{s}.zig", .{name})),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .macos }),
            .optimize = .ReleaseSmall,
            .link_libc = true,
        }) });
        exe.root_module.addCSourceFile(.{ .file = b.path("src/ios_optin.c") });
        ios_optin.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "test-ios-optin" } } }).step);
    }
    test_step.dependOn(ios_optin);

    // The Android Gradle packaging tool's manifest merge needs only a JDK. The signing check runs Gradle, so it is
    // the separate `android-gradle-signing` step.
    if (b.findProgram(.{ .names = &.{"java"} })) |_| {
        const merge = b.addSystemCommand(&.{ "python3", "-I" });
        merge.addFileArg(b.path("scripts/android-gradle-check.py"));
        merge.addArg("merge");
        merge.addFileInput(b.path("tools/AndroidApk.java"));
        const gradle_step = b.step("test-android-gradle", "Check the Android manifest fragment merge and the consumer's Firebase build (Gradle)");
        gradle_step.dependOn(&merge.step);
        test_step.dependOn(&merge.step);
        // GkFirebase's record handling on the JVM, against stubs of Android and the Firebase SDKs.
        const firebase_java = b.addSystemCommand(&.{ "python3", "-I" });
        firebase_java.addFileArg(b.path("scripts/android-gradle-check.py"));
        firebase_java.addArg("firebase-java");
        for ([_][]const u8{
            "android/glue/firebase/main/dev/gabkit/glue/GkFirebase.java",
            "tests/firebase-java/dev/gabkit/glue/GkFirebaseTest.java",
            "tests/firebase-java/dev/gabkit/glue/GkFirebaseAnalytics.java",
            "tests/firebase-java/dev/gabkit/glue/GkFirebaseCrashlytics.java",
        }) |input| firebase_java.addFileInput(b.path(input));
        test_step.dependOn(&firebase_java.step);
        // Builds the consumer's SDK variant through Gradle (offline once the locked dependencies are cached), so it stays
        // out of `test`; skips without the Android SDK.
        const firebase = b.addSystemCommand(&.{ "python3", "-I" });
        firebase.addFileArg(b.path("scripts/android-gradle-check.py"));
        firebase.addArg("firebase");
        firebase.has_side_effects = true;
        firebase.step.dependOn(&merge.step);
        gradle_step.dependOn(&firebase.step);
        // The dev and release profiles' APKs, and the App Distribution dry run. Both build the consumer (Gradle for the
        // second), so they stay out of `test`; each skips without the Android SDK.
        for ([_][]const u8{ "profiles", "distribute" }) |mode| {
            const check = b.addSystemCommand(&.{ "python3", "-I" });
            check.addFileArg(b.path("scripts/android-gradle-check.py"));
            check.addArg(mode);
            check.has_side_effects = true;
            check.step.dependOn(&firebase.step);
            gradle_step.dependOn(&check.step);
        }
    }
    // The distribute wrapper with a fake `firebase` on PATH: python3 and git only.
    {
        const wrapper = b.addSystemCommand(&.{ "python3", "-I" });
        wrapper.addFileArg(b.path("scripts/android-gradle-check.py"));
        wrapper.addArg("wrapper");
        wrapper.addFileInput(b.path("scripts/firebase-distribute.py"));
        test_step.dependOn(&wrapper.step);
        b.step("test-firebase-distribute", "Check scripts/firebase-distribute.py against a fake firebase CLI").dependOn(&wrapper.step);
    }
    const signing = b.addSystemCommand(&.{ "python3", "-I" });
    signing.addFileArg(b.path("scripts/android-gradle-check.py"));
    signing.addArg("signing");
    signing.has_side_effects = true;
    b.step("android-gradle-signing", "Release-sign the consumer SDK variant with a relative keystore and scan the Gradle cache for password digests").dependOn(&signing.step);

    // The example a script drives; `agent-smoke` runs it headless and fails on a non-zero exit.
    const agent_exe = executable(b, debug, "host-agent-example", "example/agent.zig");
    const agent_smoke = b.addRunArtifact(agent_exe);
    agent_smoke.addArg("--gk-script");
    agent_smoke.addFileArg(b.path("example/scripts/smoke.zon"));
    agent_smoke.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/agent-smoke" });
    agent_smoke.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    agent_smoke.setCwd(b.path("."));
    agent_smoke.has_side_effects = true;
    agent_smoke.stdio = .inherit;
    b.step("agent-smoke", "Drive the example headless with its smoke script; a failed step exits with code 2").dependOn(&agent_smoke.step);
    // The engine App example (docs/engine.md): `engine-smoke` runs it headless under a script that also checks that no
    // frame allocates; the tests tick its World without a window.
    const engine_exe = executable(b, debug, "host-engine-example", "example/engine/main.zig");
    const engine_smoke = b.addRunArtifact(engine_exe);
    engine_smoke.addArg("--gk-script");
    engine_smoke.addFileArg(b.path("example/scripts/engine.zon"));
    engine_smoke.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/engine-smoke" });
    engine_smoke.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/engine-prefs");
    engine_smoke.setCwd(b.path("."));
    engine_smoke.has_side_effects = true;
    engine_smoke.stdio = .inherit;
    b.step("engine-smoke", "Drive the engine example headless with its script; a failed step exits with code 2").dependOn(&engine_smoke.step);
    b.step("engine-example", "Build the engine example").dependOn(&b.addInstallArtifact(engine_exe, .{}).step);
    const engine_tests = b.step("test-engine", "Test the engine App, its plugin contract and the example World headless");
    const engine_unit = b.addRunArtifact(b.addTest(.{ .root_module = debug.host, .filters = &.{ "engine plugins", "engine ctx", "engine check", "engine headless", "engine frame", "engine ui", "engine saves", "engine gallery" } }));
    const engine_example = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("example/engine/game.zig"),
        .target = debug.host.resolved_target.?,
        .optimize = .debug,
        .imports = &.{.{ .name = "gk_host", .module = debug.host }},
    }) }));
    engine_tests.dependOn(&engine_unit.step);
    engine_tests.dependOn(&engine_example.step);
    test_step.dependOn(&engine_example.step);
    test_step.dependOn(&engine_smoke.step);
    // The touch controls example (docs/touch.md): a stick and a dash button on `gk_touch`, driven by two scripted fingers.
    const touch_gabkit = b.dependency("gabkit", .{ .target = debug.host.resolved_target.?, .optimize = .debug });
    const touch_exe = executable(b, debug, "host-touch-example", "example/touch/main.zig");
    for ([_][]const u8{ "gk_touch", "gk_parts" }) |name| touch_exe.root_module.addImport(name, touch_gabkit.module(name));
    const touch_smoke = b.addRunArtifact(touch_exe);
    touch_smoke.addArg("--gk-script");
    touch_smoke.addFileArg(b.path("example/scripts/touch.zon"));
    touch_smoke.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/touch-smoke" });
    touch_smoke.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/touch-prefs");
    touch_smoke.setCwd(b.path("."));
    touch_smoke.has_side_effects = true;
    touch_smoke.stdio = .inherit;
    b.step("touch-smoke", "Drive the touch example headless with two scripted fingers; a failed step exits with code 2").dependOn(&touch_smoke.step);
    b.step("touch-example", "Build the touch controls example").dependOn(&b.addInstallArtifact(touch_exe, .{}).step);
    const touch_game = b.createModule(.{
        .root_source_file = b.path("example/touch/game.zig"),
        .target = debug.host.resolved_target.?,
        .optimize = .debug,
        .imports = &.{.{ .name = "gk_host", .module = debug.host }},
    });
    for ([_][]const u8{ "gk_touch", "gk_parts" }) |name| touch_game.addImport(name, touch_gabkit.module(name));
    const touch_example_tests = b.addRunArtifact(b.addTest(.{ .root_module = touch_game }));
    engine_tests.dependOn(&touch_example_tests.step);
    test_step.dependOn(&touch_example_tests.step);
    test_step.dependOn(&touch_smoke.step);
    // Live shaders (docs/host.md "Live shaders"): the example draws through a custom material and watches
    // example/shader_live/live.frag. The shader tools come from GABKIT_GLSLANG and GABKIT_SPIRV_CROSS.
    if (agent_control orelse true) {
        const live_shader_exe = executable(b, debug, "host-shader-live-example", "example/shader_live.zig");
        b.step("shader-live-example-bin", "Install the live shader example into zig-out/bin").dependOn(&b.addInstallArtifact(live_shader_exe, .{}).step);
        const live_shader_run = b.addRunArtifact(live_shader_exe);
        live_shader_run.addPassthruArgs();
        live_shader_run.setCwd(b.path("."));
        live_shader_run.stdio = .inherit;
        b.step("shader-live-example", "Run the live shader example: edit example/shader_live/live.frag and watch it follow").dependOn(&live_shader_run.step);
    }
    // The store, ads and identity demo: fakes on desktop, the real glue on Android (tests/consumer `apk-sdk`).
    const demo_options = examples.storeDemoOptions(b, "dev.gabkit.storedemo");
    const demo_exe = executable(b, debug, "host-store-demo", "example/store_demo.zig");
    demo_exe.root_module.addImport("store_demo_options", demo_options);
    b.step("store-demo", "Build the store, ads and identity demo (fake store, ads and identity on desktop)").dependOn(&b.addInstallArtifact(demo_exe, .{}).step);
    const demo_smoke = b.step("store-demo-smoke", "Drive the store and ads demo headless through every fake purchase and ad flow");
    for ([_][]const u8{ "store", "ads" }) |name| {
        const run = b.addRunArtifact(demo_exe);
        run.addArg("--gk-script");
        run.addFileArg(b.path(b.fmt("example/scripts/{s}.zon", .{name})));
        run.addArgs(&.{ "--gk-headless", "--gk-out", b.fmt("artifacts/store-demo-{s}", .{name}) });
        run.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.stdio = .inherit;
        demo_smoke.dependOn(&run.step);
    }
    {
        // A window shorter than the canvas: the rows scroll by dragging (scripts/scroll.zon).
        const run = b.addRunArtifact(demo_exe);
        run.addArg("--gk-script");
        run.addFileArg(b.path("example/scripts/scroll.zon"));
        run.addArgs(&.{ "--gk-headless", "--gk-window", "360x400", "--gk-out", "artifacts/store-demo-scroll" });
        run.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.stdio = .inherit;
        demo_smoke.dependOn(&run.step);
    }
    {
        // The same flow under a fake notch and home indicator: `on_screen` checks the rows against the fake safe insets.
        const run = b.addRunArtifact(demo_exe);
        run.addArg("--gk-script");
        run.addFileArg(b.path("example/scripts/scroll.zon"));
        run.addArgs(&.{ "--gk-headless", "--gk-window", "360x400", "--gk-safe-area", "0,48,0,34", "--gk-out", "artifacts/store-demo-safe-area" });
        run.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.stdio = .inherit;
        demo_smoke.dependOn(&run.step);
    }
    test_step.dependOn(demo_smoke);
    // UI hot reload: the example reloads its `.ui.zon` sources while a script runs (tests/reload.zig edits them).
    if (ui_hot_reload orelse true) {
        const reload_exe = executable(b, debug, "host-reload-example", "example/reload.zig");
        const reload_runner = b.addExecutable(.{
            .name = "reload-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/reload.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
            }),
        });
        const reload_tests = b.addRunArtifact(reload_runner);
        reload_tests.addArtifactArg(reload_exe);
        reload_tests.addArgs(&.{ ".", "artifacts/reload-test" });
        reload_tests.setCwd(b.path("."));
        reload_tests.has_side_effects = true;
        reload_tests.stdio = .inherit;
        b.step("test-reload", "Run the reload example headless, edit its .ui.zon source, check the screen followed").dependOn(&reload_tests.step);
        test_step.dependOn(&reload_tests.step);
    } else {
        b.step("test-reload", "Needs -Dui-hot-reload=true").dependOn(&b.addFail("UI hot reload is disabled; run zig build test-reload -Dui-hot-reload=true").step);
    }

    // The command-line client of live control; it shares only the wire definitions with the host.
    const wire = b.createModule(.{ .root_source_file = b.path("src/agent/wire.zig"), .target = target, .optimize = optimize });
    const gk_ctl = b.addExecutable(.{
        .name = "gk-ctl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gk-ctl.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wire", .module = wire }},
        }),
    });
    b.step("gk-ctl", "Build the live-control client gk-ctl into zig-out/bin").dependOn(&b.addInstallArtifact(gk_ctl, .{}).step);
    const gk_ctl_test_wire = b.createModule(.{
        .root_source_file = b.path("src/agent/wire.zig"),
        .target = debug.host.resolved_target.?,
        .optimize = .debug,
    });
    const gk_ctl_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gk-ctl.zig"),
            .target = debug.host.resolved_target.?,
            .optimize = .debug,
            .imports = &.{.{ .name = "wire", .module = gk_ctl_test_wire }},
        }),
    });
    const run_gk_ctl_tests = b.addRunArtifact(gk_ctl_tests);
    b.step("test-gk-ctl", "Test gk-ctl request validation and help mapping").dependOn(&run_gk_ctl_tests.step);
    test_step.dependOn(&run_gk_ctl_tests.step);

    const gk_dev_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/gk-dev.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) });
    const run_gk_dev_tests = b.addRunArtifact(gk_dev_tests);
    b.step("test-gk-dev", "Test the dev watcher: error parser, build counter, leftover kill").dependOn(&run_gk_dev_tests.step);
    test_step.dependOn(&run_gk_dev_tests.step);
    const test_gk_crash = b.step("test-gk-crash", "Test the hardened-build tools: the crash report decoder and the ELF strip");
    for ([_][]const u8{ "tools/gk-crash.zig", "tools/gk-strip.zig" }) |tool| {
        const unit = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(tool), .target = b.graph.host, .optimize = .debug }), .use_llvm = true, .use_lld = b.graph.host.result.os.tag != .macos });
        const run_unit = b.addRunArtifact(unit);
        test_gk_crash.dependOn(&run_unit.step);
        test_step.dependOn(&run_unit.step);
    }

    const gk_prof_capture = profileCapture(b, target, optimize);
    const gk_prof = b.addExecutable(.{
        .name = "gk-prof",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/gk-prof.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "profile_capture", .module = gk_prof_capture }},
        }),
    });
    b.step("gk-prof", "Build the offline profiler CLI gk-prof into zig-out/bin").dependOn(&b.addInstallArtifact(gk_prof, .{}).step);
    const gk_prof_cross = b.step("gk-prof-cross", "Compile-check gk-prof for Windows and macOS");

    // Compile-only checks that the client and the socket shim keep building where they cannot run here.
    for ([_][]const u8{ "x86_64-windows-gnu", "aarch64-macos" }) |triple| {
        const other = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable);
        const offline_profiler = b.addExecutable(.{
            .name = b.fmt("gk-prof-{s}", .{triple}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/gk-prof.zig"),
                .target = other,
                .optimize = .safe,
                .imports = &.{.{ .name = "profile_capture", .module = b.createModule(.{ .root_source_file = b.path("src/profile_capture.zig"), .target = other, .optimize = .safe }) }},
            }),
        });
        cross.dependOn(&offline_profiler.step);
        gk_prof_cross.dependOn(&offline_profiler.step);
        const other_wire = b.createModule(.{ .root_source_file = b.path("src/agent/wire.zig"), .target = other, .optimize = .safe });
        const client = b.addExecutable(.{
            .name = b.fmt("gk-ctl-{s}", .{triple}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/gk-ctl.zig"),
                .target = other,
                .optimize = .safe,
                .imports = &.{.{ .name = "wire", .module = other_wire }},
            }),
        });
        cross.dependOn(&client.step);
        const shim = b.addLibrary(.{
            .name = b.fmt("gk-net-{s}", .{triple}),
            .linkage = .static,
            .root_module = b.createModule(.{ .target = other, .optimize = .safe, .link_libc = true }),
        });
        shim.root_module.addCSourceFile(.{ .file = b.path("src/agent/net.c") });
        cross.dependOn(&shim.step);
    }
    // The test host is a debug build: live control is on unless the option turns it off.
    const live_tests_on = agent_control orelse true;
    if (target.result.os.tag == .linux and !target.result.abi.isAndroid() and
        target.result.cpu.arch == b.graph.host.result.cpu.arch and
        (target.result.cpu.arch == .x86_64 or target.result.cpu.arch == .aarch64))
    {
        const crash_child = executable(b, debug, "crash-child", "tests/crash_child.zig");
        crash_child.build_id = .sha1;
        crash_child.use_lld = true;
        crash_child.use_llvm = true;
        crash_child.pie = true;
        crash_child.root_module.omit_frame_pointer = false;
        const crash_module = b.addLibrary(.{
            .name = "crash-fixture",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/crash_module.zig"),
                .target = target,
                .optimize = .debug,
                .omit_frame_pointer = false,
            }),
        });
        crash_module.build_id = .sha1;
        crash_module.use_lld = true;
        crash_module.use_llvm = true;
        const runner = b.addExecutable(.{
            .name = "crash-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/crash.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
                .link_libc = true,
            }),
        });
        const crashes = b.addRunArtifact(runner);
        crashes.addArtifactArg(crash_child);
        crashes.addArg("artifacts");
        crashes.addArtifactArg(crash_module);
        crashes.stdio = .inherit;
        b.step("test-crash", "Check crash reports from child processes").dependOn(&crashes.step);
        test_step.dependOn(&crashes.step);

        // Hardened builds (docs/host.md "Hardened builds"): the fixture is a hardened engine game built in ReleaseSafe, stripped by
        // `gk-strip`; the runner checks its names and decodes two failures with `gk-crash` and the unstripped binary.
        harden = true;
        const hardened = addHost(b, target, .safe, effekseer, null, null, null, null, null, null, false, false) orelse return;
        harden = false;
        const harden_fixture = executable(b, hardened, "harden-fixture", "tests/harden_fixture.zig");
        harden_fixture.root_module.strip = false;
        harden_fixture.root_module.omit_frame_pointer = false;
        harden_fixture.build_id = .sha1;
        harden_fixture.use_llvm = true;
        harden_fixture.use_lld = true;
        harden_fixture.pie = true;
        const strip_run = b.addRunArtifact(gk_strip);
        strip_run.addArtifactArg(harden_fixture);
        const harden_stripped = strip_run.addOutputFileArg("harden-fixture-stripped");
        const harden_runner = b.addExecutable(.{
            .name = "harden-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/harden.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
                .link_libc = true,
            }),
        });
        const harden_run = b.addRunArtifact(harden_runner);
        harden_run.addFileArg(harden_stripped);
        harden_run.addArtifactArg(harden_fixture);
        harden_run.addArtifactArg(gk_crash_native);
        harden_run.addFileArg(b.path("tests/harden_fixture.zig"));
        harden_run.addArg("artifacts/harden");
        harden_run.setCwd(b.path("."));
        harden_run.stdio = .inherit;
        // `engine.main` in the stripped binary: the game runs under a script in a hidden window and quits. It needs a GPU window, so
        // it is a step of its own: `test` runs it, `test-harden` does not (a machine whose driver crashes on a window runs that).
        const window_run = std.Build.Step.Run.create(b, "run the stripped harden fixture");
        window_run.addFileArg(harden_stripped);
        window_run.addArg("--gk-script");
        window_run.addFileArg(b.path("tests/harden.zon"));
        window_run.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/harden-window" });
        window_run.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/harden-prefs");
        window_run.setCwd(b.path("."));
        window_run.has_side_effects = true;
        window_run.stdio = .inherit;
        b.step("test-harden-window", "Run the stripped hardened fixture's engine under a script in a hidden window (needs a GPU)").dependOn(&window_run.step);
        test_step.dependOn(&window_run.step);
        const test_harden = b.step("test-harden", "Check that a hardened build links no unsaved World, error or log name and that its crash reports decode with gk-crash");
        test_harden.dependOn(&harden_run.step);
        test_step.dependOn(&harden_run.step);
        const shell_exe = executable(b, debug, "shell-test", "tests/shell.zig");
        const shell = b.addRunArtifact(shell_exe);
        shell.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/shell-prefs");
        shell.stdio = .inherit;
        const test_shell = b.step("test-shell", "Measure allocations in the SDL callback shell");
        test_shell.dependOn(&shell.step);
        test_step.dependOn(&shell.step);

        // The same measurement while a script injects pointer gestures and keys through the real event paths.
        const shell_script = b.addRunArtifact(shell_exe);
        shell_script.addArg("--gk-script");
        shell_script.addFileArg(b.path("tests/data/agent/shell_load.zon"));
        shell_script.addArg("--gk-headless");
        shell_script.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/shell-script-prefs");
        shell_script.setCwd(b.path("."));
        shell_script.stdio = .inherit;
        test_shell.dependOn(&shell_script.step);
        test_step.dependOn(&shell_script.step);

        const agent_runner = b.addExecutable(.{
            .name = "agent-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/agent.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
            }),
        });
        const agent_tests = b.addRunArtifact(agent_runner);
        agent_tests.addArtifactArg(agent_exe);
        agent_tests.addArgs(&.{ ".", "artifacts/agent-test" });
        agent_tests.setCwd(b.path("."));
        agent_tests.has_side_effects = true;
        agent_tests.stdio = .inherit;
        b.step("test-agent", "Run the agent example as a child process: exit codes, messages, shot determinism").dependOn(&agent_tests.step);
        test_step.dependOn(&agent_tests.step);

        // The same example built without `capture`: the flags and steps are refused with exit 2, shots still work.
        const off_runner = b.addExecutable(.{
            .name = "agent-capture-off-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/agent_capture_off.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
            }),
        });
        const off_tests = b.addRunArtifact(off_runner);
        off_tests.addArtifactArg(executable(b, capture_off, "host-agent-example-capture-off", "example/agent.zig"));
        off_tests.addArgs(&.{ ".", "artifacts/agent-capture-off-test" });
        off_tests.setCwd(b.path("."));
        off_tests.has_side_effects = true;
        off_tests.stdio = .inherit;
        b.step("test-agent-capture-off", "Run the agent example built without -Dcapture as a child process: --gk-capture, --gk-record and media steps exit 2").dependOn(&off_tests.step);
        test_step.dependOn(&off_tests.step);

        if (live_tests_on) {
            const live_runner = b.addExecutable(.{
                .name = "agent-live-test",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tests/agent_live.zig"),
                    .target = debug.host.resolved_target.?,
                    .optimize = .debug,
                    .imports = &.{.{ .name = "wire", .module = wire }},
                }),
            });
            const live_tests = b.addRunArtifact(live_runner);
            live_tests.addArtifactArg(agent_exe);
            live_tests.addArtifactArg(gk_ctl);
            live_tests.addArgs(&.{ ".", "artifacts/agent-live-test" });
            live_tests.setCwd(b.path("."));
            live_tests.has_side_effects = true;
            live_tests.stdio = .inherit;
            b.step("test-agent-live", "Drive the agent example over its live-control socket with gk-ctl").dependOn(&live_tests.step);
            test_step.dependOn(&live_tests.step);

            // Live restart with state under the gk-dev watcher (docs/dev-loop.md "Live restart with state"): the test with a
            // small World on the debug host; the bench measures 10k migrated entities on a ReleaseFast host with live control.
            const live_restart = addLiveRestart(b, debug, gk_ctl, 100, "debug, 100 entities", "artifacts/live-restart-test");
            b.step("test-live-restart", "Restart a game under gk-dev into a build with a changed World; check the restored state and gk-ctl").dependOn(&live_restart.step);
            test_step.dependOn(&live_restart.step);
            if (addHost(b, target, .fast, effekseer, true, false, false, false, profiler orelse false, capture orelse false, false, false)) |fast_live| {
                const bench = addLiveRestart(b, fast_live, gk_ctl, 10_000, "ReleaseFast, 10k entities", "artifacts/live-restart-bench");
                b.step("live-restart-bench", "Time build finished -> first restored frame with 10k migrated entities (ReleaseFast host with live control)").dependOn(&bench.step);
                const history_bench = executable(b, fast_live, "history-bench", "tools/history_bench.zig");
                b.step("history-bench", "Measure the rewind history: per-tick capture at 1k and 10k entities, per-frame log, rewind latency (ReleaseFast host with live control)").dependOn(&b.addRunArtifact(history_bench).step);
                const material_bench = executable(b, fast_live, "material-bench", "tools/material-bench.zig");
                b.step("material-bench", "Measure UI materials per frame: paint, fill and batching of 512 sprites sharing a preset, with overrides and animated values , and 512 nine-slices and texts plain and with a preset (ReleaseFast)").dependOn(&b.addRunArtifact(material_bench).step);
                const history_bench_debug = executable(b, debug, "history-bench-debug", "tools/history_bench.zig");
                b.step("history-bench-debug", "history-bench on the Debug host (the dev profile): the restart-in-history cost with lazy image hashes").dependOn(&b.addRunArtifact(history_bench_debug).step);
            }
        }
    }

    // The host test also analyzes src/audio.zig (asset_reload names its types), which brings its tests along.
    const fixtures = b.createModule(.{ .root_source_file = b.path("tests/data/audio/fixtures.zig") });
    debug.host.addImport("audio_fixtures", fixtures);
    const audio_tests = b.allocator.create(std.Build.Module) catch @panic("out of memory");
    audio_tests.init(b, .{ .existing = debug.host });
    audio_tests.root_source_file = b.path("src/audio.zig");
    const audio_run = b.addRunArtifact(b.addTest(.{ .root_module = audio_tests }));
    test_step.dependOn(&audio_run.step);
    b.step("test-audio", "Run the audio mixer tests (mixer, Ogg decoding, streams)").dependOn(&audio_run.step);

    const tsan_audio = b.allocator.create(std.Build.Module) catch @panic("out of memory");
    tsan_audio.init(b, .{ .existing = audio_tests });
    tsan_audio.sanitize_thread = true;
    const tsan_tests = b.addTest(.{
        .name = "audio-tsan",
        .root_module = tsan_audio,
        .filters = &.{ "threaded callback", "concurrent thread ring drain", "concurrent worker lane recycling" },
    });
    b.step("test-audio-tsan", "Run the threaded audio test with ThreadSanitizer").dependOn(&b.addRunArtifact(tsan_tests).step);

    // Streamed music: `--check` runs headless on SDL's dummy driver and asserts the streams advanced and crossfaded.
    const audio_demo = executable(b, native, "audio-demo", "tools/audio-demo.zig");
    audio_demo.root_module.addImport("audio_fixtures", fixtures);
    b.installArtifact(audio_demo);
    const audio_demo_run = b.addRunArtifact(audio_demo);
    audio_demo_run.addPassthruArgs();
    audio_demo_run.stdio = .inherit;
    b.step("audio-demo", "Play or check a streamed Ogg track: audio-demo -- [FILE.ogg] [--seconds N] [--loop-start FRAME] | --check | --bench [FILE.ogg] | --inserts [--seconds N]").dependOn(&audio_demo_run.step);
    const audio_demo_debug = executable(b, debug, "audio-demo", "tools/audio-demo.zig");
    audio_demo_debug.root_module.addImport("audio_fixtures", fixtures);
    const audio_check = b.addRunArtifact(audio_demo_debug);
    audio_check.addArg("--check");
    audio_check.stdio = .inherit;
    test_step.dependOn(&audio_check.step);

    const scene = b.createModule(.{
        .root_source_file = b.path("tools/scene.zig"),
        .imports = &.{
            .{ .name = "gk_host", .module = native.host },
            .{ .name = "gk_ui_font_assets", .module = native.ui.module("gk_ui_font_assets") },
        },
    });
    const shot = executable(b, native, "host-shot", "tools/shot.zig");
    shot.root_module.addImport("scene", scene);
    shot.root_module.addImport("gk_ui_shot_view", native.ui.module("gk_ui_shot_view"));
    b.installArtifact(shot);
    const shot_run = b.addRunArtifact(shot);
    shot_run.addPassthruArgs();
    b.step("shot", "Build host-shot, or run it with arguments").dependOn(&shot_run.step);

    const sdf = executable(b, native, "host-sdf-shot", "tools/sdf-shot.zig");
    b.installArtifact(sdf);
    const sdf_run = b.addRunArtifact(sdf);
    sdf_run.addPassthruArgs();
    b.step("sdf-shot", "Render an offscreen SDF glyph fixture").dependOn(&sdf_run.step);

    const example = executable(b, native, "host-example", "example/main.zig");
    example.root_module.addImport("scene", scene);
    b.installArtifact(example);
    const example_run = b.addRunArtifact(example);
    example_run.addPassthruArgs();
    b.step("example", "Build the portrait example, or run it with arguments").dependOn(&example_run.step);

    const stress = executable(b, native, "text-stress", "tools/text-stress.zig");
    stress.root_module.addImport("gk_rng", native.rng);
    b.installArtifact(stress);
    const stress_run = b.addRunArtifact(stress);
    stress_run.addPassthruArgs();
    stress_run.stdio = .inherit;
    b.step("text-stress", "Run the UI text renderer stress sequence").dependOn(&stress_run.step);

    const stb = b.lazyDependency("stb", .{}) orelse return;
    const horde_art = addArt(b, stb, "horde-gen", "tools/horde-gen.zig", "horde-art");
    const army_art = addArt(b, stb, "army-gen", "tools/army-gen.zig", "army-art");

    const gabkit_dep = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    // The horde demo's sprite set goes through the unified asset bake: a `horde.sprites` folder with its import settings.
    const horde_root = b.addWriteFiles();
    _ = horde_root.addCopyDirectory(horde_art, "horde.sprites", .{});
    _ = horde_root.add("horde.sprites.import.zon", ".{ .page_size = 384 }\n");
    const horde_set = gabkit_build.addAssets(b, gabkit_dep, .{ .source = horde_root.getDirectory(), .cache_name = "horde", .packs = &.{"main"} });
    const army_set = gabkit_build.addSpriteSet(b, gabkit_dep, .{ .name = "army", .source = army_art, .page_size = 1024, .page_count = 1 });

    const horde = addHordeDemo(b, native, gabkit_dep, horde_set);
    b.installArtifact(horde);
    // The visual regression gate on the horde demo: its approved shots are `shots/approved/<post tier>/<scene>.png`.
    _ = addShotGateWith(b, shot_diff, .{
        .exe = horde,
        .scenes = &.{
            .{ .name = "horde" },
            .{ .name = "night", .args = &.{ "--lights", "medium" } },
        },
        .tiers = &.{
            .{ .name = "post-off", .args = &.{ "--post", "off" } },
            .{ .name = "post-high", .args = &.{ "--post", "high" } },
        },
        .downscale = 3,
    });
    const horde_run = b.addRunArtifact(horde);
    horde_run.addPassthruArgs();
    horde_run.stdio = .inherit;
    horde_run.setCwd(b.path(".."));
    const horde_step = b.step("horde", "Run the animated horde demo");
    horde_step.dependOn(&horde_run.step);

    // The check only needs the debug modules `zig build test` already compiles.
    const horde_debug = addHordeDemo(b, debug, gabkit_dep, horde_set);
    const horde_profile = b.addRunArtifact(horde_debug);
    horde_profile.addPassthruArgs();
    horde_profile.stdio = .inherit;
    horde_profile.setCwd(b.path(".."));
    b.step("horde-profile", "Run the horde demo on the Debug host with agent control and the profiler").dependOn(&horde_profile.step);
    const horde_devtools_bin = b.addInstallArtifact(horde_debug, .{ .dest_sub_path = "horde-devtools" });
    b.step("horde-devtools-bin", "Install the Debug horde for live devtools checks").dependOn(&horde_devtools_bin.step);
    const horde_devtools = b.addRunArtifact(horde_debug);
    horde_devtools.addArg("--devtools");
    horde_devtools.addArg("--devtools-prof");
    horde_devtools.addArtifactArg(gk_prof);
    horde_devtools.addPassthruArgs();
    horde_devtools.stdio = .inherit;
    horde_devtools.setCwd(b.path("."));
    horde_devtools.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/dt1/prefs");
    b.step("horde-devtools", "Run the development horde, or --check its dev tools").dependOn(&horde_devtools.step);
    const horde_check = b.addRunArtifact(horde_debug);
    horde_check.addArg("--check");
    horde_check.stdio = .inherit;
    horde_check.setCwd(b.path(".."));
    test_step.dependOn(&horde_check.step);

    const army = addDemo(b, native, gabkit_dep, army_set, "army");
    b.installArtifact(army);
    const army_run = b.addRunArtifact(army);
    army_run.addPassthruArgs();
    army_run.stdio = .inherit;
    army_run.setCwd(b.path(".."));
    b.step("army", "Run the army demo: tents, squads and one instanced draw for the crowd").dependOn(&army_run.step);

    const army_check = b.addRunArtifact(addDemo(b, debug, gabkit_dep, army_set, "army"));
    army_check.addArgs(&.{ "--check", "--count", "3000" });
    army_check.stdio = .inherit;
    army_check.setCwd(b.path(".."));
    test_step.dependOn(&army_check.step);

    const efk_demo_step = b.step("efk-demo", "Run the Effekseer demo (needs -Deffekseer=true)");
    if (effekseer) {
        const efk_demo = executable(b, native, "efk-demo", "tools/efk-demo.zig");
        b.installArtifact(efk_demo);
        const efk_demo_run = b.addRunArtifact(efk_demo);
        efk_demo_run.addPassthruArgs();
        efk_demo_run.stdio = .inherit;
        efk_demo_run.setCwd(b.path(".."));
        efk_demo_step.dependOn(&efk_demo_run.step);

        const efk_demo_check = b.addRunArtifact(executable(b, debug, "efk-demo", "tools/efk-demo.zig"));
        efk_demo_check.addArg("--check");
        efk_demo_check.stdio = .inherit;
        efk_demo_check.setCwd(b.path(".."));
        test_step.dependOn(&efk_demo_check.step);
        // The soft-particle scene (G3-4 phase 2): the effect fades against a 3D scene's depth.
        const efk_soft_check = b.addRunArtifact(executable(b, debug, "efk-demo", "tools/efk-demo.zig"));
        efk_soft_check.addArgs(&.{ "--soft", "--check" });
        efk_soft_check.stdio = .inherit;
        efk_soft_check.setCwd(b.path(".."));
        test_step.dependOn(&efk_soft_check.step);
    } else {
        efk_demo_step.dependOn(&b.addFail("Effekseer is disabled; run zig build efk-demo -Deffekseer=true").step);
    }

    // The controls gallery: a window, `--shot` for a render and `--check` for a scripted run with asserts. Its `.ui.zon`
    // sources are baked at build time; paths in the arguments are relative to this directory.
    const gallery = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/controls"), .out_name = "controls.uib" });
    const controls_demo = addControlsDemo(b, native, gallery);
    b.installArtifact(controls_demo);
    const controls_run = b.addRunArtifact(controls_demo);
    controls_run.addPassthruArgs();
    controls_run.stdio = .inherit;
    controls_run.setCwd(b.path("."));
    b.step("controls-demo", "Run the GabKit UI controls gallery: controls-demo -- [--shot out.png] [--check]").dependOn(&controls_run.step);
    // The focus demo (C6): a pad, keys and the UI focus. `--shot` renders the focus moving, `--check` asserts a scripted run.
    const focus_bake = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/focus"), .out_name = "focus.uib" });
    const focus_demo = addFocusDemo(b, native, focus_bake);
    b.installArtifact(focus_demo);
    const focus_run = b.addRunArtifact(focus_demo);
    focus_run.addPassthruArgs();
    focus_run.stdio = .inherit;
    focus_run.setCwd(b.path("."));
    b.step("focus-demo", "Run the pad focus demo: focus-demo -- [--shot out.png] [--check]").dependOn(&focus_run.step);
    // The soft-mask demo (U8): `--shot`, `--frames` for a scroll sequence, `--check` for pixel asserts.
    const mask_demo = addMaskDemo(b, native);
    b.installArtifact(mask_demo);
    const mask_run = b.addRunArtifact(mask_demo);
    mask_run.addPassthruArgs();
    mask_run.stdio = .inherit;
    mask_run.setCwd(b.path("."));
    b.step("mask-demo", "Render the soft-mask demo: mask-demo -- [--shot out.png | --frames DIR N | --check | --materials out.png | --material-screen out.png | --material-kinds DIR]").dependOn(&mask_run.step);
    const mask_check = b.addRunArtifact(addMaskDemo(b, debug));
    mask_check.addArg("--check");
    mask_check.stdio = .inherit;
    mask_check.setCwd(b.path("."));
    test_step.dependOn(&mask_check.step);
    // The sharp sprite filter demo (GKIT-108): point, linear and sharp side by side; `--check` asserts the looks differ.
    const sharp_demo = addSharpDemo(b, native);
    b.installArtifact(sharp_demo);
    const sharp_run = b.addRunArtifact(sharp_demo);
    sharp_run.addPassthruArgs();
    sharp_run.stdio = .inherit;
    sharp_run.setCwd(b.path("."));
    b.step("sharp-demo", "Render the sharp sprite demo: sharp-demo -- [--out DIR] [--scale S] [--check]").dependOn(&sharp_run.step);
    const sharp_check = b.addRunArtifact(addSharpDemo(b, debug));
    sharp_check.addArg("--check");
    sharp_check.stdio = .inherit;
    sharp_check.setCwd(b.path("."));
    test_step.dependOn(&sharp_check.step);
    // The 2D sprite features demo (GKIT-115): pivot, tiling, glow and cracks; `--check` asserts the pixels each scene needs.
    const sprites_demo = addSpritesDemo(b, native);
    b.installArtifact(sprites_demo);
    const sprites_run = b.addRunArtifact(sprites_demo);
    sprites_run.addPassthruArgs();
    sprites_run.stdio = .inherit;
    sprites_run.setCwd(b.path("."));
    b.step("sprites-demo", "Render the 2D sprite features demo: sprites-demo -- [--out DIR] [--check]").dependOn(&sprites_run.step);
    const sprites_check = b.addRunArtifact(addSpritesDemo(b, debug));
    sprites_check.addArg("--check");
    sprites_check.stdio = .inherit;
    sprites_check.setCwd(b.path("."));
    test_step.dependOn(&sprites_check.step);
    // The Metal check (GKIT-11): the headless demos that cover the shader paths, one after another; the iOS apps run the same list.
    const metal_check = executable(b, native, "metal-check", "tools/metal-check.zig");
    metal_check.root_module.addImport("gk_ui_fx", native.ui.module("gk_ui_fx"));
    b.installArtifact(metal_check);
    const metal_run = b.addRunArtifact(metal_check);
    metal_run.addPassthruArgs();
    metal_run.stdio = .inherit;
    metal_run.setCwd(b.path("."));
    b.step("metal-check", "Render the Metal check scenes on this GPU without a window: metal-check -- [--out DIR]").dependOn(&metal_run.step);
    // The world 2D demo (GKIT-115.6 to 115.9): one scene file per feature in tools/world2d; `--check` asserts the pixels each scene needs.
    const world2d_demo = addWorld2dDemo(b, native);
    b.installArtifact(world2d_demo);
    const world2d_run = b.addRunArtifact(world2d_demo);
    world2d_run.addPassthruArgs();
    world2d_run.stdio = .inherit;
    world2d_run.setCwd(b.path("."));
    b.step("world2d-demo", "Render the world 2D demo: world2d-demo -- [--out DIR] [--check]").dependOn(&world2d_run.step);
    const world2d_check = b.addRunArtifact(addWorld2dDemo(b, debug));
    world2d_check.addArg("--check");
    world2d_check.stdio = .inherit;
    world2d_check.setCwd(b.path("."));
    b.step("world2d-demo-check", "Render the world 2D demo scenes and assert their pixels").dependOn(&world2d_check.step);
    test_step.dependOn(&world2d_check.step);
    // The 2D post, lights and shadows measurement (GKIT-115.33): `perf2d-smoke` runs it on this machine's GPU without a window; the phone's APK is built by tests/perf2d.
    const perf2d_exe = executable(b, native, "perf2d-smoke", "tools/perf2d.zig");
    const perf2d_run = b.addRunArtifact(perf2d_exe);
    perf2d_run.addPassthruArgs();
    perf2d_run.stdio = .inherit;
    perf2d_run.setCwd(b.path("."));
    b.step("perf2d-smoke", "Run the 2D post, lights and shadow2d measurement on this machine's GPU: perf2d-smoke -- [--mode all|N] [--out DIR]").dependOn(&perf2d_run.step);
    test_step.dependOn(&perf2d_exe.step);
    // The text-effects demo (X2): `--shot [--time T]`, `--frames` for a sequence, `--check` for pixel asserts.
    const text_fx_demo = addTextFxDemo(b, native);
    b.installArtifact(text_fx_demo);
    const text_fx_run = b.addRunArtifact(text_fx_demo);
    text_fx_run.addPassthruArgs();
    text_fx_run.stdio = .inherit;
    text_fx_run.setCwd(b.path("."));
    b.step("text-fx-demo", "Render the text effects demo: text-fx-demo -- [--shot out.png [--time T] | --frames DIR N | --check]").dependOn(&text_fx_run.step);
    const text_fx_check = b.addRunArtifact(addTextFxDemo(b, debug));
    text_fx_check.addArg("--check");
    text_fx_check.stdio = .inherit;
    text_fx_check.setCwd(b.path("."));
    test_step.dependOn(&text_fx_check.step);
    const lighting_demo = executable(b, native, "lighting-demo", "tools/lighting-demo.zig");
    const lighting_run = b.addRunArtifact(lighting_demo);
    b.installArtifact(lighting_demo);
    lighting_run.addPassthruArgs();
    lighting_run.stdio = .inherit;
    b.step("lighting-demo", "Show 2D lighting: [--shadows] [--check | --shot file.png]").dependOn(&lighting_run.step);

    // The HDR post demo (G3-0): `--shot` (every variant plus the hero), `--video` for the pan, `--check` for asserts.
    const hdr_demo = executable(b, native, "hdr-demo", "tools/hdr-demo.zig");
    b.installArtifact(hdr_demo);
    const hdr_run = b.addRunArtifact(hdr_demo);
    hdr_run.addPassthruArgs();
    hdr_run.stdio = .inherit;
    hdr_run.setCwd(b.path(".."));
    b.step("hdr-demo", "Render the HDR post demo: hdr-demo -- [--shot out.png] [--video out.mp4 --seconds S] [--variant NAME] [--check] [--frame-wipe]").dependOn(&hdr_run.step);
    const hdr_check_exe = executable(b, debug, "hdr-demo-check", "tools/hdr-demo.zig");
    const hdr_check = b.addRunArtifact(hdr_check_exe);
    hdr_check.addArg("--check");
    hdr_check.stdio = .inherit;
    hdr_check.setCwd(b.path(".."));
    test_step.dependOn(&hdr_check.step);
    // The frame stage's edge wipe over the same scene (X7).
    const wipe_check = b.addRunArtifact(hdr_check_exe);
    wipe_check.addArgs(&.{ "--frame-wipe", "--check" });
    wipe_check.stdio = .inherit;
    wipe_check.setCwd(b.path(".."));
    test_step.dependOn(&wipe_check.step);
    // The skeletal animation demo (G3-2): headless, bakes a generated glTF with the baker and evaluates the clips. It builds
    // its own GabKit instance (the mesh baker and the animation runtime are off by default for a dependency) and needs no SDL.
    const anim_gabkit = b.dependency("gabkit", .{ .target = native.host.resolved_target.?, .optimize = .ReleaseSafe, .mesh = true, .anim3d = true });
    const anim3d_demo = b.addExecutable(.{ .name = "anim3d-demo", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/anim3d-demo.zig"),
        .target = native.host.resolved_target.?,
        .optimize = .ReleaseSafe,
        .imports = &.{
            .{ .name = "gabkit_anim3d", .module = anim_gabkit.module("gk_anim3d") },
            .{ .name = "fixture_gltf", .module = b.createModule(.{ .root_source_file = anim_gabkit.path("tools/asset-bake/fixture_gltf.zig") }) },
            .{ .name = "gk_assets", .module = anim_gabkit.module("gk_assets") },
            .{ .name = "gk_mesh", .module = anim_gabkit.module("gk_mesh") },
        },
    }) });
    b.installArtifact(anim3d_demo);
    const anim3d_run = b.addRunArtifact(anim3d_demo);
    anim3d_run.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    anim3d_run.addPassthruArgs();
    anim3d_run.stdio = .inherit;
    anim3d_run.setCwd(b.path("."));
    b.step("anim3d-demo", "Bake a generated skinned glTF and evaluate its clips: anim3d-demo -- [--shot out.png] [--work DIR]").dependOn(&anim3d_run.step);
    const anim3d_check = b.addRunArtifact(anim3d_demo);
    anim3d_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    anim3d_check.addArgs(&.{ "--check", "--work", "artifacts/anim3d-demo-check" });
    anim3d_check.stdio = .inherit;
    anim3d_check.setCwd(b.path("."));
    test_step.dependOn(&anim3d_check.step);
    // The interaction field's GPU time and a scripted run to compare bit for bit (GKIT-102.1).
    const field_bench = addFieldBench(b, native);
    b.installArtifact(field_bench);
    const field_bench_run = b.addRunArtifact(field_bench);
    field_bench_run.addPassthruArgs();
    field_bench_run.stdio = .inherit;
    field_bench_run.setCwd(b.path("."));
    b.step("field-bench", "Time the interaction field's step, or write a scripted run to compare: field-bench -- [--stamps N] [--crowd N] [--dt S] | --script FILE | --diff A B").dependOn(&field_bench_run.step);
    // The 3D renderer demo (G3-1): `--shot`, `--video`, `--bench`, and `--check` for pixel probes and asserts.
    const scene3d_demo = addScene3dDemo(b, native);
    b.installArtifact(scene3d_demo);
    const scene3d_run = b.addRunArtifact(scene3d_demo);
    scene3d_run.addPassthruArgs();
    scene3d_run.stdio = .inherit;
    scene3d_run.setCwd(b.path("."));
    b.step("scene3d-demo", "Render the 3D demo: scene3d-demo -- [--shot out.png [--ortho] [--lit] | --video out.mp4 --seconds S | --bench | --check | --cards [--shot out.png [--t S] | --video out.mp4 --seconds S | --check]]").dependOn(&scene3d_run.step);
    const scene3d_check = b.addRunArtifact(addScene3dDemo(b, debug));
    scene3d_check.addArg("--check");
    scene3d_check.stdio = .inherit;
    scene3d_check.setCwd(b.path("."));
    test_step.dependOn(&scene3d_check.step);
    // The scene runtime demo (docs/scene.md "Drawing a scene"): the landmarks fixture through `host.scene.Draw`.
    // The fixture names glTF meshes, so the bake needs a GabKit with mesh support.
    const scene_baked = gabkit_build.addAssets(b, anim_gabkit, .{
        .source = anim_gabkit.path("tests/fixtures/scene-project/assets"),
        .scene_components = anim_gabkit.path("tests/fixtures/scene-project/scene_types.zig"),
        .cache_name = "scene-demo",
        .packs = &.{"main"},
    });
    const scene_demo_run = b.addRunArtifact(addSceneDemo(b, native, gabkit_dep, scene_baked));
    scene_demo_run.addPassthruArgs();
    scene_demo_run.stdio = .inherit;
    scene_demo_run.setCwd(b.path("."));
    b.step("scene-demo", "Render the scene runtime demo: scene-demo -- --shot out.png | --check").dependOn(&scene_demo_run.step);
    const scene_demo_check = b.addRunArtifact(addSceneDemo(b, debug, gabkit_dep, scene_baked));
    scene_demo_check.addArg("--check");
    scene_demo_check.stdio = .inherit;
    b.step("test-scene-demo", "Draw the landmarks fixture through host.scene.Draw and probe the frame").dependOn(&scene_demo_check.step);
    test_step.dependOn(&scene_demo_check.step);
    // The sprite cards (G3-1c): the same executable, `--cards --check` for the card, flash and picking probes.
    const cards_check = b.addRunArtifact(addScene3dDemo(b, debug));
    cards_check.addArgs(&.{ "--cards", "--check" });
    cards_check.stdio = .inherit;
    cards_check.setCwd(b.path("."));
    test_step.dependOn(&cards_check.step);
    // The crowd demo and bench (G3-2 phase 2): the SDL host with the animation runtime and the baker's fixture. It takes its mesh,
    // asset and animation modules from the one GabKit instance that has the animation runtime on.
    const crowd_native = addHost(b, target, optimize, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, true, false) orelse return;
    const crowd_debug = addHost(b, target, .debug, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, true, false) orelse return;
    const crowd_demo = addCrowdDemo(b, crowd_native);
    b.installArtifact(crowd_demo);
    const crowd_run = b.addRunArtifact(crowd_demo);
    crowd_run.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    // The impostor baker, for `--impostors` (docs/impostors.md).
    crowd_run.addArg("--imp-baker");
    crowd_run.addFileArg(anim_gabkit.namedLazyPath("gk-impostor-bake"));
    crowd_run.addPassthruArgs();
    crowd_run.stdio = .inherit;
    crowd_run.setCwd(b.path("."));
    b.step("crowd-demo", "Render the crowd demo: crowd-demo -- [--shot out.png [--t S] | --video out.mp4 --seconds S | --bench | --check]").dependOn(&crowd_run.step);
    // The device run (docs/host.md "Device runs"): the fixed scene sequence of tools/devrun.zig. `devrun-smoke` runs it on this machine's
    // GPU without a window; `devrun-apk` builds the phone's APK in tests/devrun, which bakes the same pack and impostor set at build time.
    // `test` compiles the executable (the bakes are CPU only) but does not run it: the run needs a GPU.
    const devrun_gen = b.addExecutable(.{ .name = "devrun-gen", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/devrun-gen.zig"),
        .target = native.host.resolved_target.?,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "fixture_gltf", .module = b.createModule(.{ .root_source_file = anim_gabkit.path("tools/asset-bake/fixture_gltf.zig") }) }},
    }) });
    const devrun_sources = b.addRunArtifact(devrun_gen).addOutputDirectoryArg("devrun-sources");
    const devrun_bake = b.addRunFile(anim_gabkit.namedLazyPath("gk-asset-bake"));
    devrun_bake.addDirectoryArg(devrun_sources);
    const devrun_baked = devrun_bake.addOutputDirectoryArg("devrun-baked");
    const devrun_impostor = addImpostor(b, crowd_native);
    const devrun_imp_set = gabkit_build.addImpostors(b, anim_gabkit, .{
        .name = "devrun",
        .source = devrun_sources.path(b, "models"),
        .model = "soldier.gltf",
        .runtime = devrun_impostor,
        .clips = &.{ "walk:8", "attack:6" },
        .scale = 0.8,
        .emission = true,
    });
    const devrun_options = b.addOptions();
    devrun_options.addOption(f32, "surface_scale", 1);
    const devrun_exe = executable(b, crowd_native, "devrun-smoke", "tools/devrun.zig");
    devrun_exe.root_module.addImport("gk_assets", crowd_native.host.import_table.get("gk_assets").?);
    devrun_exe.root_module.addImport("gk_mesh", crowd_native.host.import_table.get("gk_mesh").?);
    devrun_exe.root_module.addImport("gk_impostor", devrun_impostor);
    devrun_exe.root_module.addImport("gk_env3d", addEnv3d(b, crowd_native));
    const devrun_motion = crowd_native.host.import_table.get("gk_ui").?.import_table.get("gk_motion").?;
    devrun_exe.root_module.addImport("gk_motion", devrun_motion);
    devrun_exe.root_module.addImport("gk_particles", addParticles(b, anim_gabkit, crowd_native.host, devrun_motion));
    devrun_exe.root_module.addImport("devrun_imp", devrun_imp_set.zig_module);
    devrun_exe.root_module.addAnonymousImport("devrun-imp-color.png", .{ .root_source_file = devrun_imp_set.color });
    devrun_exe.root_module.addAnonymousImport("devrun-imp-normal.png", .{ .root_source_file = devrun_imp_set.normal.? });
    devrun_exe.root_module.addAnonymousImport("devrun-imp-emission.png", .{ .root_source_file = devrun_imp_set.emission.? });
    devrun_exe.root_module.addOptions("devrun_options", devrun_options);
    const devrun_run = b.addRunArtifact(devrun_exe);
    devrun_run.addArg("--assets");
    devrun_run.addDirectoryArg2(devrun_baked, .{ .make_absolute = true });
    devrun_run.addArgs(&.{ "--out", "artifacts/devrun-smoke" });
    devrun_run.addPassthruArgs();
    devrun_run.stdio = .inherit;
    devrun_run.setCwd(b.path("."));
    b.step("devrun-smoke", "Run the device-run sequence on this machine's GPU: devrun-smoke -- [--mode new|presets|impostor|sharp|all|crowd|crowd:N|post|x8|x7|x6|x5|text|fx2d]").dependOn(&devrun_run.step);
    test_step.dependOn(&devrun_exe.step);
    const devrun_build = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    devrun_build.setCwd(b.path("tests/devrun"));
    devrun_build.has_side_effects = true;
    devrun_build.addArg("--prefix");
    const devrun_out = devrun_build.addOutputDirectoryArg("devrun");
    const devrun_apk = b.step("devrun-apk", "Build the device run APK into zig-out/devrun: dev.gabkit.devrun.apk (timing: Fast, profiler on)");
    devrun_apk.dependOn(&b.addInstallFile(devrun_out.path(b, "dev.gabkit.devrun.apk"), "devrun/dev.gabkit.devrun.apk").step);
    const crowd_bench = b.addRunArtifact(crowd_demo);
    crowd_bench.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    crowd_bench.addArgs(&.{ "--bench", "--work", "artifacts/crowd-bench" });
    crowd_bench.addPassthruArgs();
    crowd_bench.stdio = .inherit;
    crowd_bench.setCwd(b.path("."));
    b.step("crowd-bench", "Bench 1,200 VAT units and GPU-skinned heroes: crowd-bench -- [--units N] [--frames N]").dependOn(&crowd_bench.step);
    const crowd_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
    crowd_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    crowd_check.addArgs(&.{ "--check", "--work", "artifacts/crowd-demo-check" });
    crowd_check.stdio = .inherit;
    crowd_check.setCwd(b.path("."));
    test_step.dependOn(&crowd_check.step);
    // The night variant (G3-3): lights and shadows over the same crowd.
    const lights_run = b.addRunArtifact(crowd_demo);
    lights_run.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    lights_run.addArg("--night");
    lights_run.addPassthruArgs();
    lights_run.stdio = .inherit;
    lights_run.setCwd(b.path("."));
    b.step("lights-demo", "Render the night demo (lights and shadows; --fog adds the volumetric fog): lights-demo -- [--fog] [--shot out.png [--t S] | --video out.mp4 --seconds S | --bench | --check]").dependOn(&lights_run.step);
    const lights_bench = b.addRunArtifact(crowd_demo);
    lights_bench.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    lights_bench.addArgs(&.{ "--night", "--bench", "--work", "artifacts/lights-bench" });
    lights_bench.addPassthruArgs();
    lights_bench.stdio = .inherit;
    lights_bench.setCwd(b.path("."));
    b.step("lights-bench", "Bench the crowd plus 200 lights, sun cascades and a shadowed lantern: lights-bench -- [--fog] [--units N] [--frames N]").dependOn(&lights_bench.step);
    const lights_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
    lights_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    lights_check.addArgs(&.{ "--night", "--check", "--work", "artifacts/lights-demo-check" });
    lights_check.stdio = .inherit;
    lights_check.setCwd(b.path("."));
    test_step.dependOn(&lights_check.step);
    // The fogged night (G3-4): froxel volumetric fog over the same scene.
    const fog_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
    fog_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    fog_check.addArgs(&.{ "--fog", "--check", "--work", "artifacts/fog-demo-check" });
    fog_check.stdio = .inherit;
    fog_check.setCwd(b.path("."));
    test_step.dependOn(&fog_check.step);
    const wade_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
    wade_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    wade_check.addArgs(&.{ "--wade", "--check", "--work", "artifacts/wade-demo-check" });
    wade_check.stdio = .inherit;
    wade_check.setCwd(b.path("."));
    test_step.dependOn(&wade_check.step);
    // Rain (G3-5b): the wet street under rain, a roof, two lanterns and lightning; the check reads its pixels.
    const rain_run = b.addRunArtifact(crowd_demo);
    rain_run.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    rain_run.addArg("--rain");
    rain_run.addPassthruArgs();
    rain_run.stdio = .inherit;
    rain_run.setCwd(b.path("."));
    b.step("rain-demo", "Render the rain demo: rain-demo -- [--iso] [--night] [--shot out.png [--t S] | --video out.mp4 --seconds S | --bench | --check]").dependOn(&rain_run.step);
    for ([_][]const []const u8{ &.{"--rain"}, &.{ "--rain", "--iso" }, &.{ "--rain", "--iso", "--night" } }, 0..) |flags, n| {
        const rain_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
        rain_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
        rain_check.addArgs(flags);
        rain_check.addArgs(&.{ "--check", "--work" });
        rain_check.addArg(b.fmt("artifacts/rain-demo-check-{d}", .{n}));
        rain_check.stdio = .inherit;
        rain_check.setCwd(b.path("."));
        test_step.dependOn(&rain_check.step);
    }
    // The interaction field (G3-5a): the fogged night with the field stepping inside the frame; the check reads its pixels.
    const field_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
    field_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
    field_check.addArgs(&.{ "--field", "--check", "--work", "artifacts/field-demo-check" });
    field_check.stdio = .inherit;
    field_check.setCwd(b.path("."));
    test_step.dependOn(&field_check.step);
    // Ambient occlusion and depth of field over the same crowd (G3-4 phase 2): the night with occlusion, the isometric tilt-shift
    // band, the same view with a focus plane and the perspective thin lens.
    for ([_][]const []const u8{ &.{ "--night", "--ao" }, &.{"--dof"}, &.{"--dof-plane"}, &.{"--dof-persp"} }, 0..) |flags, n| {
        const effects_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
        effects_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
        effects_check.addArgs(flags);
        effects_check.addArgs(&.{ "--check", "--work" });
        effects_check.addArg(b.fmt("artifacts/effects-demo-check-{d}", .{n}));
        effects_check.stdio = .inherit;
        effects_check.setCwd(b.path("."));
        test_step.dependOn(&effects_check.step);
    }
    // Classic distance fog (G3-4 phase 3): the field, the forest, the pixel-art retro look, the isometric orthographic camera and the isometric fog around a walking point.
    for ([_][]const []const u8{ &.{"--classic-fog"}, &.{ "--classic-fog", "--forest" }, &.{ "--classic-fog", "--retro" }, &.{ "--classic-fog", "--iso" }, &.{ "--classic-fog", "--iso", "--around" } }, 0..) |flags, n| {
        const classic_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
        classic_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
        classic_check.addArgs(flags);
        classic_check.addArgs(&.{ "--check", "--work" });
        classic_check.addArg(b.fmt("artifacts/classic-fog-check-{d}", .{n}));
        classic_check.stdio = .inherit;
        classic_check.setCwd(b.path("."));
        test_step.dependOn(&classic_check.step);
    }
    // Ground fog: the perspective orbit, isometric camera, thick slab and shafts.
    for ([_][]const []const u8{
        &.{"--ground-fog"},
        &.{ "--ground-fog", "--iso" },
        &.{ "--ground-fog", "--thick" },
        &.{ "--ground-fog", "--thick", "--iso" },
        &.{ "--ground-fog", "--thick", "--iso", "--shafts" },
    }, 0..) |flags, n| {
        const ground_check = b.addRunArtifact(addCrowdDemo(b, crowd_debug));
        ground_check.addFileArg(anim_gabkit.namedLazyPath("gk-asset-bake"));
        ground_check.addArgs(flags);
        ground_check.addArgs(&.{ "--check", "--work" });
        ground_check.addArg(b.fmt("artifacts/ground-fog-check-{d}", .{n}));
        ground_check.stdio = .inherit;
        ground_check.setCwd(b.path("."));
        test_step.dependOn(&ground_check.step);
    }
    // The focus demo under checks and under an agent script: the pad steps reach it as SDL gamepad events.
    const focus_debug = addFocusDemo(b, debug, focus_bake);
    const focus_check = b.addRunArtifact(focus_debug);
    focus_check.addArg("--check");
    focus_check.stdio = .inherit;
    focus_check.setCwd(b.path("."));
    test_step.dependOn(&focus_check.step);
    const focus_agent = b.addRunArtifact(focus_debug);
    focus_agent.addArg("--gk-script");
    focus_agent.addFileArg(b.path("tools/focus/smoke.zon"));
    focus_agent.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/focus-agent" });
    focus_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    focus_agent.setCwd(b.path("."));
    focus_agent.has_side_effects = true;
    focus_agent.stdio = .inherit;
    b.step("test-focus-agent", "Drive the focus demo headless with a script that presses pad buttons and moves a stick").dependOn(&focus_agent.step);
    test_step.dependOn(&focus_agent.step);
    const controls_debug = addControlsDemo(b, debug, gallery);
    const controls_check = b.addRunArtifact(controls_debug);
    controls_check.addArg("--check");
    controls_check.stdio = .inherit;
    controls_check.setCwd(b.path("."));
    test_step.dependOn(&controls_check.step);
    // The window build under an agent script: hover and wheel injected through the agent path.
    const controls_agent = b.addRunArtifact(controls_debug);
    controls_agent.addArg("--gk-script");
    controls_agent.addFileArg(b.path("tools/controls/smoke.zon"));
    controls_agent.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/controls-agent" });
    controls_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    controls_agent.setCwd(b.path("."));
    controls_agent.has_side_effects = true;
    controls_agent.stdio = .inherit;
    b.step("test-controls-agent", "Drive the controls gallery headless with a script that hovers and scrolls the wheel").dependOn(&controls_agent.step);
    test_step.dependOn(&controls_agent.step);

    // The motion demo (U10): slide-in, yoyo pulse, punch and a colour loop driven by `gk_motion` bound to UI nodes.
    // `--shot`, `--video` and `--check` work like the controls gallery's.
    const motion_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/motion"), .out_name = "motion.uib" });
    const motion_demo = addMotionDemo(b, native, motion_ui);
    b.installArtifact(motion_demo);
    const motion_run = b.addRunArtifact(motion_demo);
    motion_run.addPassthruArgs();
    motion_run.stdio = .inherit;
    motion_run.setCwd(b.path("."));
    b.step("motion-demo", "Run the GabKit motion demo: motion-demo -- [--shot out.png] [--video out.mp4 --seconds S] [--check]").dependOn(&motion_run.step);
    const motion_debug = addMotionDemo(b, debug, motion_ui);
    const motion_dev = b.addRunArtifact(motion_debug);
    motion_dev.addPassthruArgs();
    motion_dev.stdio = .inherit;
    motion_dev.setCwd(b.path("."));
    b.step("motion-demo-dev", "Run the motion demo on the Debug host with the dev tools (F1, View > Motions) and gk-ctl get motions: motion-demo-dev -- [--devtools-shot DIR]").dependOn(&motion_dev.step);
    const motion_check = b.addRunArtifact(motion_debug);
    motion_check.addArg("--check");
    motion_check.stdio = .inherit;
    motion_check.setCwd(b.path("."));
    test_step.dependOn(&motion_check.step);

    // The button demo (U9): tap, hold-to-confirm and repeat buttons with a feel, and a padded small icon. Same flags as
    // the motion demo; `--check` runs its scripted timeline headless.
    const button_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/button"), .out_name = "button.uib" });
    const button_demo = addButtonDemo(b, native, button_ui);
    b.installArtifact(button_demo);
    const button_run = b.addRunArtifact(button_demo);
    button_run.addPassthruArgs();
    button_run.stdio = .inherit;
    button_run.setCwd(b.path("."));
    b.step("button-demo", "Run the GabKit button demo: button-demo -- [--shot out.png] [--video out.mp4 --seconds S] [--check]").dependOn(&button_run.step);
    const button_debug = addButtonDemo(b, debug, button_ui);
    const button_check = b.addRunArtifact(button_debug);
    button_check.addArg("--check");
    button_check.stdio = .inherit;
    button_check.setCwd(b.path("."));
    test_step.dependOn(&button_check.step);

    // The tooltip demo (U12): the global tooltip with drilling, long-press and edge placement. Same flags as the button
    // demo; `--check` runs its scripted timeline headless.
    const tooltip_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/tooltip"), .out_name = "tooltip.uib" });
    const tooltip_demo = addTooltipDemo(b, native, tooltip_ui);
    b.installArtifact(tooltip_demo);
    const tooltip_run = b.addRunArtifact(tooltip_demo);
    tooltip_run.addPassthruArgs();
    tooltip_run.stdio = .inherit;
    tooltip_run.setCwd(b.path("."));
    b.step("tooltip-demo", "Run the GabKit tooltip demo: tooltip-demo -- [--shot out.png] [--video out.mp4 --seconds S] [--check]").dependOn(&tooltip_run.step);
    const tooltip_debug = addTooltipDemo(b, debug, tooltip_ui);
    const tooltip_check = b.addRunArtifact(tooltip_debug);
    tooltip_check.addArg("--check");
    tooltip_check.stdio = .inherit;
    tooltip_check.setCwd(b.path("."));
    test_step.dependOn(&tooltip_check.step);

    // The editor widgets demo (U4e): a tree view and a property grid. Same shape as the controls gallery.
    const dataviews = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/dataviews"), .out_name = "dataviews.uib" });
    const dataviews_demo = addDataviewsDemo(b, native, dataviews);
    b.installArtifact(dataviews_demo);
    const dataviews_run = b.addRunArtifact(dataviews_demo);
    dataviews_run.addPassthruArgs();
    dataviews_run.stdio = .inherit;
    dataviews_run.setCwd(b.path("."));
    b.step("editor-widgets-demo", "Run the editor widgets demo (tree view and property grid): editor-widgets-demo -- [--shot out.png] [--check]").dependOn(&dataviews_run.step);
    const dataviews_debug = addDataviewsDemo(b, debug, dataviews);
    const dataviews_check = b.addRunArtifact(dataviews_debug);
    dataviews_check.addArg("--check");
    dataviews_check.stdio = .inherit;
    dataviews_check.setCwd(b.path("."));
    test_step.dependOn(&dataviews_check.step);
    const dataviews_agent = b.addRunArtifact(dataviews_debug);
    dataviews_agent.addArg("--gk-script");
    dataviews_agent.addFileArg(b.path("tools/dataviews/smoke.zon"));
    dataviews_agent.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/dataviews-agent" });
    dataviews_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    dataviews_agent.setCwd(b.path("."));
    dataviews_agent.has_side_effects = true;
    dataviews_agent.stdio = .inherit;
    b.step("test-dataviews-agent", "Drive the editor widgets demo headless with a script that taps the tree and a number field").dependOn(&dataviews_agent.step);
    test_step.dependOn(&dataviews_agent.step);
    // The editor skin demo (U4e): `tools/editkit/*.ui.zon` and the icon atlas generated by `tools/editkit-icons.zig` are
    // baked together. `--shot`, `--check` and the window work like the controls gallery's.
    const editkit_icons = addIconAtlas(b);
    const editkit_project = b.addWriteFiles();
    _ = editkit_project.addCopyDirectory(b.path("tools/editkit"), ".", .{});
    _ = editkit_project.addCopyFile(editkit_icons.path(b, "icons.png"), "icons.png");
    const editkit_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = editkit_project.getDirectory(), .out_name = "editkit.uib" });
    const editkit_demo = addEditkitDemo(b, native, editkit_ui, editkit_icons);
    b.installArtifact(editkit_demo);
    const editkit_run = b.addRunArtifact(editkit_demo);
    editkit_run.addPassthruArgs();
    editkit_run.stdio = .inherit;
    editkit_run.setCwd(b.path("."));
    b.step("editkit-demo", "Run the GabKit editor skin demo: editkit-demo -- [--shot out.png] [--bitmap] [--check]").dependOn(&editkit_run.step);
    const editkit_debug = addEditkitDemo(b, debug, editkit_ui, editkit_icons);
    const editkit_check = b.addRunArtifact(editkit_debug);
    editkit_check.addArg("--check");
    editkit_check.stdio = .inherit;
    editkit_check.setCwd(b.path("."));
    test_step.dependOn(&editkit_check.step);
    const editkit_agent = b.addRunArtifact(editkit_debug);
    editkit_agent.addArg("--gk-script");
    editkit_agent.addFileArg(b.path("tools/editkit/smoke.zon"));
    editkit_agent.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/editkit-agent" });
    editkit_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    editkit_agent.setCwd(b.path("."));
    editkit_agent.has_side_effects = true;
    editkit_agent.stdio = .inherit;
    b.step("test-editkit-agent", "Drive the editkit demo headless with a script that opens a menu and drags a divider").dependOn(&editkit_agent.step);
    test_step.dependOn(&editkit_agent.step);
    // The UI editor (U5b): a viewer for a `.ui.zon` project, built from `tools/ui-editor/*.ui.zon` and the same icon atlas. It
    // bakes the viewed project in-process with `ui.HotReload` (named directly, so it needs no `-Dui-hot-reload`). With no
    // project argument it opens `tools/dataviews`, which bakes from its source dir and so hot reloads. `--check` and the agent
    // run use the staged editkit project (its `icons.png` is generated): `--check` takes it as `--editkit=`, the agent run as its project.
    const ui_editor_project = b.addWriteFiles();
    _ = ui_editor_project.addCopyDirectory(b.path("tools/ui-editor"), ".", .{});
    _ = ui_editor_project.addCopyFile(editkit_icons.path(b, "icons.png"), "icons.png");
    const ui_editor_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = ui_editor_project.getDirectory(), .out_name = "ui-editor.uib" });
    const ui_editor = addUiEditor(b, native, ui_editor_ui, editkit_icons);
    b.installArtifact(ui_editor);
    const ui_editor_run = b.addRunArtifact(ui_editor);
    ui_editor_run.addPrefixedDirectoryArg("--editkit=", editkit_project.getDirectory());
    ui_editor_run.addPassthruArgs();
    ui_editor_run.stdio = .inherit;
    ui_editor_run.setCwd(b.path("."));
    b.step("ui-editor", "Run the GabKit UI editor (viewer): ui-editor -- [PROJECT_DIR] [--doc NAME] [--shot out.png] [--check]").dependOn(&ui_editor_run.step);
    const ui_editor_debug = addUiEditor(b, debug, ui_editor_ui, editkit_icons);
    const ui_editor_check = b.addRunArtifact(ui_editor_debug);
    ui_editor_check.addArg("--check");
    ui_editor_check.addPrefixedDirectoryArg("--editkit=", editkit_project.getDirectory());
    ui_editor_check.has_side_effects = true;
    ui_editor_check.stdio = .inherit;
    ui_editor_check.setCwd(b.path("."));
    test_step.dependOn(&ui_editor_check.step);
    const ui_editor_agent = b.addRunArtifact(ui_editor_debug);
    ui_editor_agent.addDirectoryArg(editkit_project.getDirectory());
    // The run edits a copy: the staged project (and the sources) are never written.
    ui_editor_agent.addArgs(&.{ "--copy-to", "artifacts/ui-editor-agent-project" });
    ui_editor_agent.addArg("--gk-script");
    ui_editor_agent.addFileArg(b.path("tools/ui-editor/smoke.zon"));
    ui_editor_agent.addArgs(&.{ "--gk-headless", "--gk-out", "artifacts/ui-editor-agent" });
    ui_editor_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/agent-prefs");
    ui_editor_agent.setCwd(b.path("."));
    ui_editor_agent.has_side_effects = true;
    ui_editor_agent.stdio = .inherit;
    b.step("test-ui-editor-agent", "Drive the UI editor headless with a script that opens a menu, clicks the canvas and zooms").dependOn(&ui_editor_agent.step);
    test_step.dependOn(&ui_editor_agent.step);

    const scene_project = b.addWriteFiles();
    for ([_][]const u8{
        "EdTreeBox", "EdTreeRow", "EdExp",     "EdPropBox",     "EdNum", "EdChk", "EdDd", "EdSw", "EdBtn", "EdDropPop",
        "EkField",   "EkListBox", "EkListRow", "EkPanelHeader",
    }) |name| {
        const file = b.fmt("{s}.ui.zon", .{name});
        _ = scene_project.addCopyFile(b.path(b.fmt("tools/ui-editor/{s}", .{file})), file);
    }
    _ = scene_project.addCopyFile(b.path("tools/editkit/EkButton.ui.zon"), "EkButton.ui.zon");
    _ = scene_project.addCopyFile(b.path("tools/editkit/white.png"), "white.png");
    _ = scene_project.addCopyFile(editkit_icons.path(b, "icons.png"), "icons.png");
    _ = scene_project.addCopyDirectory(b.path("tools/scene-edit"), ".", .{ .include_extensions = &.{".ui.zon"} });
    const scene_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = scene_project.getDirectory(), .out_name = "scene-edit.uib" });

    const scene_host = addHost(b, b.graph.host, .debug, effekseer, agent_control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, true, false) orelse return;
    const scene_edit = addSceneEdit(b, scene_host, scene_ui, editkit_icons);
    const install_scene = b.addInstallArtifact(scene_edit, .{});
    b.step("scene-edit-bin", "Install the scene editor executable").dependOn(&install_scene.step);
    const scene_cli_name = if (b.graph.host.result.os.tag == .windows) "gk-scene.exe" else "gk-scene";
    // Install a copy so editor run steps keep using the scene-edit executable name.
    const install_scene_cli = b.addInstallBinFile(scene_edit.getEmittedBin(), scene_cli_name);
    const scene_cli = b.step("gk-scene", "Install the headless gk-scene CLI into zig-out/bin");
    scene_cli.dependOn(&install_scene_cli.step);
    const scene_run = b.addRunArtifact(scene_edit);
    scene_run.addPassthruArgs();
    scene_run.stdio = .inherit;
    b.step("scene-edit", "Run the scene editor (--root, --cache, --check, --shot, --mode)").dependOn(&scene_run.step);

    const scene_test_baker = sceneEditAssetBaker(scene_host);
    const scene_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/scene-edit/tests.zig"),
        .target = scene_host.host.resolved_target.?,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "gk_ui_controls", .module = scene_host.ui.module("gk_ui_controls") },
            .{ .name = "gk_host", .module = scene_host.host },
            .{ .name = "gk_scene3d", .module = scene_host.gabkit.module("gk_scene3d") },
            .{ .name = "gk_mesh", .module = scene_host.gabkit.module("gk_mesh") },
            .{ .name = "gk_assets", .module = scene_host.gabkit.module("gk_assets") },
            .{ .name = "gk_asset_bake", .module = scene_test_baker },
            .{ .name = "scene_bake_options", .module = scene_host.gabkit.module("scene_bake_options") },
            .{ .name = "gk_anim3d", .module = scene_test_baker.import_table.get("gk_anim3d").? },
        },
    }) });
    scene_tests.root_module.addAnonymousImport("bare.glb", .{
        .root_source_file = scene_host.gabkit.path("tests/fixtures/assets-project/models/bare.glb"),
    });
    scene_tests.root_module.addAnonymousImport("shared_image.gltf", .{
        .root_source_file = scene_host.gabkit.path("tests/fixtures/assets-project/mesh-cases/shared_image.gltf"),
    });
    scene_tests.root_module.addAnonymousImport("hero.png", .{
        .root_source_file = scene_host.gabkit.path("tests/fixtures/assets-project/textures/hero.png"),
    });
    const run_scene_tests = b.addRunArtifact(scene_tests);
    b.step("test-scene-edit", "Run the headless scene editor, importer and shader tests").dependOn(&run_scene_tests.step);
    test_step.dependOn(&run_scene_tests.step);

    const generate_scene_fixture = b.addExecutable(.{
        .name = "scene-edit-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/scene-edit/fixture.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "fixture_gltf", .module = b.createModule(.{
                .root_source_file = debug.gabkit.path("tools/asset-bake/fixture_gltf.zig"),
            }) }},
        }),
    });
    generate_scene_fixture.root_module.addAnonymousImport("bare.glb", .{
        .root_source_file = debug.gabkit.path("tests/fixtures/assets-project/models/bare.glb"),
    });
    const scene_fixture_run = b.addRunArtifact(generate_scene_fixture);
    const scene_fixtures = scene_fixture_run.addOutputDirectoryArg("scene-edit-fixtures");
    b.step("scene-edit-fixtures", "Install procedural scene editor test models").dependOn(&b.addInstallDirectory(.{
        .source_dir = scene_fixtures,
        .install_dir = .prefix,
        .install_subdir = "scene-edit-fixtures",
    }).step);

    const scene_agent = b.addRunArtifact(scene_edit);
    scene_agent.addArg("--root");
    scene_agent.addDirectoryArg(scene_fixtures);
    scene_agent.addArg("--cache");
    _ = scene_agent.addOutputDirectoryArg("scene-edit-cache");
    scene_agent.addArg("--check");
    scene_agent.addFileArg(b.path("tools/scene-edit/smoke.zon"));
    scene_agent.addArg("--gk-out");
    _ = scene_agent.addOutputDirectoryArg("scene-edit-output");
    scene_agent.setEnvironmentVariable("XDG_DATA_HOME", "artifacts/scene-edit-agent-prefs");
    scene_agent.setCwd(b.path("."));
    scene_agent.has_side_effects = true;
    scene_agent.stdio = .inherit;
    b.step("test-scene-edit-agent", "Drive the scene editor and capture an offscreen shot").dependOn(&scene_agent.step);
    test_step.dependOn(&scene_agent.step);
    const scene_cli_test = b.addSystemCommand(&.{ "python3", "-I" });
    scene_cli_test.addFileArg(b.path("tools/scene-edit/cli-test.py"));
    scene_cli_test.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = scene_cli_name } });
    scene_cli_test.step.dependOn(&install_scene_cli.step);
    scene_cli_test.addDirectoryArg(scene_fixtures);
    _ = scene_cli_test.addOutputDirectoryArg("scene-cli-output");
    scene_cli_test.addFileArg(b.path("tools/scene-edit/smoke.zon"));
    scene_cli_test.setCwd(b.path("."));
    scene_cli_test.has_side_effects = true;
    scene_cli_test.stdio = .inherit;
    b.step("test-scene-cli", "Run the gk-scene headless fixture transcript").dependOn(&scene_cli_test.step);
    test_step.dependOn(&scene_cli_test.step);

    const icons_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/editkit-icons.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) });
    test_step.dependOn(&b.addRunArtifact(icons_test).step);

    // The preview tool takes gk_anim and gk_particles from the gabkit dependency of its own build mode, so the check
    // build (debug) never mixes them with the native ones.
    const fx_art = addArt(b, stb, "fx-gen", "tools/fx-gen.zig", "fx-art");
    const fx_set = gabkit_build.addSpriteSet(b, gabkit_dep, .{ .name = "fx", .source = fx_art, .page_size = 256, .page_count = 1 });
    const fx_preview = addFxPreview(b, native, gabkit_dep, fx_set);
    b.installArtifact(fx_preview);
    const fx_run = b.addRunArtifact(fx_preview);
    fx_run.addPassthruArgs();
    fx_run.stdio = .inherit;
    fx_run.setCwd(b.path(".."));
    b.step("fx-preview", "Preview a particle effect: fx-preview -- <effect.zon> [--sprites P] [--watch] [--shot out.png] [--seconds S] [--check] [--world]").dependOn(&fx_run.step);
    // The UI particles demo (U11): effect nodes in a UI tree, drawn through the drawer's particle runs; it shares the `fx` set.
    const uiparticles_demo = addUiParticlesDemo(b, native, gabkit_dep, fx_set);
    b.installArtifact(uiparticles_demo);
    const uiparticles_run = b.addRunArtifact(uiparticles_demo);
    uiparticles_run.addPassthruArgs();
    uiparticles_run.stdio = .inherit;
    uiparticles_run.setCwd(b.path("."));
    b.step("uiparticles-demo", "Run the UI particles demo: uiparticles-demo -- [--shot out.png] [--video out.mp4 --seconds S] [--check] [--bench]").dependOn(&uiparticles_run.step);
    // The result demo: an animated battle-result screen from masks (U8), motions (U10) and UI particles (U11).
    const result_ui = gabkit_ui_build.addUiBake(b, native.ui, .{ .project = b.path("tools/result"), .out_name = "result.uib" });
    const result_demo = addResultDemo(b, native, gabkit_dep, fx_set, result_ui);
    b.installArtifact(result_demo);
    const result_run = b.addRunArtifact(result_demo);
    result_run.addPassthruArgs();
    result_run.stdio = .inherit;
    result_run.setCwd(b.path("."));
    b.step("result-demo", "Run the battle-result demo: result-demo -- [--shot out.png --time T] [--video out.mp4 --seconds S] [--check] [--art DIR]").dependOn(&result_run.step);
    const fx_bench_step = b.step("fx-bench", "Benchmark GabKit particles against Effekseer (needs -Deffekseer=true): fx-bench -- [--counts 500,2000,10000] [--frames N] [--shot-dir DIR] [--shot-count N]");
    if (effekseer) {
        const bench = executable(b, native, "fx-bench", "tools/fx-bench.zig");
        bench.root_module.addImport("gk_anim", gabkit_dep.module("gk_anim"));
        bench.root_module.addImport("gk_particles", gabkit_dep.module("gk_particles"));
        bench.root_module.addAnonymousImport("fx_blob", .{ .root_source_file = fx_set.blob });
        bench.root_module.addAnonymousImport("fx_page_0", .{ .root_source_file = fx_set.pages[0] });
        b.installArtifact(bench);
        const bench_run = b.addRunArtifact(bench);
        bench_run.addPassthruArgs();
        bench_run.stdio = .inherit;
        bench_run.setCwd(b.path(".."));
        fx_bench_step.dependOn(&bench_run.step);
    } else {
        fx_bench_step.dependOn(&b.addFail("Effekseer is disabled; run zig build fx-bench -Deffekseer=true").step);
    }
    const debug_gabkit = b.dependency("gabkit", .{ .target = target, .optimize = .debug });
    // The effect gallery example (docs/dev-loop.md "Effect gallery"): the engine's `gallery` plugin over the 0.2.1 particle examples, a beam
    // and bolts. The plugin needs dev tools, so it is a debug build. Its stills are a second shot gate: `check-shots-gallery` and
    // `approve-shots-gallery` (the owner approves; `shots/approved/gallery/`).
    const gallery_demo = addGalleryDemo(b, debug, debug_gabkit);
    const gallery_run = b.addRunArtifact(gallery_demo);
    gallery_run.addPassthruArgs();
    gallery_run.stdio = .inherit;
    gallery_run.setCwd(b.path("."));
    b.step("gallery-demo", "Run the effect gallery example: gallery-demo -- [--gallery-scene NAME] [--gallery-time T] [--gallery-paused]").dependOn(&gallery_run.step);
    _ = addShotGateWith(b, shot_diff, .{
        .exe = gallery_demo,
        .name = "gallery",
        .scenes = galleryShotScenes(b, &.{ "sparks", "comets", "embers", "rings", "blobs", "beam", "bolt" }),
        .tiers = &.{.{ .name = "gallery" }},
        .downscale = 2,
    });
    // Asset hot reload: the example keeps a texture, a sprite sheet, a clip, music, a config value and a loc string
    // current from one baked pack (tests/hot_reload.zig edits the sources and pushes packs). It also uses UI hot reload
    // and pushes over agent control, so it builds only when all three are on.
    if ((asset_hot_reload orelse true) and (ui_hot_reload orelse true) and (agent_control orelse true)) {
        const hot_exe = executable(b, debug, "host-hot-reload-example", "example/hot_reload.zig");
        hot_exe.root_module.addImport("gk_anim", debug_gabkit.module("gk_anim"));
        hot_exe.root_module.addImport("gk_loc", debug_gabkit.module("gk_loc"));
        hot_exe.root_module.addImport("gk_assets", debug.host.import_table.get("gk_assets").?);
        b.installArtifact(hot_exe);
        const baker = debug_gabkit.namedLazyPath("gk-asset-bake");
        const hot_run = b.addRunArtifact(hot_exe);
        hot_run.addArgs(&.{ "example/hot/assets", "artifacts/hot-out" });
        hot_run.addFileArg(baker);
        hot_run.addArg("example/hot/ui");
        hot_run.addPassthruArgs();
        hot_run.setCwd(b.path("."));
        hot_run.has_side_effects = true;
        b.step("hot-reload-example", "Run the asset hot reload example: edit example/hot/assets and watch it follow").dependOn(&hot_run.step);

        // Bake and push, what a device workflow does after an edit: run `hot-reload-example -- --gk-listen=0` (add
        // `--push-only` after the four arguments for a receiver that never watches) and then this step.
        const push_bake = b.addRunFile(baker);
        push_bake.addArgs(&.{ "example/hot/assets", "artifacts/hot-out" });
        push_bake.setCwd(b.path("."));
        push_bake.has_side_effects = true;
        const push_run = b.addRunArtifact(gk_ctl);
        push_run.addArgs(&.{ "push", "artifacts/hot-out/main.gkpack" });
        push_run.setCwd(b.path("."));
        push_run.has_side_effects = true;
        push_run.step.dependOn(&push_bake.step);
        b.step("assets-push", "Bake example/hot/assets and push the pack to the running hot reload example (gk-ctl push)").dependOn(&push_run.step);

        const hot_runner = b.addExecutable(.{
            .name = "hot-reload-test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/hot_reload.zig"),
                .target = debug.host.resolved_target.?,
                .optimize = .debug,
                .imports = &.{.{ .name = "wire", .module = b.createModule(.{ .root_source_file = b.path("src/agent/wire.zig"), .target = target, .optimize = .debug }) }},
            }),
        });
        const hot_tests = b.addRunArtifact(hot_runner);
        hot_tests.addArtifactArg(hot_exe);
        hot_tests.addArtifactArg(gk_ctl);
        hot_tests.addFileArg(baker);
        hot_tests.addArgs(&.{ ".", "artifacts/hot-reload-test" });
        hot_tests.setCwd(b.path("."));
        hot_tests.has_side_effects = true;
        hot_tests.stdio = .inherit;
        b.step("test-hot-reload", "Run the hot reload example headless, edit each kind of asset, push a pack, check the game followed").dependOn(&hot_tests.step);
        test_step.dependOn(&hot_tests.step);
    } else {
        b.step("test-hot-reload", "Needs -Dasset-hot-reload=true").dependOn(&b.addFail("asset hot reload is disabled; run zig build test-hot-reload -Dasset-hot-reload=true").step);
    }

    for ([_][]const u8{ "hit_spark", "coin_burst", "dust_puff", "heal_glow", "level_up", "stress" }) |name| {
        const fx_check = b.addRunArtifact(addFxPreview(b, debug, debug_gabkit, fx_set));
        fx_check.addArgs(&.{ b.fmt("host/tools/fx/{s}.zon", .{name}), "--check" });
        fx_check.stdio = .inherit;
        fx_check.setCwd(b.path(".."));
        test_step.dependOn(&fx_check.step);
    }

    const uiparticles_check = b.addRunArtifact(addUiParticlesDemo(b, debug, debug_gabkit, fx_set));
    uiparticles_check.addArg("--check");
    uiparticles_check.stdio = .inherit;
    uiparticles_check.setCwd(b.path("."));
    test_step.dependOn(&uiparticles_check.step);

    const result_check = b.addRunArtifact(addResultDemo(b, debug, debug_gabkit, fx_set, result_ui));
    result_check.addArg("--check");
    result_check.stdio = .inherit;
    result_check.setCwd(b.path("."));
    test_step.dependOn(&result_check.step);

    const model_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/anim-edit/model.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{
            .{ .name = "gk_anim", .module = gabkit_dep.module("gk_anim") },
            .{ .name = "gk_sprite_bake", .module = gabkit_dep.module("gk_sprite_bake") },
        },
    }) });
    model_test.root_module.addAnonymousImport("png_fixture", .{ .root_source_file = gabkit_dep.path("tools/sprite-bake/fixtures/png.anim.zon") });
    const model_run = b.addRunArtifact(model_test);
    const edit_test = b.step("test-anim-edit", "Test the animation editor: manifest model, pivot math, headless UI shot");
    edit_test.dependOn(&model_run.step);
    test_step.dependOn(&model_run.step);

    const imgui_sources = imguiSources(b) orelse return;
    const anim_edit = addAnimEdit(b, native, gabkit_dep, addImgui(b, native, imgui_sources));
    b.installArtifact(anim_edit);
    const anim_edit_run = b.addRunArtifact(anim_edit);
    anim_edit_run.addPassthruArgs();
    anim_edit_run.stdio = .inherit;
    anim_edit_run.setCwd(b.path(".."));
    const anim_edit_step = b.step("anim-edit", "Edit PNG-folder sprite sets (a set folder or a project root; Dear ImGui dev tool)");
    // A cross build (-Dtarget=x86_64-windows from Linux) is built and installed, not run.
    if (target.result.os.tag == b.graph.host.result.os.tag and target.result.cpu.arch == b.graph.host.result.cpu.arch) {
        anim_edit_step.dependOn(&anim_edit_run.step);
    } else {
        anim_edit_step.dependOn(&b.addInstallArtifact(anim_edit, .{}).step);
    }

    // Headless UI shot of the generated army set, like the army check; skips without a Vulkan device.
    const anim_edit_debug = addAnimEdit(b, debug, gabkit_dep, addImgui(b, debug, imgui_sources));
    const anim_edit_shot = b.addRunArtifact(anim_edit_debug);
    anim_edit_shot.addArgs(&.{ "--shot", "artifacts/anim-edit-shot.png", "--frames", "4", "--no-gpu-ok" });
    anim_edit_shot.addDirectoryArg(army_art);
    anim_edit_shot.stdio = .inherit;
    anim_edit_shot.setCwd(b.path(".."));
    test_step.dependOn(&anim_edit_shot.step);
    edit_test.dependOn(&anim_edit_shot.step);
    const anim_edit_check = b.addRunArtifact(anim_edit_debug);
    anim_edit_check.addArgs(&.{ "--check", "--no-gpu-ok" });
    anim_edit_check.addDirectoryArg(army_art);
    anim_edit_check.stdio = .inherit;
    anim_edit_check.setCwd(b.path(".."));
    test_step.dependOn(&anim_edit_check.step);
    edit_test.dependOn(&anim_edit_check.step);

    const cross_optimize = b.option(std.builtin.OptimizeMode, "cross-optimize", "Mobile optimization (default Debug: `cross` is a compile check)") orelse .debug;
    const cross_strip = b.option(bool, "cross-strip", "Strip mobile binaries") orelse true;
    const consumer = b.step("consumer", "Build the host consumer natively and for both Android ABIs");
    const desktop_consumer = consumerBuild(b, &.{ "install", "apk-modules" });
    const desktop_path = if (b.graph.host.result.os.tag == .windows) "bin/consumer.exe" else "bin/consumer";
    consumer.dependOn(&b.addInstallFile(desktop_consumer.path(b, desktop_path), b.fmt("consumer/{s}", .{desktop_path})).step);
    consumer.dependOn(&b.addInstallFile(desktop_consumer.path(b, "bin/fixture/message.txt"), "consumer/bin/fixture/message.txt").step);
    for ([_][]const u8{ "arm64-v8a", "x86_64" }, [_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |abi, arch| {
        const mobile_consumer = consumerBuild(b, &.{
            b.fmt("-Dtarget={s}-linux-android.29", .{@tagName(arch)}),
            b.fmt("-Doptimize={s}", .{@tagName(cross_optimize)}),
            b.fmt("-Dcross-strip={s}", .{if (cross_strip) "true" else "false"}),
        });
        consumer.dependOn(&b.addInstallFile(mobile_consumer.path(b, "lib/libmain.so"), b.fmt("cross/{s}/libmain.so", .{abi})).step);

        const android = androidTarget(b, arch);
        // The second pass is the profile a game's dev build uses on a device (Debug, agent control on, live shaders off); it is
        // compile-only: nothing is installed, so it cannot collide with the `cross/` outputs.
        for ([_]std.builtin.OptimizeMode{ cross_optimize, .debug }, [_]?bool{ agent_control, true }) |mode, control| {
            const audio_host = addHost(b, android, mode, effekseer, control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, false) orelse return;
            const audio_fixture = b.createModule(.{
                .root_source_file = b.path("tests/audio_android.zig"),
                .target = android,
                .optimize = mode,
            });
            cross.dependOn(&addMobileApp(b, audio_host.host, audio_fixture).step);
        }
    }
    cross.dependOn(consumer);
    // Windows desktop as a debug host, so live agent control and DevTools are compiled in. Compile and link only: it
    // catches code that only Windows evaluates at runtime, such as a container-level `Dir.cwd()` (resss04, 2026-11-30).
    const windows = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = "x86_64-windows-gnu" }) catch unreachable);
    const windows_host = addHost(b, windows, .debug, false, true, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, false) orelse return;
    const windows_check = b.step("windows-check", "Compile and link the example host for Windows with agent control and DevTools on");
    const windows_example = executable(b, windows_host, "host-example-windows", "example/main.zig");
    windows_example.root_module.addImport("scene", b.createModule(.{
        .root_source_file = b.path("tools/scene.zig"),
        .imports = &.{
            .{ .name = "gk_host", .module = windows_host.host },
            .{ .name = "gk_ui_font_assets", .module = windows_host.ui.module("gk_ui_font_assets") },
        },
    }));
    windows_check.dependOn(&windows_example.step);
    cross.dependOn(windows_check);
    const consumer_material_check = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "material-check" });
    consumer_material_check.setCwd(b.path("tests/consumer"));
    consumer_material_check.has_side_effects = true;
    b.step("consumer-material-check", "Build tests/consumer, register and draw its own custom sprite material (needs a GPU; skips without one)").dependOn(&consumer_material_check.step);
    const consumer_gk_ctl_check = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "gk-ctl", "--", "hello" });
    consumer_gk_ctl_check.setCwd(b.path("tests/consumer"));
    consumer_gk_ctl_check.has_side_effects = true;
    // No game runs here, so the step is right when gk-ctl itself ran and found none (it exits 3, which zig build reports as 1).
    consumer_gk_ctl_check.expectExitCode(1);
    consumer_gk_ctl_check.expectStdErrMatch("gk-ctl: no running game found in artifacts/gk-ctl");
    b.step("consumer-gk-ctl-check", "Build tests/consumer and run its `zig build gk-ctl -- hello` step (addGame's gk-ctl) with no game running").dependOn(&consumer_gk_ctl_check.step);
    cross.dependOn(&consumer_gk_ctl_check.step);
    // The installed client is the form scripts run for exit codes: it must build, and it reports no game as 3, not 1.
    const consumer_gk_ctl_bin = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "gk-ctl-bin" });
    consumer_gk_ctl_bin.setCwd(b.path("tests/consumer"));
    consumer_gk_ctl_bin.has_side_effects = true;
    const consumer_gk_ctl_exit = b.addSystemCommand(&.{ "zig-out/bin/gk-ctl", "hello" });
    consumer_gk_ctl_exit.setCwd(b.path("tests/consumer"));
    consumer_gk_ctl_exit.has_side_effects = true;
    consumer_gk_ctl_exit.expectExitCode(3);
    consumer_gk_ctl_exit.step.dependOn(&consumer_gk_ctl_bin.step);
    b.step("consumer-gk-ctl-bin-check", "Build tests/consumer's gk-ctl-bin and run it with no game: exit 3").dependOn(&consumer_gk_ctl_exit.step);
    cross.dependOn(&consumer_gk_ctl_exit.step);

    // `addGame`'s gk-prof step: the host package's native gk-prof, run from the consumer's build root on a checked-in capture.
    const consumer_gk_prof_check = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "gk-prof", "--", "summary", "../data/profiler/horde.gkprof" });
    consumer_gk_prof_check.setCwd(b.path("tests/consumer"));
    consumer_gk_prof_check.has_side_effects = true;
    consumer_gk_prof_check.expectStdOutMatch("{\"ok\":true,\"command\":\"summary\",\"frame_count\":120,");
    b.step("consumer-gk-prof-check", "Build tests/consumer and run its `zig build gk-prof -- summary` step (addGame's gk-prof) on tests/data/profiler/horde.gkprof").dependOn(&consumer_gk_prof_check.step);
    cross.dependOn(&consumer_gk_prof_check.step);
    // `addGame`'s `check` (compile-only dev build) runs clean on the consumer, and the step list has `check` and `gk-prof-bin` (listing configures the
    // build, which also runs the consumer's `Game.installAssets`).
    const consumer_check = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "check" });
    consumer_check.setCwd(b.path("tests/consumer"));
    consumer_check.has_side_effects = true;
    const consumer_own_check = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "check", "-Down-check" });
    consumer_own_check.setCwd(b.path("tests/consumer"));
    consumer_own_check.has_side_effects = true;
    consumer_own_check.step.dependOn(&consumer_check.step);
    const consumer_steps = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-l" });
    consumer_steps.setCwd(b.path("tests/consumer"));
    consumer_steps.has_side_effects = true;
    consumer_steps.expectStdOutMatch("  check ");
    consumer_steps.expectStdOutMatch("  gk-prof-bin ");
    consumer_steps.step.dependOn(&consumer_own_check.step);
    b.step("consumer-check-step", "Run tests/consumer's `zig build check` (addGame's compile-only dev build, and with check_step = null under its own check) and check that its step list has check and gk-prof-bin").dependOn(&consumer_steps.step);
    cross.dependOn(&consumer_steps.step);
    if (b.graph.host.result.os.tag == .macos) addIosExample(b, effekseer);
    // The iOS host compiles on every machine (docs/host.md "Compile check on Linux"): Zig reaches iOS-only bodies only in an iOS
    // build, and without an SDK `cross` used to have none, so a broken iOS path shipped. `tests/ios_check.zig` reaches them all.
    // An archive, never linked; with no SDK it builds against Zig's Darwin headers, and `ios_optin.c` goes in beside it
    // (on a Mac it is in the iOS SDL library, with the Objective-C bridge that needs the SDK).
    {
        const ios_target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .ios });
        const ios_check = b.step("ios-check", "Compile the iOS host and every iOS-only entry point (no SDK needed; part of `cross`)");
        for ([_]std.builtin.OptimizeMode{ cross_optimize, .debug }, [_]?bool{ agent_control, true }) |mode, control| {
            const ios = addHost(b, ios_target, mode, effekseer, control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, true) orelse return;
            const lib = b.addLibrary(.{
                .name = "gk_ios_check",
                .linkage = .static,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tests/ios_check.zig"),
                    .target = ios_target,
                    .optimize = mode,
                    .strip = cross_strip,
                    .imports = &.{.{ .name = "gk_host", .module = ios.host }},
                }),
            });
            if (Ios.sdkPath(b, ios_target)) |sdk| {
                Ios.addSdkPaths(lib.root_module, sdk);
                lib.setLibCFile(Ios.libcFile(b, sdk));
            } else lib.root_module.addCSourceFile(.{ .file = b.path("src/ios_optin.c") });
            ios_check.dependOn(&lib.step);
        }
        cross.dependOn(ios_check);
    }
    if (b.graph.environ_map.get("IOS_SDKROOT")) |_| {
        const ios_target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .ios });
        for ([_]std.builtin.OptimizeMode{ cross_optimize, .debug }, [_]?bool{ agent_control, true }, 0..) |mode, control, pass| {
            const ios = addHost(b, ios_target, mode, effekseer, control, ui_hot_reload, asset_hot_reload, check_revision, profiler, capture, false, false) orelse return;
            const ios_lib = b.addLibrary(.{
                .name = "main",
                .linkage = .static,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("example/mobile.zig"),
                    .target = ios_target,
                    .optimize = mode,
                    .strip = cross_strip,
                    .imports = &.{.{ .name = "gk_host", .module = ios.host }},
                }),
            });
            // On a Mac the SDK comes from `xcrun`: the archive links the iOS SDL, so it needs the SDK's frameworks, as the app does.
            if (Ios.sdkPath(b, ios_target)) |sdk| {
                Ios.addSdkPaths(ios_lib.root_module, sdk);
                ios_lib.setLibCFile(Ios.libcFile(b, sdk));
            }
            // The Debug pass (agent control on) is compile-only, like the Android one above.
            const ios_step = if (pass == 0)
                &b.addInstallArtifact(ios_lib, .{ .dest_dir = .{ .override = .{ .custom = "cross/ios-arm64" } } }).step
            else
                &ios_lib.step;
            cross.dependOn(ios_step);
            if (!b.top_level_steps.contains("ios-lib")) b.step("ios-lib", "Compile the iOS callback archive only (IOS_SDKROOT set; the iOS part of `cross`)").dependOn(ios_step);
        }
        // The Swift glue (StoreKit 2, Keychain, Game Center) is type-checked against the iPhoneOS SDK.
        const sdk_root = b.graph.environ_map.get("IOS_SDKROOT").?;
        if (b.findProgram(.{ .names = &.{"swiftc"} })) |swiftc| {
            const check = b.addSystemCommand(&.{ swiftc, "-typecheck", "-sdk", sdk_root, "-target", "arm64-apple-ios15.0" });
            for ([_][]const u8{ "GkRecordQueue.swift", "GkStore.swift", "GkCredentials.swift", "GkIdentity.swift" }) |name| {
                check.addFileArg(b.path(b.pathJoin(&.{ "ios", name })));
            }
            cross.dependOn(&check.step);
        } else {
            cross.dependOn(&b.addFail("IOS_SDKROOT is set but swiftc is not on PATH: the Swift glue cannot be type-checked").step);
        }
    }
}

/// The mobile example (`example/mobile.zig`) and the Metal check (`tools/metal-check.zig`) as iOS apps, on a Mac only: `ios-sim-app`
/// and `ios-app` build the bundle, and `ios-sim-run` installs it in the booted simulator and starts it (docs/host.md "iOS"); the
/// Metal check's steps carry the prefix `ios-metal-`. Both use the one app id, so an install replaces the other app. Without Xcode the
/// steps fail when run.
fn addIosExample(b: *std.Build, effekseer: bool) void {
    const identity = b.option([]const u8, "ios-identity", "Signing identity for `ios-app` (a keychain name or SHA-1); needs -Dios-profile and -Dios-entitlements");
    const profile = b.option([]const u8, "ios-profile", "Provisioning profile (.mobileprovision) for `ios-app`");
    const entitlements = b.option([]const u8, "ios-entitlements", "Entitlements plist for `ios-app`");
    const udid = b.option([]const u8, "ios-device", "Device UDID for `ios-device-run`");
    var signing: ?ios_app.Signing = null;
    if (identity) |name| {
        if (profile == null or entitlements == null) @panic("-Dios-identity needs -Dios-profile and -Dios-entitlements");
        signing = .{ .identity = .{ .name = name, .profile = .{ .cwd_relative = profile.? }, .entitlements = .{ .cwd_relative = entitlements.? } } };
    }
    const Spec = struct { prefix: []const u8, name: []const u8, display: []const u8, root: []const u8, assets: ?std.Build.LazyPath };
    const specs = [_]Spec{
        .{ .prefix = "ios-", .name = "GabKitHost", .display = "GabKit Host", .root = "example/mobile.zig", .assets = b.path("tests/consumer/assets") },
        .{ .prefix = "ios-metal-", .name = "GabKitMetalCheck", .display = "GabKit Metal check", .root = "tools/metal-check.zig", .assets = null },
    };
    for (specs) |spec| {
        const sim: ios_app.Options = .{ .name = spec.name, .display_name = spec.display, .bundle_id = "dev.gabkit.host", .assets = spec.assets, .create_game = undefined };
        var device = sim;
        device.destination = .device;
        if (signing) |s| device.signing = s;
        var device_app: ?ios_app.App = null;
        var sim_app: ?ios_app.App = null;
        for ([_]ios_app.Options{ sim, device }) |o| {
            const on_sim = o.destination == .simulator;
            const app = if (ios_app.unavailable(b, o)) |message| ios_app.failed(b, message) else blk: {
                const ios_target = ios_app.target(b, o);
                const modules = addHost(b, ios_target, .safe, effekseer, false, null, null, null, null, null, false, false) orelse return;
                const game = b.createModule(.{ .root_source_file = b.path(spec.root), .target = ios_target, .optimize = .safe });
                // The Metal check's text effects step draws with the built-in `gk_ui_fx` effects.
                game.addImport("gk_ui_fx", modules.ui.module("gk_ui_fx"));
                break :blk ios_app.link(b, modules.host, game, o);
            };
            b.step(
                b.fmt("{s}{s}", .{ spec.prefix, if (on_sim) "sim-app" else "app" }),
                if (on_sim) "Build the app as an iOS Simulator app" else "Build the app as an iOS device app (signed with -Dios-identity, -Dios-profile and -Dios-entitlements, else unsigned)",
            ).dependOn(app.install);
            if (on_sim) sim_app = app else device_app = app;
        }
        const run_device = b.step(b.fmt("{s}device-run", .{spec.prefix}), "Install the signed app on a phone (-Dios-device, -Dios-identity, -Dios-profile, -Dios-entitlements) and start it");
        if (udid == null or identity == null) {
            run_device.dependOn(&b.addFail("the device run needs -Dios-device=UDID, -Dios-identity=NAME, -Dios-profile=FILE and -Dios-entitlements=FILE (docs/host.md \"iOS\")").step);
        } else {
            const install_device = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "install", "app", "--device", udid.? });
            install_device.addDirectoryArg(device_app.?.bundle);
            const launch_device = b.addSystemCommand(&.{ "xcrun", "devicectl", "device", "process", "launch", "--terminate-existing", "--device", udid.?, device.bundle_id });
            launch_device.step.dependOn(&install_device.step);
            run_device.dependOn(&launch_device.step);
        }
        const install = b.addSystemCommand(&.{ "xcrun", "simctl", "install", "booted" });
        install.addDirectoryArg(sim_app.?.bundle);
        const launch = b.addSystemCommand(&.{ "xcrun", "simctl", "launch", "--terminate-running-process", "booted", sim.bundle_id });
        launch.step.dependOn(&install.step);
        b.step(b.fmt("{s}sim-run", .{spec.prefix}), "Install the app in the booted iOS Simulator and start it").dependOn(&launch.step);
    }
}

fn consumerBuild(b: *std.Build, args: []const []const u8) std.Build.LazyPath {
    const build_consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build" });
    build_consumer.addArgs(args);
    build_consumer.setCwd(b.path("tests/consumer"));
    build_consumer.has_side_effects = true;
    build_consumer.addArg("--prefix");
    return build_consumer.addOutputDirectoryArg("consumer");
}

const Modules = struct { host: *std.Build.Module, gabkit: *std.Build.Dependency, ui: *std.Build.Dependency, rng: *std.Build.Module, sdl_include: std.Build.LazyPath };

const Android = @import("sdl_android.zig");
const android_apk = @import("android_apk.zig");
const android_gradle = @import("android_gradle.zig");
const effekseer_sources = @import("third_party/effekseer/sources.zig").sources;

pub const MaterialShaderOptions = struct {
    /// The material's name: its source is `NAME.frag` and its compiled files are `NAME*.frag.{spv,msl}`, `NAME.abi`.
    name: []const u8,
    /// The directory holding `scripts/shaders.sh --material` output, relative to the calling build root. It is checked
    /// in: a normal build only embeds it and needs no shader tools.
    compiled: []const u8,
    /// `NAME.frag`; read only when `regenerate` is set.
    source: ?std.Build.LazyPath = null,
    /// Samplers the shader reads (`MaterialDesc.samplers`): 1, or 2 with an auxiliary texture.
    samplers: u8 = 1,
    /// Rebuild `compiled` from `source` with glslang and SPIRV-Cross, writing into the source tree. Opt in explicitly
    /// (a `-D` option of the calling build); GABKIT_GLSLANG and GABKIT_SPIRV_CROSS name built tools, else GabKit's pinned
    /// sources are fetched and built (host/docs/host.md "Custom materials").
    regenerate: bool = false,
};

/// The layout file of a material module from `addMaterialShader` (`NAME.layout.zon` from its compiled directory), for
/// `UiBakeOptions.material_layouts`: a screen may then name the shader in its `.materials`. The file exists once the shader was
/// compiled with a GabKit that writes layout files.
pub fn materialLayout(material: *std.Build.Module) std.Build.LazyPath {
    return material.root_source_file.?.dirname().path(material.owner, "layout.zon");
}

/// Path of `material.glsl`, the prelude a custom material shader includes (`#include "material.glsl"`): pass its
/// directory to your own glslang runs with `-I`.
pub fn materialPreludePath(dep: *std.Build.Dependency) std.Build.LazyPath {
    return dep.path("shaders/material.glsl");
}

/// An importable module for a custom sprite-material shader: `abi`, `name` and `desc(host.gpu.MaterialDesc)`,
/// the registration descriptor (`drawer.registerMaterial(mod.desc(host.gpu.MaterialDesc))`). The compiled files come from `options.compiled`.
/// With a layout file there (`NAME.layout.zon`, written by `shaders.sh --material`) the module also has `layout`, `layout_hash`
/// and `Params`, the extern struct of the shader's own parameter block, so a game never writes that struct by hand.
pub fn addMaterialShader(b: *std.Build, gabkit_dep: *std.Build.Dependency, options: MaterialShaderOptions) *std.Build.Module {
    const files = b.addWriteFiles();
    if (options.regenerate) {
        const run = b.addSystemCommand(&.{"sh"});
        run.addFileArg(gabkit_dep.path("scripts/shaders.sh"));
        run.addArg("--work");
        run.addDirectoryArg(std.Build.LazyPath.cache_root);
        // glslang and SPIRV-Cross are built under the calling build's own cache, never in the (shared, maybe read-only)
        // dependency directory.
        if (!b.graph.environ_map.contains("GABKIT_GLSLANG") or !b.graph.environ_map.contains("GABKIT_SPIRV_CROSS")) {
            const glslang = gabkit_dep.builder.lazyDependency("glslang", .{});
            const spirv_cross = gabkit_dep.builder.lazyDependency("spirv_cross", .{});
            if (glslang == null or spirv_cross == null) return b.createModule(.{ .root_source_file = files.add("material.zig", "") });
            run.addDirectoryArg(glslang.?.path("."));
            run.addDirectoryArg(spirv_cross.?.path("."));
        }
        run.addArg("--material");
        run.addFileArg(options.source orelse @panic("MaterialShaderOptions.regenerate needs a source"));
        run.addArg("--out");
        run.addDirectoryArg(b.path(options.compiled));
        run.has_side_effects = true;
        files.step.dependOn(&run.step);
    }
    const suffixes = [_][]const u8{ ".frag.spv", ".frag.msl", "-array.frag.spv", "-array.frag.msl", "-straight.frag.spv", "-straight.frag.msl", "-straight-array.frag.spv", "-straight-array.frag.msl", ".abi" };
    for (suffixes) |suffix| {
        const file = b.fmt("{s}{s}", .{ options.name, suffix });
        _ = files.addCopyFile(b.path(b.fmt("{s}/{s}", .{ options.compiled, file })), file);
    }
    // The masked variants (a UI node's material under a soft mask) are new: a `compiled` directory built before them still
    // embeds, and a mask over its material then fails the frame until `-Dregenerate-materials` builds them.
    const masked_suffixes = [_][]const u8{ "-masked-straight.frag.spv", "-masked-straight.frag.msl", "-masked-straight-array.frag.spv", "-masked-straight-array.frag.msl" };
    const has_masked = options.regenerate or blk: {
        b.root.access(b.graph.io, b.fmt("{s}/{s}{s}", .{ options.compiled, options.name, masked_suffixes[0] }), .{}) catch break :blk false;
        break :blk true;
    };
    if (has_masked) for (masked_suffixes) |suffix| {
        const file = b.fmt("{s}{s}", .{ options.name, suffix });
        _ = files.addCopyFile(b.path(b.fmt("{s}/{s}", .{ options.compiled, file })), file);
    };
    // The glyph variants (a UI text's material) are newer still: without them the material draws sprites, and text with it
    // draws plain until `-Dregenerate-materials` builds them.
    const glyph_suffixes = [_][]const u8{ "-glyph-straight-array.frag.spv", "-glyph-straight-array.frag.msl", "-glyph-masked-straight-array.frag.spv", "-glyph-masked-straight-array.frag.msl" };
    const has_glyph = options.regenerate or blk: {
        b.root.access(b.graph.io, b.fmt("{s}/{s}{s}", .{ options.compiled, options.name, glyph_suffixes[0] }), .{}) catch break :blk false;
        break :blk true;
    };
    if (has_glyph) for (glyph_suffixes) |suffix| {
        const file = b.fmt("{s}{s}", .{ options.name, suffix });
        _ = files.addCopyFile(b.path(b.fmt("{s}/{s}", .{ options.compiled, file })), file);
    };
    const n = options.name;
    // The layout file (`NAME.layout.zon`, docs/formats/material-layout.md) gives `Params` and the layout hash. A `compiled`
    // directory built before layout files existed still embeds: the material works from code and cannot be named in a screen
    // until `-Dregenerate-materials` writes the file.
    const has_layout = options.regenerate or blk: {
        b.root.access(b.graph.io, b.fmt("{s}/{s}.layout.zon", .{ options.compiled, n }), .{}) catch break :blk false;
        break :blk true;
    };
    if (has_layout) {
        _ = files.addCopyFile(b.path(b.fmt("{s}/{s}.layout.zon", .{ options.compiled, n })), "layout.zon");
        // The layout reader is the UI package's (`gk_ui.material_layout`), copied in: it needs only std, so the module needs no
        // target of its own.
        const ui_dep = gabkit_dep.builder.dependency("gabkit_ui", .{ .renderer = false });
        _ = files.addCopyFile(ui_dep.path("src/material_layout.zig"), "material_layout.zig");
    }
    const layout_decls = if (has_layout)
        \\const material_layout = @import("material_layout.zig");
        \\/// The shader's parameter block, from its own reflection (`layout.zon`; `host.materialLayout` gives the file to `addUiBake`).
        \\pub const layout: material_layout.Layout = @import("layout.zon");
        \\/// The extern struct of the parameter block: pass it to `Material.custom`. Members keep the shader's names and offsets.
        \\pub const Params = material_layout.Params(layout);
        \\/// The hash a screen that names this shader was baked against (`MaterialDesc.layout_hash`).
        \\pub const layout_hash: ?u64 = material_layout.hash(layout);
        \\
    else
        \\/// No layout file: compile the shader again (`-Dregenerate-materials`) to name it in a screen and get `Params`.
        \\pub const layout_hash: ?u64 = null;
        \\
    ;
    // Live builds watch `NAME.frag` beside the compiled folder without game code (`MaterialDesc.source`, `host.shader_reload`). Absolute,
    // as the host directory is: the game runs from any directory. Empty when the file is not there.
    const source_path: []const u8 = blk: {
        const rel = b.fmt("{s}/{s}.frag", .{ std.fs.path.dirname(options.compiled) orelse ".", n });
        b.root.access(b.graph.io, rel, .{}) catch break :blk "";
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = b.root.root_dir.handle.realPathFile(b.graph.io, if (b.root.sub_path.len == 0) rel else b.fmt("{s}/{s}", .{ b.root.sub_path, rel }), &buf) catch break :blk "";
        break :blk b.dupe(buf[0..len]);
    };
    const masked_fields = if (has_masked) b.fmt(
        \\    .fragment_masked_straight = .{{ @embedFile("{[n]s}-masked-straight.frag.spv"), @embedFile("{[n]s}-masked-straight.frag.msl") }},
        \\    .fragment_masked_straight_array = .{{ @embedFile("{[n]s}-masked-straight-array.frag.spv"), @embedFile("{[n]s}-masked-straight-array.frag.msl") }},
        \\
    , .{ .n = n }) else "";
    const glyph_fields = if (has_glyph) b.fmt(
        \\    .fragment_glyph = .{{ @embedFile("{[n]s}-glyph-straight-array.frag.spv"), @embedFile("{[n]s}-glyph-straight-array.frag.msl") }},
        \\    .fragment_glyph_masked = .{{ @embedFile("{[n]s}-glyph-masked-straight-array.frag.spv"), @embedFile("{[n]s}-glyph-masked-straight-array.frag.msl") }},
        \\
    , .{ .n = n }) else "";
    const source = b.fmt(
        \\pub const name = "{[n]s}";
        \\/// The GABKIT_MATERIAL_ABI the shader was compiled against.
        \\pub const abi: u32 = std.fmt.parseInt(u32, std.mem.trim(u8, @embedFile("{[n]s}.abi"), " \n"), 10) catch @compileError("{[n]s}.abi is not a number");
        \\/// The absolute path of `{[n]s}.frag` beside the compiled folder, or empty. Live builds only use it (`MaterialDesc.source`).
        \\pub const source_path: []const u8 = "{[path]f}";
        \\const std = @import("std");
        \\/// The registration descriptor: `drawer.registerMaterial(material.desc(host.gpu.MaterialDesc))`.
        \\pub fn desc(comptime Desc: type) Desc {{
        \\    var d: Desc = .{{
        \\    .name = name,
        \\    .abi = abi,
        \\    .samplers = {[samplers]d},
        \\    .fragment = .{{ @embedFile("{[n]s}.frag.spv"), @embedFile("{[n]s}.frag.msl") }},
        \\    .fragment_array = .{{ @embedFile("{[n]s}-array.frag.spv"), @embedFile("{[n]s}-array.frag.msl") }},
        \\    .fragment_straight = .{{ @embedFile("{[n]s}-straight.frag.spv"), @embedFile("{[n]s}-straight.frag.msl") }},
        \\    .fragment_straight_array = .{{ @embedFile("{[n]s}-straight-array.frag.spv"), @embedFile("{[n]s}-straight-array.frag.msl") }},
        \\{[masked]s}{[glyph]s}    .layout_hash = layout_hash,
        \\    }};
        \\    if (@FieldType(Desc, "source") != void) d.source = source_path;
        \\    return d;
        \\}}
        \\{[layout]s}
    , .{ .n = n, .samplers = options.samplers, .masked = masked_fields, .glyph = glyph_fields, .path = std.zig.fmtString(source_path), .layout = layout_decls });
    return b.createModule(.{ .root_source_file = files.add(b.fmt("{s}_material.zig", .{n}), source) });
}

/// The two build profiles of a game (docs/dev-loop.md). They are fixed here, never chosen by a per-command flag.
pub const Profile = android_apk.Profile;

pub const GameOptions = struct {
    /// The executable's name.
    name: []const u8,
    /// A desktop target: the dev profile is for the machine you edit on.
    target: std.Build.ResolvedTarget,
    /// Called once per profile (so twice) with that profile's own host dependency, target and optimize mode, like
    /// `addAndroidApk`'s `create_game`. It returns the game's root module with its own imports. `addGame` adds `gk_host` from
    /// `dep` afterwards, then panics if any module reachable from the game imports a `gk_host` that is not `dep`'s. The callback
    /// must not declare `b.option` or `b.step` (the second call would collide); declare options in `build()` before calling
    /// `addGame` and keep them in a file-level `var` the callback reads (templates/minimal). `addAssets` may be called here: the
    /// second profile's identical call shares the first one's bake.
    create_game: *const fn (*std.Build, *std.Build.Dependency, std.Build.ResolvedTarget, std.builtin.OptimizeMode) *std.Build.Module,
    /// The caller's name for GabKit's host package in its `build.zig.zon`.
    dependency: []const u8 = "gabkit_host",
    /// The release profile's mode.
    release_optimize: enum { safe, fast } = .safe,
    /// Prepended to the step names `dev`, `dev-build`, `check`, `release`, `gk-ctl`, `gk-ctl-bin`, `gk-prof` and `gk-prof-bin`, so one build.zig can hold several
    /// games (`"tool-"` gives `tool-dev`). A non-empty prefix also moves the watcher's state to `.gk-dev-<prefix>`.
    step_prefix: []const u8 = "",
    /// The name of the top-level compile-only step (`step_prefix` is prepended: `"tool-"` gives `tool-check`). `null` registers no
    /// top-level step, for a game that has its own `check` (a second step of that name panics at configure time). `Game.check` is
    /// the compile-only step either way, so the game wires it into its own:
    ///
    ///     const game = host.addGame(b, .{ ..., .check_step = null });
    ///     my_check.dependOn(game.check);
    check_step: ?[]const u8 = "check",
    /// The host package's build options, passed to both profiles' host dependency. The dev profile always has agent control on;
    /// `.agent_control` is for the release profile. To keep every dev tool in a release binary:
    /// `.host = .{ .profiler = true, .capture = true, .agent_control = true }`.
    host: HostOptions = .{},
};

/// The host package's `-D` options for `GameOptions.host` and `AndroidApkOptions.host` (the same type as `android_apk.HostOptions`).
pub const HostOptions = android_apk.HostOptions;

pub const Game = struct {
    dev: *std.Build.Step.Compile,
    release: *std.Build.Step.Compile,
    /// The host package built for each profile (for `module("gk_devtools")` and the like).
    dev_dependency: *std.Build.Dependency,
    release_dependency: *std.Build.Dependency,
    /// What `zig build dev` rebuilds on every edit: the dev binary under the watcher's prefix (`.gk-dev/out`). Make files the
    /// running game reads beside its binary depend on this step and install into `dev_bin`.
    dev_build: *std.Build.Step,
    /// The build-start marker (docs/dev-loop.md "The build-start marker"). Every step the game's graph had when `addGame` returned
    /// already depends on it. A step you add afterwards that reads a file the dev build reads (an asset install, a generator) must
    /// `dependOn(game.marker)`, or an agent's compile check can pair its edit with a build that read the file earlier.
    marker: *std.Build.Step,
    /// The `release` step: it installs the release binary into `.bin`. Make files the release game reads beside its binary
    /// (assets installed into `.bin`) a dependency of it, so `zig build release` into a clean prefix gives a game that runs.
    release_step: *std.Build.Step,
    /// `zig build check` (`GameOptions.check_step`; with `null` no `zig build` name reaches it, so depend on it from your own `check`): a compile-only build of the dev profile (`-fno-emit-bin`: it analyses and reports every error but generates
    /// no code and links nothing) for the fastest error check. It has no marker dependency of its own, but the shared dev root module's
    /// dependencies do, so the marker step runs too; it is harmless: it prints nothing without the watcher's `GK_DEV_MARK`.
    check: *std.Build.Step,
    /// Where the dev profile installs its binary, under the install prefix. It is not `.bin`, so a one-shot `dev-build` never
    /// overwrites the release binary.
    dev_bin: std.Build.InstallDir = .{ .custom = "dev/bin" },

    /// Installs a bake's packs (`*.gkpack`; `baked` is either profile's `addAssets` result, the two share one bake) beside both
    /// profiles, where the game finds them with the asset root `../assets` (`host.app.Config.asset_root`): dev under `dev/assets`
    /// (a dependency of `dev_build`, after `marker`: the packs come from files the edits change) and release under `assets` (a
    /// dependency of `release_step`; make the default install step depend on `release_step` to get it from `zig build`).
    /// The folders are not prefixed by `GameOptions.step_prefix`: two games that each install assets write the same folders, and a pack name both use is overwritten by the last install. Give each game's packs distinct names (they are not known at configure time, so this is not checked).
    pub fn installAssets(game: Game, b: *std.Build, baked: gabkit_build.BakedAssets) void {
        const release = b.addInstallDirectory(.{ .source_dir = baked.directory, .install_dir = .prefix, .install_subdir = "assets", .include_extensions = &.{".gkpack"} });
        game.release_step.dependOn(&release.step);
        const dev = b.addInstallDirectory(.{ .source_dir = baked.directory, .install_dir = .{ .custom = "dev" }, .install_subdir = "assets", .include_extensions = &.{".gkpack"} });
        dev.step.dependOn(game.marker);
        game.dev_build.dependOn(&dev.step);
    }
};

/// Panics when a module reachable from `root` imports a host module other than `host`, under any import name: two host modules in
/// one binary would split every global of the host (the same check the scene editor makes for the text API). A module is a host
/// module when its root source file is the host's `root.zig`, which also catches a second instance of the host dependency whose
/// options differ from this app's (a release app on a Debug build passes `agent-control = false`, so a game's own
/// `b.dependency("gabkit_host", .{ .optimize = .debug })` is a different instance).
fn requireSingleHost(b: *std.Build, root: *std.Build.Module, host: *std.Build.Module) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    var stack: std.ArrayList(*std.Build.Module) = .empty;
    stack.append(b.allocator, root) catch @panic("out of memory");
    while (stack.pop()) |module| {
        if (module == host) continue;
        if ((seen.getOrPut(b.allocator, module) catch @panic("out of memory")).found_existing) continue;
        for (module.import_table.keys(), module.import_table.values()) |name, dependency| {
            if (dependency != host and (std.mem.eql(u8, name, "gk_host") or sameRootFile(dependency, host)))
                std.debug.panic("addGame/addAndroidApp: the game module imports \"{s}\", a host that is not this profile's host dependency (a different dependency instance of gabkit_host, or one with other options): create_game must take the host from its modules argument (modules.gk_host) and import no other, because two hosts in one binary split every global of the host", .{name});
            stack.append(b.allocator, dependency) catch @panic("out of memory");
        }
    }
}

/// Whether two modules have the same root source file (a package's file, whichever dependency instance made the module).
fn sameRootFile(a: *std.Build.Module, b: *std.Build.Module) bool {
    const fa = moduleRootFile(a) orelse return false;
    const fb = moduleRootFile(b) orelse return false;
    return std.mem.eql(u8, fa, fb);
}

/// The absolute path of the directory holding `owner`'s build.zig (falls back to the path as given).
fn buildRootPath(owner: *std.Build) []const u8 {
    const graph = owner.graph;
    const raw = owner.root.toString(graph.arena) catch @panic("out of memory");
    return std.Io.Dir.cwd().realPathFileAlloc(graph.io, raw, graph.arena) catch raw;
}

/// The directory of a module's root source file, absolute; null for a generated or unresolvable root.
fn moduleRootDir(module: *std.Build.Module) ?[]const u8 {
    return std.fs.path.dirname(moduleRootFile(module) orelse return null);
}

/// A module's root source file, absolute; null for a generated or unresolvable root.
fn moduleRootFile(module: *std.Build.Module) ?[]const u8 {
    const lazy = module.root_source_file orelse return null;
    const owner: *std.Build, const sub_path: []const u8 = switch (lazy) {
        .src_path => |p| .{ p.owner, p.sub_path },
        .dependency => |d| .{ d.dependency.builder, d.sub_path },
        else => return null,
    };
    const arena = owner.graph.arena;
    return std.fs.path.join(arena, &.{ buildRootPath(owner), sub_path }) catch @panic("out of memory");
}

/// Directories never watched: caches, installs, fetched packages (immutable by hash) and the watcher's own state.
fn skipWatchDir(name: []const u8) bool {
    for ([_][]const u8{ ".git", ".zig-cache", "zig-cache", "zig-out", "zig-pkg", "node_modules" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return std.mem.startsWith(u8, name, ".gk-dev");
}

/// `docs` and `artifacts` directly below a watched root (a build root, the host or core root, a module tree) are not build inputs
/// and agents write there constantly. A directory of that name deeper down is watched.
fn skipRootChild(name: []const u8) bool {
    return std.mem.eql(u8, name, "docs") or std.mem.eql(u8, name, "artifacts");
}

fn collectWatchDirs(b: *std.Build, dir: []const u8, out: *std.StringArrayHashMapUnmanaged(void), is_root: bool) void {
    const graph = b.graph;
    // Fetched packages live in the project's `zig-pkg/` and never change in place (the name is their hash).
    if (std.mem.indexOf(u8, dir, "/zig-pkg/") != null) return;
    if ((out.getOrPut(graph.arena, dir) catch @panic("out of memory")).found_existing) return;
    var handle = std.Io.Dir.cwd().openDir(graph.io, dir, .{ .iterate = true }) catch return;
    defer handle.close(graph.io);
    var it = handle.iterate();
    while (it.next(graph.io) catch return) |entry| {
        if (entry.kind != .directory or skipWatchDir(entry.name) or (is_root and skipRootChild(entry.name))) continue;
        collectWatchDirs(b, std.fs.path.join(graph.arena, &.{ dir, entry.name }) catch @panic("out of memory"), out, false);
    }
}

/// The modules `root` imports, directly or not, and `root` itself: what `Module.getGraph` returns, without its cache. `getGraph`
/// keeps its first answer in the module (`cached_graph`) and Zig's own serialization reads that answer after `build()` returned,
/// so calling it here would hide every import added after `addGame` (`game.dev.root_module.addOptions(...)`) from Zig, which
/// then panics on the missing module.
fn moduleGraph(b: *std.Build, root: *std.Build.Module) []const *std.Build.Module {
    const arena = b.graph.arena;
    var modules: std.AutoArrayHashMapUnmanaged(*std.Build.Module, void) = .empty;
    modules.put(arena, root, {}) catch @panic("out of memory");
    var next: usize = 0;
    while (next < modules.count()) : (next += 1) {
        for (modules.keys()[next].import_table.values()) |other| modules.put(arena, other, {}) catch @panic("out of memory");
    }
    return modules.keys();
}

/// What Zig 0.17.1 adds to a Compile step only while it serializes the build graph, after `build()` returned
/// (`std/Build/Serialize.zig` `createModuleDependenciesForStep`): the step that generates each file of the step's module graph
/// (root sources, include directories, library paths, C sources, linked objects and libraries). It is done here, at configure time,
/// on the real step: the edges are the ones Zig adds later, and the walk in `addBuildMarker` can then see them. `dependOn` appends a
/// repeat, so Zig's own pass adds each edge a second time; a repeated edge is harmless (Zig repeats one itself whenever two modules
/// share a generated file). Keep in step with that function when Zig changes.
fn addModuleStepDependencies(b: *std.Build, step: *std.Build.Step) void {
    const compile = step.cast(std.Build.Step.Compile) orelse return;
    for (moduleGraph(b, compile.root_module)) |mod| {
        if (mod.root_source_file) |lp| lp.addStepDependencies(step);
        for (mod.include_dirs.items) |include_dir| switch (include_dir) {
            .path, .path_system, .path_after, .framework_path, .framework_path_system, .embed_path => |lp| lp.addStepDependencies(step),
            .other_step => |other| {
                other.getEmittedIncludeTree().addStepDependencies(step);
                step.dependOn(&other.step);
            },
            .config_header_step => |other| step.dependOn(&other.step),
        };
        for (mod.lib_paths.items) |lp| lp.addStepDependencies(step);
        for (mod.rpaths.items) |rpath| switch (rpath) {
            .lazy_path => |lp| lp.addStepDependencies(step),
            .special => {},
        };
        for (mod.link_objects.items) |link_object| switch (link_object) {
            .static_path, .assembly_file => |lp| lp.addStepDependencies(step),
            .other_step => |other| step.dependOn(&other.step),
            .system_lib => {},
            .c_source_file => |source| source.file.addStepDependencies(step),
            .c_source_files => |source_files| source_files.root.addStepDependencies(step),
            .win32_resource_file => |rc_source| {
                rc_source.file.addStepDependencies(step);
                for (rc_source.include_paths) |lp| lp.addStepDependencies(step);
            },
        };
    }
}

/// The build-start marker (docs/dev-loop.md "The agent rule"). A zig build in watch mode prints nothing when a rebuild begins, so the
/// dev profile makes every step that leads to the dev binary (and so could read an edited file) depend on a Run step of
/// `tools/gk-dev-mark.zig`, which prints the start on stderr. Only the watcher turns it on (`GK_DEV_MARK`, see `gk-dev-mark.zig`).
/// The Run step re-runs whenever anything in the module trees of the game's import graph changes: Zig only lets a module import
/// files below its root source file's directory, so those trees hold every source and `@embedFile` the dev binary can read. A
/// superset of the compile's inputs only makes the marker fire more often, which is the safe direction. Zig 0.17.1 has no recursive
/// directory watch for a Run step, so each directory is an `Options` path-directory input.
///
/// The walk covers the steps the game's graph has now, with the module-graph edges Zig would add later made explicit
/// (`addModuleStepDependencies`). A step added afterwards (for example one installing a file beside the dev binary) is not in it:
/// it must `dependOn` the returned step itself. Returns the marker.
fn addBuildMarker(b: *std.Build, dev_dep: *std.Build.Dependency, game: *std.Build.Step.Compile, final: *std.Build.Step, state_name: []const u8) *std.Build.Step {
    const arena = b.graph.arena;
    // Every step that leads to the binary (the game's and the engine's), found before the marker's own steps exist: none may read a
    // source before the marker stamps.
    var readers: std.ArrayList(*std.Build.Step) = .empty;
    var seen_steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var stack: std.ArrayList(*std.Build.Step) = .empty;
    stack.append(arena, final) catch @panic("out of memory");
    while (stack.pop()) |step| {
        if ((seen_steps.getOrPut(arena, step) catch @panic("out of memory")).found_existing) continue;
        addModuleStepDependencies(b, step);
        if (step.tag != .top_level) readers.append(arena, step) catch @panic("out of memory");
        for (step.dependencies.items) |dependency| stack.append(arena, dependency) catch @panic("out of memory");
    }

    // The roots the coordinator named: the game's build root, the host package root and the GabKit core root (the host's parent
    // directory: `.gabkit = .{ .path = ".." }`), then every module tree of the import graph wherever it lives.
    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    const host_root = buildRootPath(dev_dep.builder);
    collectWatchDirs(b, buildRootPath(b), &dirs, true);
    collectWatchDirs(b, host_root, &dirs, true);
    if (std.fs.path.dirname(host_root)) |core_root| collectWatchDirs(b, core_root, &dirs, true);
    for (readers.items) |step| {
        const compile = step.cast(std.Build.Step.Compile) orelse continue;
        for (moduleGraph(b, compile.root_module)) |module|
            if (moduleRootDir(module)) |dir| collectWatchDirs(b, dir, &dirs, true);
    }

    const inputs = b.addOptions();
    for (dirs.keys(), 0..) |dir, i|
        inputs.addOptionPathDirectory(b.fmt("d{d}", .{i}), b.graph.cwdRelativePath(dir));

    const helper = b.addExecutable(.{ .name = "gk-dev-mark", .root_module = b.createModule(.{
        .root_source_file = dev_dep.path("tools/gk-dev-mark.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) });
    const marker = b.addRunArtifact(helper);
    marker.addArg(std.fs.path.join(arena, &.{ buildRootPath(b), state_name }) catch @panic("out of memory"));
    marker.step.dependOn(&inputs.step);
    // It always runs when it is in a rebuild (the directory inputs decide whether it is), and it inherits stderr: the line it
    // prints reaches the watcher on the pipe of the nested zig, in order with the build summaries.
    marker.has_side_effects = true;
    marker.stdio = .inherit;
    for (readers.items) |step| step.dependOn(&marker.step);
    // A rebuild that runs the marker re-makes every step that depends on it (Zig invalidates all dependants of a dirty step).
    // Under the watcher's `-fincremental` a re-made compile is an update of its compiler server, which rewrites its output even
    // when nothing changed, and the game's compile watches the libraries it links: each edit would start a second build, without
    // a marker. Only the game compiles incrementally; every other compile is a one-shot compile whose cache hit writes nothing.
    // Outside `--watch` every compile is one-shot anyway; the flag only adds `-fno-incremental` to these compiles' cache keys.
    for (readers.items) |step| if (step.cast(std.Build.Step.Compile)) |compile| if (compile != game) {
        compile.incremental = false;
    };
    return &marker.step;
}

/// Adds the dev and release profiles of a desktop game and the steps `dev` (the watcher: rebuilds on save, relaunches the game,
/// writes `.gk-dev/status.zon`), `dev-build` (what the watcher rebuilds), `release` (installs the release binary), `gk-ctl`
/// (`zig build gk-ctl -- <args>`: the live-control client, run from the build root where the watcher runs the game), `gk-ctl-bin`
/// (installs the client into `zig-out/bin`, for exit codes: `zig build` reports any step failure as 1) and `gk-prof`
/// (`zig build gk-prof -- summary artifacts/x.gkprof`: the offline profiler, built for this machine), each with
/// `GameOptions.step_prefix`. Also `check` (a compile-only dev build) and `gk-prof-bin` (installs gk-prof). The caller decides what the default install step builds. Add `.gk-dev*/` to the game's `.gitignore`.
pub fn addGame(b: *std.Build, options: GameOptions) Game {
    const target = options.target;
    if (target.result.abi.isAndroid() or target.result.os.tag == .ios) @panic("addGame is desktop-only; use addMobileApp");
    const own_backend = target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux;
    var built: [2]*std.Build.Step.Compile = undefined;
    var deps: [2]*std.Build.Dependency = undefined;
    for ([_]Profile{ .dev, .release }, 0..) |profile, i| {
        const optimize: std.builtin.OptimizeMode = switch (profile) {
            .dev => .debug,
            .release => if (options.release_optimize == .fast) .fast else .safe,
        };
        const host = options.host;
        // Only options the game set are passed (null leaves an option out), so a game that sets none gets the same dependency
        // instance as its own `b.dependency(..., .{ .target, .optimize })`.
        const dep = b.dependency(options.dependency, .{
            .target = target,
            .optimize = optimize,
            .@"agent-control" = if (profile == .dev) true else host.agent_control,
            .effekseer = if (host.effekseer) true else @as(?bool, null),
            .profiler = host.profiler,
            .capture = host.capture,
            .harden = if (profile == .release and host.harden) true else @as(?bool, null),
            .@"check-revision" = host.check_revision,
            .@"asset-hot-reload" = host.asset_hot_reload,
            .@"ui-hot-reload" = host.ui_hot_reload,
            .@"history-seconds" = if (profile == .dev) host.history_seconds else null,
            .@"history-mb" = if (profile == .dev) host.history_mb else null,
        });
        const game = options.create_game(b, dep, target, optimize);
        game.addImport("gk_host", dep.module("gk_host"));
        requireSingleHost(b, game, dep.module("gk_host"));
        game.omit_frame_pointer = false;
        // A hardened release keeps its debug info here and is stripped when installed (below).
        if (profile == .release and host.harden) game.strip = false;
        const exe = b.addExecutable(.{ .name = options.name, .root_module = game });
        if (target.result.os.tag == .linux) {
            exe.use_llvm = profile == .release or !own_backend;
            exe.use_lld = exe.use_llvm.?;
            // The own linker and incremental updates skip the hash of the whole binary.
            if (profile == .release) exe.build_id = .sha1;
        } else if (profile == .dev) {
            exe.use_llvm = true;
        }
        built[i] = exe;
        deps[i] = dep;
    }
    const dev_dep = deps[0];
    var result: Game = .{ .dev = built[0], .release = built[1], .dev_dependency = deps[0], .release_dependency = deps[1], .dev_build = undefined, .marker = undefined, .release_step = undefined, .check = undefined };

    const dev_install = b.addInstallArtifact(built[0], .{ .dest_dir = .{ .override = result.dev_bin } });
    result.dev_build = b.step(b.fmt("{s}dev-build", .{options.step_prefix}), "What the dev step rebuilds: the dev profile, installed under dev/bin of the prefix");
    result.dev_build.dependOn(&dev_install.step);
    // Own state directory per prefix, so two games' caches, locks and statuses never mix.
    const state_name = if (options.step_prefix.len != 0) b.fmt(".gk-dev-{s}", .{std.mem.trimEnd(u8, options.step_prefix, "-")}) else ".gk-dev";
    result.marker = addBuildMarker(b, dev_dep, built[0], &dev_install.step, state_name);

    const release_step = b.step(b.fmt("{s}release", .{options.step_prefix}), "Build and install the release profile (LLVM ReleaseSafe)");
    if (options.host.harden) {
        // The installed binary has no symbols and no debug info; the full one goes to `symbols/` and is what `gk-crash` decodes a
        // report with (it holds the error names and the line tables; the build ID ties a report to it).
        const symbols: std.Build.InstallDir = .{ .custom = "symbols" };
        release_step.dependOn(&b.addInstallArtifact(built[1], .{ .dest_dir = .{ .override = symbols } }).step);
        const strip = b.addRunArtifact(dev_dep.artifact("gk-strip"));
        strip.addArtifactArg(built[1]);
        release_step.dependOn(&b.addInstallBinFile(strip.addOutputFileArg(built[1].out_filename), built[1].out_filename).step);
    } else {
        release_step.dependOn(&b.addInstallArtifact(built[1], .{}).step);
    }
    result.release_step = release_step;

    // A second Compile over the dev game's module that nothing asks for a binary of, so Zig runs it with `-fno-emit-bin`.
    const check_exe = b.addExecutable(.{ .name = options.name, .root_module = built[0].root_module });
    check_exe.use_llvm = built[0].use_llvm;
    check_exe.use_lld = built[0].use_lld;
    if (options.check_step) |name| {
        result.check = b.step(b.fmt("{s}{s}", .{ options.step_prefix, name }), "Compile-check the dev profile: every error, no code generated and no binary (fast)");
    } else {
        // A top-level step that is not in `top_level_steps`: `zig build -l` does not list it and the game's own `check` keeps the name (a step name that is unique, so the build graph never merges the two).
        const holder = b.graph.arena.create(std.Build.Step.TopLevel) catch @panic("OOM");
        holder.* = .{ .step = .init(.{ .tag = .top_level, .name = b.fmt("{s}check-compile", .{options.step_prefix}), .owner = b }), .description = "" };
        result.check = &holder.step;
    }
    result.check.dependOn(&check_exe.step);

    const watcher = b.addExecutable(.{ .name = "gk-dev", .root_module = b.createModule(.{
        .root_source_file = dev_dep.path("tools/gk-dev.zig"),
        .target = b.graph.host,
        // It hashes the game binary (400 MB with debug info) after every build: 60 ms in ReleaseSafe, over a second in Debug.
        .optimize = .safe,
    }) });
    const run = b.addRunArtifact(watcher);
    run.addArg(b.graph.zig_exe);
    run.addDirectoryArg(b.path("."));
    run.addArgs(&.{ result.dev_build.name, b.fmt("dev/bin/{s}", .{built[0].out_filename}) });
    if (options.step_prefix.len != 0) run.addArgs(&.{ "--state", state_name });
    // Zig's incremental mode needs its own backend; with LLVM it prints "TODO implement saving linker state for lld".
    if (!own_backend) run.addArg("--no-incremental");
    run.addPassthruArgs();
    run.has_side_effects = true;
    run.stdio = .inherit;
    b.step(b.fmt("{s}dev", .{options.step_prefix}), "Run the dev loop: rebuild on save, relaunch the game, write .gk-dev/status.zon (-- --clean starts from nothing, -- --no-run never starts the game)").dependOn(&run.step);

    const ctl = gkCtlExe(b, dev_dep);
    const ctl_run = b.addRunArtifact(ctl);
    // The watcher runs the game from the build root and gk-ctl looks in ./artifacts (the game's --gk-out): the same place.
    // Relative arguments (`shot out.png`, `push FILE`, `--dir rel`) resolve against the build root too; a game started from
    // another directory writes its discovery file there, which this step does not see (pass `--dir`).
    // `zig build` reports any failure of this step as exit 1 and pays a configure each call; scripted loops and exit-code
    // checks (2 = a failed step or expect, 3 = no game) run the installed binary (`gk-ctl-bin`, zig-out/bin/gk-ctl) instead.
    ctl_run.setCwd(b.path("."));
    ctl_run.addPassthruArgs();
    ctl_run.has_side_effects = true;
    ctl_run.stdio = .inherit;
    b.step(b.fmt("{s}gk-ctl", .{options.step_prefix}), "Run gk-ctl against the running dev game: zig build gk-ctl -- <command> (any failure is exit 1; for exit codes run the binary from gk-ctl-bin)").dependOn(&ctl_run.step);
    b.step(b.fmt("{s}gk-ctl-bin", .{options.step_prefix}), "Install gk-ctl into zig-out/bin: run it from the build root for scripted loops and exit codes (2 failed step, 3 no game)").dependOn(&b.addInstallArtifact(ctl, .{}).step);

    // The offline profiler (docs/formats/gkprof.md), run from the build root: under the dev loop a capture lands in its `artifacts/`.
    const prof_run = b.addRunArtifact(dev_dep.artifact("gk-prof"));
    prof_run.setCwd(b.path("."));
    prof_run.addPassthruArgs();
    prof_run.has_side_effects = true;
    prof_run.stdio = .inherit;
    b.step(b.fmt("{s}gk-prof", .{options.step_prefix}), "Run the offline profiler from the build root: zig build gk-prof -- summary artifacts/FILE.gkprof (also export, diff, --help)").dependOn(&prof_run.step);

    b.step(b.fmt("{s}gk-prof-bin", .{options.step_prefix}), "Install gk-prof into zig-out/bin: run it from the build root without a rebuild per call").dependOn(&b.addInstallArtifact(dev_dep.artifact("gk-prof"), .{}).step);

    // Decodes a crash report of a hardened release (docs/host.md "Hardened builds"). The binary is the unstripped one in `zig-out/symbols/`.
    const crash_run = b.addRunArtifact(dev_dep.artifact("gk-crash"));
    crash_run.setCwd(b.path("."));
    crash_run.addPassthruArgs();
    crash_run.has_side_effects = true;
    crash_run.stdio = .inherit;
    b.step(b.fmt("{s}gk-crash", .{options.step_prefix}), "Decode a crash report: zig build gk-crash -- report.txt zig-out/symbols/<game> (the unstripped binary of the build that wrote it)").dependOn(&crash_run.step);

    return result;
}

pub const IosAppOptions = ios_app.Options;
pub const IosApp = ios_app.App;
pub const IosDestination = ios_app.Destination;
pub const IosSigning = ios_app.Signing;
pub const IosModules = ios_app.Modules;

/// Builds an iOS app bundle for the simulator or an iPhone (docs/host.md "iOS"). `dep` is the `gabkit_host` dependency. On a
/// machine that cannot build it (not a Mac, or no Xcode) it still returns, and the bundle and install step fail when run.
pub fn addIosApp(b: *std.Build, dep: *std.Build.Dependency, options: IosAppOptions) IosApp {
    if (ios_app.unavailable(b, options)) |message| return ios_app.failed(b, message);
    const target = ios_app.target(b, options);
    const h = options.host;
    const debug = options.optimize == .debug;
    // Only options the game set are passed (null leaves an option out), as for an Android app.
    const mobile = b.dependencyFromBuildZig(@This(), .{
        .target = target,
        .optimize = options.optimize,
        .@"agent-control" = if (debug) h.agent_control orelse false else h.agent_control,
        .effekseer = if (h.effekseer) true else @as(?bool, null),
        .profiler = h.profiler,
        .capture = if (debug) h.capture orelse false else h.capture,
        .@"check-revision" = h.check_revision,
        .@"asset-hot-reload" = h.asset_hot_reload,
        .@"ui-hot-reload" = h.ui_hot_reload,
    }).module("gk_host");
    const game = options.create_game(b, dep, target, options.optimize, .{ .gk_host = mobile, .gk_ui = mobile.import_table.get("gk_ui").? });
    requireSingleHost(b, game, mobile);
    return ios_app.link(b, mobile, game, options);
}
pub const AndroidApkOptions = android_apk.Options;
pub const AndroidApkModules = android_apk.Modules;
pub const AndroidAbi = android_apk.Abi;
pub const AndroidMaven = android_apk.Maven;
pub const AndroidGlue = android_apk.Glue;
pub const AndroidApp = android_gradle.App;

/// Build helpers for GabKit's own examples and its consumer fixture. Not part of the consumer API: a game does not
/// call these, and they change without a migration note.
pub const examples = struct {
    /// The build options module `example/store_demo.zig` imports as `store_demo_options`. Every id and key comes from
    /// `-D` options of the calling build (never from source); call it once per build.
    pub fn storeDemoOptions(b: *std.Build, application_id: []const u8) *std.Build.Module {
        const options = b.addOptions();
        const text = struct {
            fn get(builder: *std.Build, name: []const u8, description: []const u8, default: []const u8) []const u8 {
                return builder.option([]const u8, name, description) orelse default;
            }
        }.get;
        options.addOption([]const u8, "application_id", application_id);
        options.addOption([]const u8, "consumable_id", text(b, "store-consumable-id", "Play Console / App Store product id of the consumable (default gems_100)", "gems_100"));
        options.addOption([]const u8, "non_consumable_id", text(b, "store-non-consumable-id", "Product id of the non-consumable (default growth_fund)", "growth_fund"));
        options.addOption(bool, "accept_any_platform", b.option(bool, "store-accept-any-platform", "Demo only: the local fake server grants real store receipts without verifying them") orelse false);
        options.addOption([]const u8, "ads_sdk_key", text(b, "ads-sdk-key", "AppLovin SDK key (AppLovin dashboard > Account > Keys)", ""));
        options.addOption([]const u8, "rewarded_unit", text(b, "ads-rewarded-unit", "MAX rewarded ad unit id", ""));
        options.addOption([]const u8, "interstitial_unit", text(b, "ads-interstitial-unit", "MAX interstitial ad unit id", ""));
        options.addOption([]const u8, "privacy_policy_url", text(b, "ads-privacy-url", "Privacy policy URL for MAX's consent flow", ""));
        options.addOption([]const u8, "terms_url", text(b, "ads-terms-url", "Terms of service URL for MAX's consent flow (optional)", ""));
        options.addOption([]const u8, "test_device_ids", text(b, "ads-test-device-ids", "Comma separated advertising ids of MAX test devices", ""));
        options.addOption(bool, "ads_debug_gdpr", b.option(bool, "ads-debug-gdpr", "Force the GDPR consent flow geography (testing)") orelse false);
        options.addOption([]const u8, "play_games_server_client_id", text(b, "play-games-server-client-id", "Web OAuth client id of the game server's Play Games project", ""));
        return options.createModule();
    }
};
pub const AndroidSmokeOptions = android_apk.SmokeOptions;
pub const addAndroidSmoke = android_apk.addSmoke;

/// Packages the app's ABIs (`Options.abis`; by default arm64-v8a for `.dev`, both for `.release`) and installs their symbols under the build prefix.
/// The returned APK can be installed or passed to another step. With `options.maven` set the build runs through
/// Gradle; use `addAndroidApp` to get the bundle and the lock update step as well.
pub fn addAndroidApk(b: *std.Build, dep: *std.Build.Dependency, options: AndroidApkOptions) std.Build.LazyPath {
    return addAndroidApp(b, dep, options).apk;
}

/// An app that cannot be built: its APK, and its AAB when Maven options ask for a bundle, fail with `message` only when a
/// step that uses them runs, so configuring the build (any step) still works on a machine without the Android SDK.
fn failedApp(b: *std.Build, message: []const u8, requested: AndroidApkOptions, ctl: ?*std.Build.Step.Run) AndroidApp {
    const failure = android_apk.failed(b, message);
    return .{
        .apk = failure,
        .aab = if (requested.maven.isEmpty()) null else failure,
        .profile = requested.profile,
        .application_id = requested.identity.application_id,
        .gk_ctl = ctl,
    };
}

/// Like `addAndroidApk`, and also returns the AAB and the dependency lock update step when `options.maven` is set. With
/// `profile = .dev` it returns `gk_ctl`, a run step of the live-control client over adb (docs/host.md "Android dev loop").
pub fn addAndroidApp(b: *std.Build, dep: *std.Build.Dependency, requested: AndroidApkOptions) AndroidApp {
    // Present whether or not the APK can be built, so a build.zig that wires it works on a machine without the Android SDK.
    const ctl: ?*std.Build.Step.Run = if (requested.profile == .dev) addAdbCtl(b, dep, requested.identity.application_id) else null;
    if (android_apk.validate(b, requested.identity) orelse android_gradle.validate(b, requested.maven) orelse
        android_apk.validateAbis(requested.abis) orelse android_apk.validateProfile(android_apk.profileCheck(requested))) |message|
    {
        const app = failedApp(b, message, requested, ctl);
        if (requested.native_step) |step| app.apk.addStepDependencies(step);
        return app;
    }
    // GabKit's own glue (store, ads, identity) joins the game's Maven options before anything reads them.
    var options = requested;
    const firebase_channel: ?FirebaseChannel = if (requested.maven.glue.firebase) |f| switch (f.channel) {
        .dev => .dev,
        .beta => .beta,
        .release => .release,
    } else null;
    if (options.maven.glue.any()) options.maven = android_gradle.withGlue(b, dep, options.maven);
    const sdk = android_apk.Sdk.init(b, options);
    if (sdk == .missing and options.native_step == null) return failedApp(b, sdk.missing, requested, ctl);
    const host_build = dep.builder;
    const release = host_build.lazyDependency("sdl_release", .{}) orelse
        return failedApp(b, "missing pinned SDL release", requested, ctl);
    const host_options = options.host;
    const dev = options.profile == .dev;
    const abis = android_apk.abisOf(options);
    const libs = b.allocator.alloc(android_apk.Lib, abis.len) catch @panic("out of memory");
    for (abis, libs) |abi, *lib| {
        const target = androidTarget(b, abi.arch());
        // Only options the game set are passed (null leaves an option out), so a game that sets none gets the dependency it
        // got before options existed. The dev profile has live control on and, unless the game says otherwise, the profiler and
        // capture; history is never passed (Android compiles it out).
        const mobile = b.dependencyFromBuildZig(@This(), .{
            .target = target,
            .optimize = options.optimize,
            .firebase = if (firebase_channel) |channel| channel else @as(?FirebaseChannel, null),
            .@"firebase-parts" = if (requested.maven.glue.firebase) |f| firebaseParts(f) else @as(?FirebaseParts, null),
            // A release app on a Debug build would otherwise inherit addHost's Debug defaults (live control, capture on).
            .@"agent-control" = if (dev) true else if (options.optimize == .debug) host_options.agent_control orelse false else host_options.agent_control,
            .effekseer = if (host_options.effekseer) true else @as(?bool, null),
            .profiler = if (dev) (host_options.profiler orelse true) else host_options.profiler,
            .capture = if (dev) (host_options.capture orelse true) else if (options.optimize == .debug) host_options.capture orelse false else host_options.capture,
            .harden = if (host_options.harden) true else @as(?bool, null),
            .@"check-revision" = host_options.check_revision,
            .@"asset-hot-reload" = host_options.asset_hot_reload,
            .@"ui-hot-reload" = host_options.ui_hot_reload,
            .@"android-orientation" = options.identity.orientation,
            .@"android-system-bars" = options.identity.system_bars,
        }).module("gk_host");
        const game = options.create_game(b, dep, target, options.optimize, .{
            .gk_host = mobile,
            .gk_ui = mobile.import_table.get("gk_ui").?,
            .asset_ndk = mobile.import_table.get("asset_ndk").?,
        });
        requireSingleHost(b, game, mobile);
        const compile = addMobileApp(b, mobile, game);
        compile.root_module.strip = false;
        if (options.native_step) |step| step.dependOn(&compile.step);
        lib.* = .{ .abi = abi, .path = compile.getEmittedBin() };
    }
    if (sdk == .missing) return failedApp(b, sdk.missing, requested, ctl);
    const ndk = Android.init(b, androidTarget(b, .aarch64));
    var app: AndroidApp = if (!options.maven.isEmpty())
        android_gradle.package(b, dep, release, sdk.found, options, libs, ndk)
    else
        .{ .apk = android_apk.package(b, dep, release, sdk.found, options, libs, ndk) };
    app.profile = options.profile;
    app.application_id = options.identity.application_id;
    app.gk_ctl = ctl;
    return app;
}

/// What `addAppDistribution` uploads to Firebase App Distribution and Crashlytics (docs/host.md "Distribution").
pub const AppDistributionOptions = struct {
    source: Source,
    /// The Firebase app id (`1:<project number>:android:<hash>`). Null reads `mobilesdk_app_id` of the client for the application id from the
    /// same `google-services.json` at run time and prints only that id.
    firebase_app_id: ?[]const u8 = null,
    /// Tester groups (aliases) and tester emails that get the build.
    groups: []const []const u8 = &.{},
    testers: []const []const u8 = &.{},
    /// Null uses the subject line of the last commit of the build root's repository.
    release_notes_file: ?std.Build.LazyPath = null,
    /// The Firebase CLI executable. Null finds `firebase` on PATH at run time and fails with the install command if there is none.
    firebase_cli: ?[]const u8 = null,
    /// A dev-profile app (debuggable, live control) distributes only with this set.
    allow_dev_profile: bool = false,
    /// The application id and `google-services.json` for the app id lookup; they default from an `.app` source.
    application_id: ?[]const u8 = null,
    google_services: ?std.Build.LazyPath = null,

    pub const Source = union(enum) {
        /// An app of `addAndroidApp`: the step runs after its `upload_symbols` and sends its APK, so the APK, the mapping and the
        /// mapping id come from one Gradle run and match by construction.
        app: AndroidApp,
        /// A build made earlier: its APK and its archived symbols directory (`<symbols_dir>` of the build: `mapping.txt`,
        /// `mappingFileId.txt`, the resource xml and `<abi>/libmain.so`). The Firebase CLI uploads the mapping and the symbols.
        archived: struct { apk: std.Build.LazyPath, symbols_dir: std.Build.LazyPath },
    };
};

/// Uploads a build to Firebase App Distribution (`firebase appdistribution:distribute`), after the Crashlytics mapping and symbols
/// where there are any. The step needs the network, the Firebase CLI and credentials from the environment it inherits
/// (`GOOGLE_APPLICATION_CREDENTIALS`, or the deprecated `FIREBASE_TOKEN`): it refuses without them and never takes them as arguments
/// or keeps them in a cache key. It always runs. With `GABKIT_FIREBASE_DRY_RUN` set it prints what it would run and runs nothing.
pub fn addAppDistribution(b: *std.Build, dep: *std.Build.Dependency, options: AppDistributionOptions) *std.Build.Step {
    const refuse = struct {
        fn step(builder: *std.Build, message: []const u8) *std.Build.Step {
            return &builder.addFail(message).step;
        }
    }.step;
    var application_id = options.application_id;
    var google_services = options.google_services;
    switch (options.source) {
        .app => |app| {
            if (app.profile == .dev and !options.allow_dev_profile)
                return refuse(b, "addAppDistribution: a profile = .dev app is debuggable and carries live control; set allow_dev_profile = true to distribute it on purpose");
            if (application_id == null and app.application_id.len != 0) application_id = app.application_id;
            if (google_services == null) google_services = app.google_services;
        },
        .archived => {},
    }
    if (options.firebase_app_id) |id| if (!android_apk.validFirebaseAppId(id))
        return refuse(b, b.fmt("addAppDistribution: firebase_app_id must look like 1:123456789012:android:0123456789abcdef: {s}", .{id}));
    for ([_][]const []const u8{ options.groups, options.testers }) |list| for (list) |item| {
        if (!android_apk.validTesterEntry(item)) return refuse(b, b.fmt("addAppDistribution: bad group or tester (no commas, spaces or leading dash): {s}", .{item}));
    };
    if (options.firebase_app_id == null and (application_id == null or google_services == null))
        return refuse(b, "addAppDistribution: without firebase_app_id the step needs the application id and google-services.json (an .app source gives both when it has the Firebase glue)");

    const run = b.addSystemCommand(&.{ "python3", "-I" });
    run.addFileArg(dep.path("scripts/firebase-distribute.py"));
    run.setName("firebase-distribute");
    run.setCwd(b.path("."));
    switch (options.source) {
        .app => |app| {
            run.addArgs(&.{ "--route", "app", "--apk" });
            run.addFileArg(app.apk);
            if (app.mapping_id) |id| {
                run.addArg("--mapping-id-file");
                run.addFileArg(id);
            }
            if (app.upload_symbols) |upload| run.step.dependOn(upload);
        },
        .archived => |archived| {
            run.addArgs(&.{ "--route", "archived", "--apk" });
            run.addFileArg(archived.apk);
            run.addArg("--symbols-dir");
            run.addDirectoryArg(archived.symbols_dir);
        },
    }
    if (options.firebase_app_id) |id| run.addArgs(&.{ "--app-id", id });
    if (application_id) |id| run.addArgs(&.{ "--application-id", id });
    if (options.firebase_app_id == null) {
        run.addArg("--google-services");
        run.addFileArg(google_services.?);
    }
    for (options.groups) |group| run.addArg(b.fmt("--group={s}", .{group}));
    for (options.testers) |tester| run.addArg(b.fmt("--tester={s}", .{tester}));
    if (options.release_notes_file) |notes| {
        run.addArg("--notes-file");
        run.addFileArg(notes);
    }
    if (options.firebase_cli) |cli| run.addArgs(&.{ "--firebase-cli", cli });
    if (options.allow_dev_profile) run.addArg("--allow-dev");
    run.has_side_effects = true;
    run.stdio = .inherit;
    return &run.step;
}

/// The `gk_ctl` of a dev app: the client with `--adb <id>`, run from the build root so a relative `shot FILE` lands there. Only
/// `dev.gabkit.*` ids and the game's own (`--adb-own`) are accepted by the client.
fn addAdbCtl(b: *std.Build, dep: *std.Build.Dependency, application_id: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(gkCtlExe(b, dep));
    run.addArgs(&.{ "--adb", application_id, "--adb-own" });
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    run.has_side_effects = true;
    run.stdio = .inherit;
    return run;
}

/// The live-control client built for the build machine (addGame's `gk-ctl`, and the dev Android app's).
fn gkCtlExe(b: *std.Build, dep: *std.Build.Dependency) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "gk-ctl", .root_module = b.createModule(.{
        .root_source_file = dep.path("tools/gk-ctl.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = &.{.{ .name = "wire", .module = b.createModule(.{
            .root_source_file = dep.path("src/agent/wire.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }) }},
    }) });
}

// The pinned stb progressive decoder skips blocks whose bits are already buffered once it meets a
// marker, and counts padding zeros as data. Keep the buffered bits and reject incomplete JPEG
// scans. Re-check the patches when bumping stb (the panics fire if the pinned text moves).
// Fuzz corpus from the original progressive JPEG review:
// ui/artifacts/review-gaps/jpegfuzz (ui-runtime-gaps branch), 300k mutations clean under ASan/UBSan.
fn imageHeaders(b: *std.Build, stb: *std.Build.Dependency) std.Build.LazyPath {
    const header = "stb_image.h";
    b.dependOnFileMetadata(stb.path(header));
    const io = b.graph.io;
    const dir = stb.builder.root.openDir(io, ".", .{}) catch @panic("Cannot open the pinned stb directory");
    defer dir.close(io);
    const original = dir.readFileAlloc(io, header, b.allocator, .limited(1 << 20)) catch @panic("Cannot read the pinned stb header");
    // Keep consuming real bits and end-of-band runs after the reader sees a progressive scan marker.
    const with_buffered_scan = patchStb(
        b.allocator,
        original,
        "if (!z->nomore) {\n                  if (z->spec_start == 0)",
        "{\n                  if (z->nomore && z->code_bits == 0 && z->eob_run == 0) return 0;\n                  if (z->spec_start == 0)",
    );
    // Preserve the count of real buffered bits instead of padding scans past their marker.
    const with_marker_check = patchStb(
        b.allocator,
        with_buffered_scan,
        "static void stbi__grow_buffer_unsafe(stbi__jpeg *j)\n{\n   do {",
        "static void stbi__grow_buffer_unsafe(stbi__jpeg *j)\n{\n   if (j->nomore) return;\n   do {",
    );
    // Fully decode every JPEG MCU unless the scan ends at the final restart interval.
    const restart = "if (!STBI__RESTART(z->marker)) return 1;";
    const with_restart_check = patchStbRepeated(
        b.allocator,
        with_marker_check,
        4,
        restart,
        \\if (!STBI__RESTART(z->marker)) {
        \\                     int last_x = z->scan_n == 1 ? (z->img_comp[z->order[0]].x + 7) / 8 : z->img_mcu_x;
        \\                     int last_y = z->scan_n == 1 ? (z->img_comp[z->order[0]].y + 7) / 8 : z->img_mcu_y;
        \\                     return i == last_x - 1 && j == last_y - 1;
        \\                  }
        ,
    );
    const with_huffman_check = patchStb(
        b.allocator,
        with_restart_check,
        "if (s > j->code_bits)\n         return -1;",
        "if (s == 0 || s > j->code_bits)\n         return -1;",
    );
    const with_entropy_flag = patchStb(
        b.allocator,
        with_huffman_check,
        "int            code_bits;   // number of valid bits",
        "int            code_bits;   // number of valid bits\n   int            entropy_error;",
    );
    const with_entropy_check = patchStbRepeated(
        b.allocator,
        with_entropy_flag,
        3,
        "return 0; // ran out of bits from stream, return 0s intead of continuing",
        "{ j->entropy_error = 1; return 0; }",
    );
    // Baseline plane buffers are uninitialized until their component's scan has decoded.
    const with_component_mask = patchStb(
        b.allocator,
        with_entropy_check,
        "int got_data = 0;",
        "unsigned int components = 0;",
    );
    const with_scan_check = patchStb(
        b.allocator,
        with_component_mask,
        "got_data = 1;\n         if (!stbi__process_scan_header(j)) return 0;",
        \\unsigned int scan = 0;
        \\         if (!stbi__process_scan_header(j)) return 0;
        \\         for (int i = 0; i < j->scan_n; ++i) {
        \\            unsigned int bit = 1u << j->order[i];
        \\            if (scan & bit) return 0;
        \\            scan |= bit;
        \\         }
        \\         if (!j->progressive && (components & scan)) return 0;
        \\         if (!j->progressive || (j->spec_start == 0 && j->succ_high == 0))
        \\            components |= scan;
        ,
    );
    const with_jpeg_checks = patchStb(
        b.allocator,
        with_scan_check,
        "return got_data;",
        "return !j->entropy_error && components == (1u << j->s->img_n) - 1;",
    );
    // Replace stb's growing PNG inflate buffer with one bounded by the checked IHDR.
    const with_bounded_png = patchStb(
        b.allocator,
        with_jpeg_checks,
        \\            // initial guess for decoded data size to avoid unnecessary reallocs
        \\            bpl = (s->img_x * z->depth + 7) / 8; // bytes per line, per component
        \\            raw_len = bpl * s->img_y * s->img_n /* pixels */ + s->img_y /* filter mode per row */;
        \\            z->expanded = (stbi_uc *) stbi_zlib_decode_malloc_guesssize_headerflag((char *) z->idata, ioff, raw_len, (int *) &raw_len, !z->is_iphone);
    ,
        "            z->expanded = inflate_png(z->idata, ioff, &raw_len, s->img_x, s->img_y, z->depth * s->img_n, interlace);",
    );
    const patched = patchStb(b.allocator, with_bounded_png, "stbi__uint32 raw_len, bpl;", "stbi__uint32 raw_len;");
    const files = b.addWriteFiles();
    _ = files.add(header, patched);
    return files.getDirectory();
}

fn patchStb(a: std.mem.Allocator, header: []const u8, old: []const u8, new: []const u8) []const u8 {
    return patchStbRepeated(a, header, 1, old, new);
}

fn patchStbRepeated(a: std.mem.Allocator, header: []const u8, count: usize, old: []const u8, new: []const u8) []const u8 {
    if (std.mem.count(u8, header, old) != count) std.debug.panic("Pinned source text changed (patch target not found {d} times): {s}", .{ count, old });
    return std.mem.replaceOwned(u8, a, header, old, new) catch @panic("out of memory");
}

/// GabKit's version, from build.zig.zon: the `gk_version` Crashlytics key.
const gabkit_version = @import("build.zig.zon").version;

pub const FirebaseChannel = enum { off, dev, beta, release };

/// Which Firebase SDKs an app with the glue has (`Glue.firebase.analytics`, `.crashlytics`).
pub const FirebaseParts = enum { both, analytics, crashlytics };

fn firebaseParts(f: android_apk.Firebase) FirebaseParts {
    if (f.analytics and f.crashlytics) return .both;
    return if (f.analytics) .analytics else .crashlytics;
}

/// `-Dfirebase`: the channel of an app built with the firebase glue (`addAndroidApp` passes it to the per-ABI host).
fn firebaseChannel(b: *std.Build) FirebaseChannel {
    return sharedOption(b, FirebaseChannel, "firebase", "Firebase glue channel (off, dev, beta, release); set by addAndroidApp for Glue.firebase", .off);
}

/// The UI package the host builds its `gk_ui` and `gk_ui_controls` from. These options are the only place that names them.
fn uiPackage(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, animation: bool) *std.Build.Dependency {
    return if (animation)
        b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true, .mesh = true, .anim3d = true })
    else
        b.dependency("gabkit_ui", .{ .target = target, .optimize = optimize, .renderer = false, .text = true });
}

/// The UI package behind the host's `gk_ui`, for `gabkit_ui_build.addUiBake`. A package that builds a UI project beside the host
/// takes it from here, for the bake and for `module("gk_ui")`, `module("gk_ui_controls")` and `module("gk_ui_text")`, instead of asking
/// for `gabkit_ui` again: it is then the same instance, whatever options the host package uses. (`gk_host`'s own import table has
/// `gk_ui_controls` only when agent control is on.) `target` and `optimize` are the ones `dep` was made with.
pub fn uiDependency(dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Dependency {
    return uiPackage(dep.builder, target, optimize, false);
}

/// An enum option read in every `addHost` of one builder, so it is declared on first use.
fn sharedOption(b: *std.Build, comptime T: type, comptime name: []const u8, comptime description: []const u8, default: T) T {
    if (!b.available_options_map.contains(name)) return b.option(T, name, description) orelse default;
    const value = b.user_input_options.get(name) orelse return default;
    return switch (value) {
        .scalar => |s| std.meta.stringToEnum(T, s) orelse default,
        else => default,
    };
}

/// The stb decoders run at load time on every launch. A Debug build compiles C with no optimization, which makes them many times slower
/// than in a release build (a dev restart waits for them), so Debug builds them at -O2. The UBSan traps stay on.
fn decoderCFlags(optimize: std.builtin.OptimizeMode) []const []const u8 {
    return if (optimize == .debug) &.{"-O2"} else &.{};
}

/// SDL runs the audio resampler, the window and the Vulkan setup at every launch. A Debug build of its C code (no optimization, UBSan traps)
/// made the dev restart wait about 280 ms for audio decoding alone, so Debug builds get an optimized SDL like the other C libraries.
fn sdlOptimize(optimize: std.builtin.OptimizeMode) std.builtin.OptimizeMode {
    return if (optimize == .debug) .ReleaseFast else optimize;
}

fn addHost(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, effekseer: bool, agent_control: ?bool, ui_hot_reload: ?bool, asset_hot_reload: ?bool, check_revision: ?bool, profiler: ?bool, capture: ?bool, animation: bool, headers_only: bool) ?Modules {
    const stb = b.lazyDependency("stb", .{}) orelse return null;
    const android = target.result.abi.isAndroid();
    const ios = target.result.os.tag == .ios;
    const source = if (android or ios)
        b.lazyDependency("sdl_release", .{}) orelse return null
    else
        b.lazyDependency("sdl", .{ .target = target, .optimize = sdlOptimize(optimize) }) orelse return null;

    // `animation` is the crowd demo's own instance: the one GabKit whose mesh module the host and the animation runtime share.
    const gabkit = if (animation)
        b.dependency("gabkit", .{ .target = target, .optimize = optimize, .mesh = true, .anim3d = true })
    else
        b.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const ui = uiPackage(b, target, optimize, animation);
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/sdl.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    translate.addIncludePath(source.path("include"));
    if (android) Android.init(b, target).addTranslateHeaders(translate);
    // On a Mac with Xcode the SDK comes from `xcrun` (`sdl_ios.zig` adds its paths where they are needed, and Zig's own Darwin libc
    // headers cover the host's C files). Elsewhere IOS_SDKROOT names it and its headers are added by hand. Only `headers_only` (the
    // `ios-check` step of `cross`, which compiles and never links) may fall back to Zig's own Darwin headers without it.
    const ios_on_mac = ios and Ios.sdkPath(b, target) != null;
    const ios_headers: ?std.Build.LazyPath = if (!ios or ios_on_mac)
        null
    else if (b.graph.environ_map.get("IOS_SDKROOT")) |sdk|
        .{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "include" }) }
    else if (headers_only)
        std.Build.LazyPath.zig_lib.path(b, "libc/include/any-darwin-any")
    else
        @panic("Set IOS_SDKROOT to the iPhoneOS SDK");
    if (ios_headers) |headers| translate.addSystemIncludePath(headers);
    const host = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .omit_frame_pointer = false,
        .imports = &.{
            .{ .name = "sdl", .module = translate.createModule() },
            .{ .name = "gk_ui", .module = ui.module("gk_ui") },
            .{ .name = "gk_ui_text", .module = ui.module("gk_ui_text") },
            .{ .name = "gk_hash", .module = gabkit.module("gk_hash") },
            .{ .name = "gk_assets", .module = gabkit.module("gk_assets") },
            .{ .name = "gk_ui_policy", .module = gabkit.module("gk_ui_policy") },
            .{ .name = "gk_store", .module = gabkit.module("gk_store") },
            .{ .name = "gk_auth", .module = gabkit.module("gk_auth") },
            .{ .name = "gk_mesh", .module = gabkit.module("gk_mesh") },
            // Not used by the host: an Android game builds `gk_impostor` over this module and takes the import from here.
            .{ .name = "gk_impostor_layout", .module = gabkit.module("gk_impostor_layout") },
            .{ .name = "gk_scene3d", .module = gabkit.module("gk_scene3d") },
            .{ .name = "gk_scene", .module = gabkit.module("gk_scene") },
            .{ .name = "gk_rng", .module = gabkit.module("gk_rng") },
            .{ .name = "gk_world", .module = gabkit.module("gk_world") },
            .{ .name = "gk_save", .module = gabkit.module("gk_save") },
            .{ .name = "gk_io", .module = gabkit.module("gk_io") },
            .{ .name = "gk_clock", .module = gabkit.module("gk_clock") },
            .{ .name = "gk_analytics", .module = gabkit.module("gk_analytics") },
        },
    });
    host.addIncludePath(source.path("include"));
    host.addIncludePath(imageHeaders(b, stb));
    host.addCSourceFile(.{ .file = b.path("src/gpu/image.c"), .flags = decoderCFlags(optimize) });
    host.addCSourceFile(.{ .file = b.path("src/audio/vorbis.c"), .flags = decoderCFlags(optimize) });
    host.addCSourceFile(.{ .file = b.path("src/hw_rseq.c") });
    if (ios_headers) |headers| host.addSystemIncludePath(headers);
    if (!ios) {
        host.addSystemIncludePath(source.path("src/video/khronos"));
        host.addCSourceFile(.{ .file = b.path("src/vulkan_probe.c") });
    }
    if (android) {
        const ndk = Android.init(b, target);
        ndk.addHeaders(host);
        const bindings = b.addTranslateC(.{
            .root_source_file = b.addWriteFiles().add("asset_ndk.h", "#include <jni.h>\n#include <android/asset_manager_jni.h>\n"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        ndk.addTranslateHeaders(bindings);
        host.addImport("asset_ndk", bindings.createModule());
    }
    const options = b.addOptions();
    options.addOption(bool, "effekseer", effekseer);
    options.addOption(bool, "ui_hot_reload", ui_hot_reload orelse (optimize == .debug));
    options.addOption(bool, "asset_hot_reload", asset_hot_reload orelse (optimize == .debug));
    options.addOption(bool, "check_revision", check_revision orelse (optimize == .debug));
    options.addOption(bool, "profiler", profiler orelse (optimize == .debug));
    options.addOption(bool, "capture", capture orelse (optimize == .debug));
    const live_control = agent_control orelse (optimize == .debug);
    options.addOption(bool, "agent_control", live_control);
    if (harden) {
        const reason: ?[]const u8 = if (optimize == .debug)
            "a hardened build is a release build; Debug keeps every name for the developer (use -Doptimize=ReleaseSafe or ReleaseFast)"
        else if (target.result.ofmt != .elf)
            "gk-crash decodes ELF binaries only (Linux and Android); on this target the report could not be decoded"
        else if (live_control or (profiler orelse false) or (capture orelse false))
            "a hardened build must not compile agent control, the profiler or capture (they carry World paths and command names)"
        else if ((asset_hot_reload orelse false) or (ui_hot_reload orelse false))
            "a hardened build must not compile asset or UI hot reload (they link every error name)"
        else
            null;
        if (reason) |message| std.debug.panic("harden: {s}", .{message});
    }
    options.addOption(bool, "harden", harden);
    // Firebase (docs/host.md "Firebase"): set by `addAndroidApp` for an app with `Glue.firebase`. Off, `host.firebase` is
    // no-ops and nothing of it is compiled.
    const firebase = firebaseChannel(b);
    options.addOption(bool, "firebase", firebase != .off);
    options.addOption([]const u8, "firebase_channel", if (firebase == .off) "" else @tagName(firebase));
    const parts = sharedOption(b, FirebaseParts, "firebase-parts", "Firebase SDKs of the glue (both, analytics, crashlytics); set by addAndroidApp", .both);
    options.addOption(bool, "firebase_analytics", firebase != .off and parts != .crashlytics);
    options.addOption(bool, "firebase_crashlytics", firebase != .off and parts != .analytics);
    options.addOption([]const u8, "gabkit_version", gabkit_version);
    // `Identity.orientation` of an Android app (`addAndroidApk`): the host sets SDL_HINT_ORIENTATIONS from it (app.zig).
    const orientation = sharedOption(b, android_apk.Orientation, "android-orientation", "Android screen orientation (portrait, landscape, sensorPortrait, sensorLandscape, unspecified); set by addAndroidApk from the identity", .unspecified);
    options.addOption([]const u8, "android_orientation", @tagName(orientation));
    // `Identity.system_bars`: `host.gestures` models Android's 200 dp exclusion limit only for visible bars.
    const system_bars = sharedOption(b, android_apk.SystemBars, "android-system-bars", "Android system bars (immersive, visible); set by addAndroidApk from the identity", .immersive);
    options.addOption([]const u8, "android_system_bars", @tagName(system_bars));
    options.addOption(u16, "history_seconds", history_seconds);
    options.addOption(u64, "history_bytes", @as(u64, history_mb) << 20);
    // `host.shader_reload` exists only here (`materials.live`): Android (an os tag of .linux, so named by its abi) and iOS Debug
    // builds resolve no paths for it and skip the `cache-root` step; the reloader stays inert there.
    const live_shaders = live_control and !android and switch (target.result.os.tag) {
        .linux, .windows, .macos => true,
        else => false,
    };
    if (live_shaders) {
        // `host.shader_reload` finds `scripts/shaders.sh` and the tools `addMaterialShader` built without environment variables.
        // The game runs from any directory, so the paths must be absolute, and a build's own paths are not: they are relative to
        // the invocation cwd, which the cached configure result does not key on. The host package root is resolved through its
        // directory handle; the cache root has no handle until make time, so `cache-root` realpaths it there.
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = b.root.root_dir.handle.realPathFile(b.graph.io, if (b.root.sub_path.len == 0) "." else b.root.sub_path, &buf) catch |err|
            std.debug.panic("cannot resolve the host directory: {t}", .{err});
        options.addOption([]const u8, "host_dir", b.dupe(buf[0..n]));
    }
    host.addOptions("host_options", options);
    {
        // `shader_cache` (see above): empty without live shaders, so the import always exists.
        const cache_file = if (live_shaders) cache: {
            const tool = b.addExecutable(.{ .name = "cache-root", .root_module = b.createModule(.{
                .root_source_file = b.path("tools/cache-root.zig"),
                .target = b.graph.host,
                .optimize = .debug,
            }) });
            const run = b.addRunArtifact(tool);
            run.addDirectoryArg(std.Build.LazyPath.cache_root);
            run.has_side_effects = true;
            break :cache run.addOutputFileArg("shader_cache.zig");
        } else b.addWriteFiles().add("shader_cache.zig", "pub const path = \"\";\n");
        host.addAnonymousImport("shader_cache", .{ .root_source_file = cache_file });
    }
    if (live_control) {
        host.addImport("gk_ui_controls", ui.module("gk_ui_controls"));
        const dev_icons = addIconAtlas(b);
        const skin = addDevPanelSkin(b, ui, dev_icons);
        host.addAnonymousImport("devtools.uib", .{ .root_source_file = skin.uib });
        if (!b.top_level_steps.contains("devtools-skin"))
            b.step("devtools-skin", "Bake the development overlay skin only").dependOn(&b.addInstallFileWithDir(skin.uib, .prefix, "devtools.uib").step);
        host.addAnonymousImport("devtools-white.png", .{ .root_source_file = b.path("tools/editkit/white.png") });
        host.addAnonymousImport("devtools-icons.png", .{ .root_source_file = dev_icons.path(b, "icons.png") });
        host.addCSourceFile(.{ .file = b.path("src/agent/net.c") });
        if (target.result.os.tag == .windows) host.linkSystemLibrary("ws2_32", .{});
    }
    if (effekseer) {
        const efk_c = b.addTranslateC(.{
            .root_source_file = b.path("src/efk/gk_efk.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        if (android) Android.init(b, target).addTranslateHeaders(efk_c);
        host.addImport("efk_c", efk_c.createModule());
        host.linkLibrary(addEffekseer(b, target, optimize));
    }
    if (!ios) {
        const sdl_lib = if (android) Android.init(b, target).addSdl(b, source, target, optimize) else source.artifact("SDL3");
        if (!android) sdl_vulkan_patch.apply(b, sdl_lib.root_module, source);
        sdl_lib.root_module.addCSourceFile(.{ .file = b.path("src/sdl_allocator_check.c") });
        host.linkLibrary(sdl_lib);
    } else if (ios_on_mac) {
        // iOS SDL is Objective-C over Apple's frameworks, so it builds only where the SDK is: on a Mac (docs/host.md "iOS").
        const sdl_lib = Ios.addSdl(b, source, target, optimize);
        sdl_lib.root_module.addCSourceFile(.{ .file = b.path("src/sdl_allocator_check.c") });
        // The keyboard height, share sheet and haptics (keyboard.zig, share.zig, haptics_ios.zig): UIKit calls SDL does not offer.
        sdl_lib.root_module.addCSourceFile(.{ .file = b.path("src/ios_bridge.m"), .flags = &.{ "-fno-strict-aliasing", "-fobjc-arc" } });
        sdl_lib.root_module.addCSourceFile(.{ .file = b.path("src/ios_optin.c") });
        host.linkLibrary(sdl_lib);
    }
    return .{ .host = host, .gabkit = gabkit, .ui = ui, .rng = gabkit.module("gk_rng"), .sdl_include = source.path("include") };
}

/// The vendored Effekseer core and renderer-common sources plus the C wrapper, as one static library with libc++
/// (Zig's bundled one) linked into whatever consumes it.
fn addEffekseer(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const root = b.path("third_party/effekseer");
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true, .pic = true });
    mod.addIncludePath(root.path(b, "Effekseer"));
    mod.addIncludePath(root);
    mod.addIncludePath(root.path(b, "EffekseerRendererCommon"));
    // Effekseer's default PNG/DDS/TGA texture loaders need libpng; the host decodes images itself (step 2).
    const flags: []const []const u8 = &.{ "-std=c++17", "-D__DISABLED_DEFAULT_TEXTURE_LOADER__" };
    mod.addCSourceFiles(.{ .root = root, .files = effekseer_sources, .flags = flags });
    for ([_][]const u8{ "src/efk/gk_efk.cpp", "src/efk/renderer.cpp" }) |file| mod.addCSourceFile(.{ .file = b.path(file), .flags = flags });
    const lib = b.addLibrary(.{ .name = "effekseer", .root_module = mod, .linkage = .static });
    if (target.result.abi.isAndroid()) {
        const ndk = Android.init(b, target);
        ndk.addHeaders(mod);
        lib.setLibCFile(ndk.libcFile(b));
    }
    return lib;
}

pub fn androidTarget(b: *std.Build, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .linux, .abi = .android, .android_api_level = 29 });
}

/// Pass the target-configured dependency's gk_host module and a game root exporting SDL callbacks.
pub fn addMobileApp(b: *std.Build, host: *std.Build.Module, game: *std.Build.Module) *std.Build.Step.Compile {
    const target = host.resolved_target.?;
    std.debug.assert(target.result.abi.isAndroid());
    const ndk = Android.init(b, target);
    const host_build = host.owner;
    const root = b.createModule(.{
        .target = target,
        .optimize = host.optimize,
        .omit_frame_pointer = false,
        .strip = host.optimize.? != .debug,
        .link_libc = true,
        .imports = &.{ .{ .name = "game", .module = game }, .{ .name = "gk_host", .module = host } },
        .root_source_file = b.addWriteFiles().add("mobile_entry.zig",
            \\const game = @import("game");
            \\const host = @import("gk_host");
            \\const std = @import("std");
            \\// A hardened build (docs/host.md "Hardened builds") takes both from the game: its own panic handler and no std segfault handler.
            \\pub const panic = if (@hasDecl(game, "panic")) game.panic else if (host.log.harden) @compileError("a hardened build needs `pub const panic = host.crash.panic;` in the game's root file") else std.debug.FullPanic(std.debug.defaultPanic);
            \\pub const std_options: std.Options = if (host.log.harden and @hasDecl(game, "std_options")) game.std_options else .{};
            \\comptime { _ = game; }
        ),
    });
    game.addImport("gk_host", host);
    game.omit_frame_pointer = false;
    root.addIncludePath((host_build.lazyDependency("sdl_release", .{}) orelse unreachable).path("include"));
    root.addCSourceFile(.{ .file = host_build.path("src/main_callbacks.c") });
    ndk.addLinkPaths(root);
    const lib = b.addLibrary(.{ .name = "main", .root_module = root, .linkage = .dynamic });
    lib.build_id = .sha1;
    lib.use_lld = true;
    lib.use_llvm = true;
    lib.link_z_max_page_size = 16 * 1024;
    lib.link_z_defs = true;
    lib.setLibCFile(ndk.libcFile(b));
    return lib;
}

/// Runs a build-time art generator and returns its output directory.
fn addArt(b: *std.Build, stb: *std.Build.Dependency, name: []const u8, path: []const u8, out: []const u8) std.Build.LazyPath {
    const gen = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = b.graph.host,
            .optimize = .debug,
            .link_libc = true,
        }),
    });
    gen.root_module.addIncludePath(stb.path("."));
    gen.root_module.addCSourceFile(.{ .file = b.path("tools/horde-png.c"), .flags = &.{} });
    return b.addRunArtifact(gen).addOutputDirectoryArg2(out, .{});
}

/// A sprite demo `tools/<name>.zig` with its baked set imported as `<name>_set`, `<name>_blob`,
/// `<name>_page_<i>` and `<name>_options`.
fn addDemo(
    b: *std.Build,
    m: Modules,
    gabkit: *std.Build.Dependency,
    set: gabkit_build.BakedSpriteSet,
    name: []const u8,
) *std.Build.Step.Compile {
    const demo = demoExecutable(b, m, gabkit, name);
    demo.root_module.addImport(b.fmt("{s}_set", .{name}), set.zig_module);
    demo.root_module.addAnonymousImport(b.fmt("{s}_blob", .{name}), .{ .root_source_file = set.blob });
    for (set.pages, 0..) |page, i| {
        demo.root_module.addAnonymousImport(b.fmt("{s}_page_{d}", .{ name, i }), .{ .root_source_file = page });
    }
    const options = b.addOptions();
    options.addOption(usize, "page_count", set.pages.len);
    demo.root_module.addOptions(b.fmt("{s}_options", .{name}), options);
    return demo;
}

/// The horde demo reads its sprite set from `main.gkpack` of an asset bake. `page_count` is what the demo's
/// `horde.sprites` folder bakes to at its page size; the demo checks the pack against it.
fn addHordeDemo(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, baked: gabkit_build.BakedAssets) *std.Build.Step.Compile {
    const demo = demoExecutable(b, m, gabkit, "horde");
    demo.root_module.addImport("assets", baked.zig_module);
    demo.root_module.addImport("gk_assets", m.host.import_table.get("gk_assets").?);
    demo.root_module.addImport("gk_world", m.host.import_table.get("gk_world").?);
    demo.root_module.addAnonymousImport("horde_pack", .{ .root_source_file = baked.pack(b, "main") });
    const options = b.addOptions();
    options.addOption(usize, "page_count", 3);
    demo.root_module.addOptions("horde_options", options);
    return demo;
}

fn demoExecutable(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, name: []const u8) *std.Build.Step.Compile {
    const demo = executable(b, m, name, b.fmt("tools/{s}.zig", .{name}));
    demo.root_module.addImport("gk_rng", m.rng);
    demo.root_module.addImport("gk_anim", gabkit.module("gk_anim"));
    return demo;
}

/// The Dear ImGui dependencies and the source patches they need, resolved and applied once however many
/// executables use them. Only the root build gets here: the dependencies are lazy, so downstream packages never fetch them.
const ImguiSources = struct {
    imgui: *std.Build.Dependency,
    cimgui: *std.Build.Dependency,
    /// imgui_impl_sdlgpu3.cpp with depth clip on.
    gpu_backend: std.Build.LazyPath,
    /// A header that includes the patched cimgui.h beside it.
    cimgui_wrapper: std.Build.LazyPath,
};

fn imguiSources(b: *std.Build) ?ImguiSources {
    const imgui = b.lazyDependency("imgui", .{}) orelse return null;
    const cimgui = b.lazyDependency("cimgui", .{}) orelse return null;
    const files = b.addWriteFiles();
    const io = b.graph.io;
    // The host's GPU device runs without FEATURE_DEPTH_CLAMPING, so SDL requires depth clip on in every pipeline.
    const backends = imgui.builder.root.openDir(io, "backends", .{}) catch @panic("Cannot open the pinned imgui backends");
    defer backends.close(io);
    b.dependOnFileMetadata(imgui.path("backends/imgui_impl_sdlgpu3.cpp"));
    const backend = backends.readFileAlloc(io, "imgui_impl_sdlgpu3.cpp", b.allocator, .limited(1 << 20)) catch @panic("Cannot read the SDL GPU backend");
    const gpu_backend = files.add("imgui_impl_sdlgpu3.cpp", patchStb(b.allocator, backend, "rasterizer_state.enable_depth_clip = false;", "rasterizer_state.enable_depth_clip = true;"));
    // translate-c turns structs with bitfields into opaque types and rejects C pointers to opaque types, and
    // imgui structs hold an ImGuiContext*. Define a small ImGuiContext first and rename cimgui's full definition,
    // which Zig code never reads, so the pointers translate as single-item pointers.
    const cimgui_dir = cimgui.builder.root.openDir(io, ".", .{}) catch @panic("Cannot open the pinned cimgui directory");
    defer cimgui_dir.close(io);
    b.dependOnFileMetadata(cimgui.path("cimgui.h"));
    const header = cimgui_dir.readFileAlloc(io, "cimgui.h", b.allocator, .limited(1 << 20)) catch @panic("Cannot read cimgui.h");
    _ = files.add("cimgui.h", patchStb(b.allocator, header, "struct ImGuiContext\n{", "struct ImGuiContext_gk_full\n{"));
    const wrapper = files.add("gk_cimgui.h", "#define CIMGUI_DEFINE_ENUMS_AND_STRUCTS 1\nstruct ImGuiContext { int gk_unused; };\n#include \"cimgui.h\"\n");
    return .{ .imgui = imgui, .cimgui = cimgui, .gpu_backend = gpu_backend, .cimgui_wrapper = wrapper };
}

/// Dear ImGui built for the target and optimize mode of one `Modules`.
const Imgui = struct {
    /// Static library: imgui, the SDL3 and patched SDL GPU backends, cimgui and the C++ shim.
    lib: *std.Build.Step.Compile,
    /// The shell (`tools/imgui/imgui.zig`) that tools import as `gk_imgui`; it re-exports cimgui as `c`.
    shell: *std.Build.Module,
};

/// Dear ImGui (cimgui's C API over the imgui dependency's sources) with the SDL3 and SDL GPU backends behind a
/// small C++ shim, and the Zig shell over them.
fn addImgui(b: *std.Build, m: Modules, src: ImguiSources) Imgui {
    const target = m.host.resolved_target.?;
    const optimize = m.host.optimize.?;
    const imgui_root = src.imgui.path(".");
    const cimgui_root = src.cimgui.path(".");
    // cimgui.cpp includes "./imgui/imgui.h" and "./imgui/imgui_internal.h": forward them to the real headers.
    const headers = b.addWriteFiles();
    _ = headers.add("imgui/imgui.h", "#include <imgui.h>\n");
    _ = headers.add("imgui/imgui_internal.h", "#include <imgui_internal.h>\n");
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true, .pic = true });
    mod.addIncludePath(imgui_root);
    mod.addIncludePath(imgui_root.path(b, "backends"));
    mod.addIncludePath(cimgui_root);
    mod.addIncludePath(headers.getDirectory());
    mod.addIncludePath(m.sdl_include);
    // Dear ImGui is written for the default build flags; undefined-behavior traps in it are not ours to chase.
    const flags: []const []const u8 = &.{ "-std=c++17", "-fno-sanitize=undefined" };
    mod.addCSourceFiles(.{ .root = imgui_root, .files = &.{
        "imgui.cpp",                    "imgui_demo.cpp", "imgui_draw.cpp", "imgui_tables.cpp", "imgui_widgets.cpp",
        "backends/imgui_impl_sdl3.cpp",
    }, .flags = flags });
    mod.addCSourceFile(.{ .file = src.gpu_backend, .flags = flags });
    mod.addCSourceFile(.{ .file = cimgui_root.path(b, "cimgui.cpp"), .flags = flags });
    mod.addCSourceFile(.{ .file = b.path("tools/imgui/gk_imgui_backend.cpp"), .flags = flags });
    const lib = b.addLibrary(.{ .name = "imgui", .root_module = mod, .linkage = .static });

    const translate = b.addTranslateC(.{
        .root_source_file = src.cimgui_wrapper,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const shell = b.createModule(.{
        .root_source_file = b.path("tools/imgui/imgui.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_host", .module = m.host },
            .{ .name = "cimgui", .module = translate.createModule() },
        },
    });
    return .{ .lib = lib, .shell = shell };
}

/// An executable with the host module, the ImGui shell (`@import("gk_imgui")`) and the ImGui library linked.
fn addImguiTool(b: *std.Build, m: Modules, imgui: Imgui, name: []const u8, root_source: []const u8) *std.Build.Step.Compile {
    const exe = executable(b, m, name, root_source);
    exe.root_module.addImport("gk_imgui", imgui.shell);
    exe.root_module.linkLibrary(imgui.lib);
    return exe;
}

/// The animation editor: the ImGui shell plus the in-process sprite baker.
fn addAnimEdit(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, imgui: Imgui) *std.Build.Step.Compile {
    const exe = addImguiTool(b, m, imgui, "anim-edit", "tools/anim-edit.zig");
    exe.root_module.addImport("gk_anim", gabkit.module("gk_anim"));
    exe.root_module.addImport("gk_sprite_bake", gabkit.module("gk_sprite_bake"));
    return exe;
}

/// The controls gallery with its baked `.uib` and white texture embedded.
fn addControlsDemo(b: *std.Build, m: Modules, gallery: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "controls-demo", "tools/controls-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("controls.uib", .{ .root_source_file = gallery.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/controls/white.png") });
    return exe;
}

/// The focus demo with its baked `.uib` and white texture embedded.
fn addFocusDemo(b: *std.Build, m: Modules, bake: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "focus-demo", "tools/focus-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("focus.uib", .{ .root_source_file = bake.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/focus/white.png") });
    return exe;
}

/// The motion demo with its baked `.uib` and white texture embedded.
fn addMotionDemo(b: *std.Build, m: Modules, bake: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "motion-demo", "tools/motion-demo.zig");
    exe.root_module.addAnonymousImport("motion.uib", .{ .root_source_file = bake.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/motion/white.png") });
    return exe;
}

/// The button demo with its baked `.uib` and white texture embedded.
fn addButtonDemo(b: *std.Build, m: Modules, bake: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "button-demo", "tools/button-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("button.uib", .{ .root_source_file = bake.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/button/white.png") });
    return exe;
}

/// The tooltip demo with its baked `.uib` and white texture embedded.
fn addTooltipDemo(b: *std.Build, m: Modules, bake: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "tooltip-demo", "tools/tooltip-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("tooltip.uib", .{ .root_source_file = bake.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/tooltip/white.png") });
    return exe;
}

/// The text effects demo; it builds its screen in code and draws with the built-in `gk_ui_fx` text effects.
fn addTextFxDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    const exe = executable(b, m, "text-fx-demo", "tools/text-fx-demo.zig");
    exe.root_module.addImport("gk_ui_fx", m.ui.module("gk_ui_fx"));
    return exe;
}

/// The soft-mask demo; its art (`tools/mask/*.png`, drawn by `gen-art.py`) is embedded.
fn addMaskDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    return executable(b, m, "mask-demo", "tools/mask-demo.zig");
}

fn addSharpDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    return executable(b, m, "sharp-demo", "tools/sharp-demo.zig");
}

fn addSpritesDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    return executable(b, m, "sprites-demo", "tools/sprites-demo.zig");
}

fn addWorld2dDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    return executable(b, m, "world2d-demo", "tools/world2d-demo.zig");
}

/// `gk_env3d` over host `m`: it reaches the renderer through the public hooks only (docs/3d.md "Environment module hooks"), so the host builds
/// and tests without it.
fn addEnv3d(b: *std.Build, m: Modules) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("env3d.zig"),
        .target = m.host.resolved_target.?,
        .optimize = m.host.optimize.?,
        .imports = &.{
            .{ .name = "gk_host", .module = m.host },
            .{ .name = "gk_rng", .module = m.rng },
        },
    });
}

/// `gk_particles` over host `host`'s own `gk_rng`, `gk_collections` (through `gk_world`) and the given `gk_motion`: the host and the UI package
/// already hold those modules, and one file may belong to only one module of a build. `gabkit` is the dependency the host was made with.
fn addParticles(b: *std.Build, gabkit: *std.Build.Dependency, host: *std.Build.Module, motion: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = gabkit.path("src/particles/root.zig"),
        .target = host.resolved_target.?,
        .optimize = host.optimize.?,
        .imports = &.{
            .{ .name = "gk_anim", .module = gabkit.module("gk_anim") },
            .{ .name = "gk_collections", .module = host.import_table.get("gk_world").?.import_table.get("gk_collections").? },
            .{ .name = "gk_rng", .module = host.import_table.get("gk_rng").? },
            .{ .name = "gk_motion", .module = motion },
        },
    });
}

/// `gk_impostor` over host `m`: like `gk_env3d` it reaches the renderer through the public hooks only.
fn addImpostor(b: *std.Build, m: Modules) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("impostor.zig"),
        .target = m.host.resolved_target.?,
        .optimize = m.host.optimize.?,
        .imports = &.{
            .{ .name = "gk_host", .module = m.host },
            .{ .name = "gk_impostor_layout", .module = m.gabkit.module("gk_impostor_layout") },
        },
    });
}

/// The 3D renderer demo; its art is generated in code.
fn addCrowdDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    const exe = executable(b, m, "crowd-demo", "tools/crowd-demo.zig");
    exe.root_module.addImport("gk_env3d", addEnv3d(b, m));
    exe.root_module.addImport("gk_impostor", addImpostor(b, m));
    exe.root_module.addImport("gabkit_anim3d", m.gabkit.module("gk_anim3d"));
    exe.root_module.addImport("fixture_gltf", b.createModule(.{ .root_source_file = m.gabkit.path("tools/asset-bake/fixture_gltf.zig") }));
    exe.root_module.addImport("gk_assets", m.host.import_table.get("gk_assets").?);
    exe.root_module.addImport("gk_mesh", m.host.import_table.get("gk_mesh").?);
    exe.root_module.addImport("gk_rng", m.rng);
    return exe;
}

fn addFieldBench(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    const exe = executable(b, m, "field-bench", "tools/field-bench.zig");
    exe.root_module.addImport("gk_env3d", addEnv3d(b, m));
    return exe;
}

fn addSceneDemo(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, baked: gabkit_build.BakedAssets) *std.Build.Step.Compile {
    const demo = executable(b, m, "scene-demo", "tools/scene-demo.zig");
    const gk_scene = m.host.import_table.get("gk_scene").?;
    demo.root_module.addImport("gk_assets", m.host.import_table.get("gk_assets").?);
    demo.root_module.addImport("gk_scene", gk_scene);
    demo.root_module.addImport("scene_types", b.createModule(.{
        .root_source_file = gabkit.path("tests/fixtures/scene-project/scene_types.zig"),
        .imports = &.{.{ .name = "gk_scene", .module = gk_scene }},
    }));
    demo.root_module.addAnonymousImport("scene_pack", .{ .root_source_file = baked.pack(b, "main") });
    return demo;
}

fn addScene3dDemo(b: *std.Build, m: Modules) *std.Build.Step.Compile {
    return executable(b, m, "scene3d-demo", "tools/scene3d-demo.zig");
}

/// The editor widgets demo with its baked `.uib` and white texture embedded.
fn addDataviewsDemo(b: *std.Build, m: Modules, skin: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "dataviews-demo", "tools/dataviews-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("dataviews.uib", .{ .root_source_file = skin.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/dataviews/white.png") });
    return exe;
}

/// The overlay uses editkit controls and the editor's recycled property rows.
fn addDevPanelSkin(b: *std.Build, ui: *std.Build.Dependency, icons: std.Build.LazyPath) gabkit_ui_build.UiBake {
    const project = b.addWriteFiles();
    _ = project.addCopyDirectory(b.path("src/devtools/ui"), ".", .{});
    for ([_][]const u8{ "EkButton", "EkField", "EkDropdown", "EkIconButton", "EkMenuBar", "EkMenuBarItem", "EkMenuPopup", "EkMenuRow", "EkDropPop", "EkListBox", "EkListRowPlain", "EkTip", "EkWindow" }) |name| {
        const file = b.fmt("{s}.ui.zon", .{name});
        _ = project.addCopyFile(b.path(b.fmt("tools/editkit/{s}", .{file})), file);
    }
    _ = project.addCopyFile(b.path("tools/editkit/white.png"), "white.png");
    // The shell draws its icons from the editkit atlas; the bake only needs the file to resolve `icons.png`.
    _ = project.addCopyFile(icons.path(b, "icons.png"), "icons.png");
    return gabkit_ui_build.addUiBake(b, ui, .{
        .project = project.getDirectory(),
        .out_name = "devtools.uib",
        .palette = b.path("src/devtools/ui/palette.json"),
    });
}

/// The editor skin's icon atlas (`icons.png`), drawn by `tools/editkit-icons.zig` at build time.
fn addIconAtlas(b: *std.Build) std.Build.LazyPath {
    const gen = b.addExecutable(.{
        .name = "editkit-icons",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/editkit-icons.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    return b.addRunArtifact(gen).addOutputDirectoryArg2("editkit-icons", .{});
}

/// The editor skin demo with its baked `.uib`, white texture and icon atlas embedded.
fn addEditkitDemo(b: *std.Build, m: Modules, skin: gabkit_ui_build.UiBake, icons: std.Build.LazyPath) *std.Build.Step.Compile {
    const exe = executable(b, m, "editkit-demo", "tools/editkit-demo.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("editkit.uib", .{ .root_source_file = skin.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/editkit/white.png") });
    exe.root_module.addAnonymousImport("icons.png", .{ .root_source_file = icons.path(b, "icons.png") });
    return exe;
}

/// The UI editor with its baked skin, white texture and icon atlas embedded.
fn addUiEditor(b: *std.Build, m: Modules, skin: gabkit_ui_build.UiBake, icons: std.Build.LazyPath) *std.Build.Step.Compile {
    const exe = executable(b, m, "ui-editor", "tools/ui-editor.zig");
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    // The loc catalog and the in-process loc baker (language preview). The baker's rich-text checks come from the UI
    // package's own `gk_ui_text_api`, the module the UI already imports.
    const gabkit = b.dependency("gabkit", .{ .target = m.host.resolved_target.?, .optimize = m.host.optimize.? });
    const gk_loc = gabkit.module("gk_loc");
    exe.root_module.addImport("gk_loc", gk_loc);
    exe.root_module.addImport("gk_loc_bake", b.createModule(.{
        .root_source_file = gabkit.path("tools/loc-bake/root.zig"),
        .target = m.host.resolved_target.?,
        .optimize = m.host.optimize.?,
        .imports = &.{
            .{ .name = "gk_loc", .module = gk_loc },
            .{ .name = "gk_ui_text_api", .module = m.ui.module("gk_ui_text_api") },
        },
    }));
    exe.root_module.addAnonymousImport("ui-editor.uib", .{ .root_source_file = skin.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/ui-editor/white.png") });
    exe.root_module.addAnonymousImport("icons.png", .{ .root_source_file = icons.path(b, "icons.png") });
    return exe;
}

fn addSceneEdit(b: *std.Build, m: Modules, skin: gabkit_ui_build.UiBake, icons: std.Build.LazyPath) *std.Build.Step.Compile {
    const exe = executable(b, m, "scene-edit", "tools/scene-edit.zig");
    for ([_][]const u8{ "gk_scene3d", "gk_mesh", "gk_assets" }) |name|
        exe.root_module.addImport(name, m.gabkit.module(name));
    const baker = sceneEditAssetBaker(m);
    exe.root_module.addImport("gk_asset_bake", baker);
    exe.root_module.addImport("scene_bake_options", m.gabkit.module("scene_bake_options"));
    // Reuse the baker's single ozz runtime.
    exe.root_module.addImport("gk_anim3d", baker.import_table.get("gk_anim3d").?);
    exe.root_module.addImport("gk_ui_controls", m.ui.module("gk_ui_controls"));
    exe.root_module.addAnonymousImport("scene-edit.uib", .{ .root_source_file = skin.uib });
    exe.root_module.addAnonymousImport("white.png", .{ .root_source_file = b.path("tools/editkit/white.png") });
    exe.root_module.addAnonymousImport("icons.png", .{ .root_source_file = icons.path(b, "icons.png") });
    return exe;
}

/// The native editor and its baker share GabKit types and the UI text contract.
fn sceneEditAssetBaker(m: Modules) *std.Build.Module {
    const baker = m.gabkit.module("gk_scene_edit_asset_bake");
    const host_target = m.host.resolved_target orelse @panic("scene-edit requires a resolved host target");
    const baker_target = baker.resolved_target orelse @panic("GabKit scene-edit baker requires a resolved target");
    if (!baker_target.query.eql(host_target.query) or baker.optimize != m.host.optimize)
        @panic("GabKit scene-edit baker must be built for the same native Debug target as gk_host");

    const baker_gabkit = baker.import_table.get("gabkit").?;
    for ([_][]const u8{ "gk_mesh", "gk_assets" }) |name| {
        if (baker_gabkit.import_table.get(name) != m.host.import_table.get(name))
            std.debug.panic("GabKit scene-edit baker and gk_host must share the {s} module", .{name});
    }
    const loc_bake = baker.import_table.get("loc_bake").?;
    if (loc_bake.import_table.get("gk_ui_text_api") != m.ui.module("gk_ui_text_api"))
        @panic("GabKit scene-edit baker and gk_ui must share the text API module");
    return baker;
}

/// The UI particles demo; it draws with the baked `fx` set, like `fx-preview`.
fn addUiParticlesDemo(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, set: gabkit_build.BakedSpriteSet) *std.Build.Step.Compile {
    const exe = executable(b, m, "uiparticles-demo", "tools/uiparticles-demo.zig");
    exe.root_module.addImport("gk_anim", gabkit.module("gk_anim"));
    exe.root_module.addImport("gk_particles", gabkit.module("gk_particles"));
    exe.root_module.addImport("gk_ui_fx", m.ui.module("gk_ui_fx"));
    exe.root_module.addAnonymousImport("uiparticles_blob", .{ .root_source_file = set.blob });
    exe.root_module.addAnonymousImport("uiparticles_page_0", .{ .root_source_file = set.pages[0] });
    return exe;
}

/// The result demo: the baked screen, the shared `fx` sprite set for its particles and the placeholder art.
fn addResultDemo(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, set: gabkit_build.BakedSpriteSet, bake: gabkit_ui_build.UiBake) *std.Build.Step.Compile {
    const exe = executable(b, m, "result-demo", "tools/result-demo.zig");
    exe.root_module.addImport("gk_anim", gabkit.module("gk_anim"));
    exe.root_module.addImport("gk_particles", gabkit.module("gk_particles"));
    exe.root_module.addImport("gk_ui_fx", m.ui.module("gk_ui_fx"));
    exe.root_module.addAnonymousImport("result.uib", .{ .root_source_file = bake.uib });
    exe.root_module.addAnonymousImport("result_blob", .{ .root_source_file = set.blob });
    exe.root_module.addAnonymousImport("result_page_0", .{ .root_source_file = set.pages[0] });
    return exe;
}

/// The gallery example: the 0.2.1 particle effects of `tools/fx/` as comptime values. `gabkit` must be the dependency built like `m`.
fn addGalleryDemo(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency) *std.Build.Step.Compile {
    const exe = executable(b, m, "gallery-demo", "tools/gallery-demo.zig");
    exe.root_module.addImport("gk_particles", gabkit.module("gk_particles"));
    return exe;
}

/// The particle preview tool, with the baked `fx` set embedded. `gabkit` must be the dependency built like `m`.
fn addFxPreview(b: *std.Build, m: Modules, gabkit: *std.Build.Dependency, set: gabkit_build.BakedSpriteSet) *std.Build.Step.Compile {
    const exe = executable(b, m, "fx-preview", "tools/fx-preview.zig");
    exe.root_module.addImport("gk_anim", gabkit.module("gk_anim"));
    exe.root_module.addImport("gk_particles", gabkit.module("gk_particles"));
    exe.root_module.addAnonymousImport("fx-preview_blob", .{ .root_source_file = set.blob });
    exe.root_module.addAnonymousImport("fx-preview_page_0", .{ .root_source_file = set.pages[0] });
    return exe;
}

/// `tests/live_restart.zig` over game `tests/live/game.zig` built as version 1 and 2 on `m`, the gk-dev watcher and a fake zig.
fn addLiveRestart(b: *std.Build, m: Modules, gk_ctl: *std.Build.Step.Compile, entities: u32, label: []const u8, work: []const u8) *std.Build.Step.Run {
    const tool = struct {
        fn exe(bb: *std.Build, name: []const u8, path: []const u8) *std.Build.Step.Compile {
            return bb.addExecutable(.{ .name = name, .root_module = bb.createModule(.{ .root_source_file = bb.path(path), .target = bb.graph.host, .optimize = .debug }) });
        }
    };
    var games: [2]*std.Build.Step.Compile = undefined;
    for (&games, 1..) |*game, version| {
        const options = b.addOptions();
        options.addOption(u32, "version", @intCast(version));
        options.addOption(u32, "entities", entities);
        game.* = b.addExecutable(.{ .name = "live", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/live/game.zig"),
            .target = m.host.resolved_target.?,
            .optimize = m.host.optimize.?,
            .imports = &.{ .{ .name = "gk_host", .module = m.host }, .{ .name = "live_options", .module = options.createModule() } },
        }) });
    }
    const driver = b.addRunArtifact(tool.exe(b, "live-restart-test", "tests/live_restart.zig"));
    driver.addArtifactArg(tool.exe(b, "gk-dev", "tools/gk-dev.zig"));
    driver.addArtifactArg(tool.exe(b, "live-fake-zig", "tests/live/fake_zig.zig"));
    driver.addArtifactArg(games[0]);
    driver.addArtifactArg(games[1]);
    driver.addArtifactArg(gk_ctl);
    driver.addArgs(&.{ work, label });
    driver.setCwd(b.path("."));
    driver.has_side_effects = true;
    driver.stdio = .inherit;
    return driver;
}

fn executable(b: *std.Build, m: Modules, name: []const u8, path: []const u8) *std.Build.Step.Compile {
    const app = b.createModule(.{
        .root_source_file = b.path(path),
        .target = m.host.resolved_target.?,
        .optimize = m.host.optimize.?,
        .imports = &.{.{ .name = "gk_host", .module = m.host }},
    });
    return b.addExecutable(.{ .name = name, .root_module = app });
}

/// The capture format module. It imports hw_counters.zig, whose x86-64 Linux rseq guard is the C source `src/hw_rseq.c`.
fn profileCapture(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const mod = b.createModule(.{ .root_source_file = b.path("src/profile_capture.zig"), .target = target, .optimize = optimize });
    mod.addCSourceFile(.{ .file = b.path("src/hw_rseq.c") });
    return mod;
}

// ---- Visual regression gate (docs/shot-gate.md) ----

/// One key scene. It renders through `ShotGateOptions.shot_flag` (`exe <args> <tier args> --shot OUT.png`) or, with
/// `script`, through the agent path (`exe <args> <tier args> --gk-script SCRIPT --gk-headless --gk-out DIR`), where the
/// script's single `shot` step must be named `<name>.png`.
pub const ShotScene = struct {
    name: []const u8,
    args: []const []const u8 = &.{},
    script: ?std.Build.LazyPath = null,
};

/// The shot gate scenes of an engine gallery (docs/shot-gate.md "Gallery stills"): one per scene name, each a generated script that
/// shows the scene at its still time (`gallery.show`) and takes the shot, so `<name>.png` is the scene's still. The names must be the
/// ones the game added to `engine.gallery`; a name it does not know fails its render with `not_found`.
pub fn galleryShotScenes(b: *std.Build, names: []const []const u8) []const ShotScene {
    const files = b.addWriteFiles();
    const scenes = b.allocator.alloc(ShotScene, names.len) catch @panic("OOM");
    for (names, scenes) |name, *scene| {
        if (!isPathComponent(name) or std.mem.indexOfScalar(u8, name, '"') != null) std.debug.panic("gallery shot scene \"{s}\" must be one path component with no quote", .{name});
        const script = b.fmt(".{{ .seed = 1, .steps = .{{ .{{ .call = .{{ .name = \"gallery.show\", .args = \"{{\\\"scene\\\":\\\"{s}\\\"}}\" }} }}, .{{ .wait_frames = 1 }}, .{{ .wait_until = .{{ .query = \"gallery.idle\", .timeout_frames = 4000 }} }}, .{{ .shot = \"{s}.png\" }}, .quit }} }}\n", .{ name, name });
        scene.* = .{ .name = name, .script = files.add(b.fmt("gallery-{s}.zon", .{name}), script) };
    }
    return scenes;
}

/// What `clipShotScenes` takes: a UI clip and the times to approve it at.
pub const ClipStills = struct {
    /// A clip of a screen registered with the agent (`addScreen`), or of the component instance `on`.
    clip: []const u8,
    /// Seconds into the clip, each one scene. Finite, not negative and distinct to the millisecond.
    times: []const f32,
    /// The path of the root of a component instance or runtime item, whose document's clip `clip` is.
    on: ?[]const u8 = null,
};

/// The shot gate scenes of one UI clip (docs/shot-gate.md "Clips as stills"): one per time, named `<clip>-<ms>ms` (the time in
/// milliseconds, four digits at least). Each is a generated script that poses the clip at its time with the `clip` step, waits a
/// frame and takes the shot, so the approved set is the clip's look over time. The game's executable needs agent control.
pub fn clipShotScenes(b: *std.Build, options: ClipStills) []const ShotScene {
    const files = b.addWriteFiles();
    const scenes = b.allocator.alloc(ShotScene, options.times.len) catch @panic("OOM");
    const plain = struct {
        fn ok(text: []const u8) bool {
            return std.mem.indexOfAny(u8, text, "\"\\\n") == null;
        }
    }.ok;
    if (!isPathComponent(options.clip) or !plain(options.clip) or (options.on != null and !plain(options.on.?)))
        std.debug.panic("clip shot scene \"{s}\": the clip is one path component and no name has a quote, backslash or newline", .{options.clip});
    for (options.times, scenes, 0..) |seconds, *scene, i| {
        if (!std.math.isFinite(seconds) or seconds < 0) std.debug.panic("clip \"{s}\": time {d} must be finite and not negative", .{ options.clip, seconds });
        const name = b.fmt("{s}-{d:0>4}ms", .{ options.clip, @as(u32, @intFromFloat(@round(seconds * 1000))) });
        for (scenes[0..i]) |earlier| if (std.mem.eql(u8, earlier.name, name)) std.debug.panic("clip \"{s}\": two times fall on {s}", .{ options.clip, name });
        const on = if (options.on) |path| b.fmt(", .on = \"{s}\"", .{path}) else "";
        const script = b.fmt(".{{ .seed = 1, .steps = .{{ .{{ .clip = .{{ .action = .seek, .name = \"{s}\", .at = {d}{s} }} }}, .{{ .wait_frames = 1 }}, .{{ .shot = \"{s}.png\" }}, .quit }} }}\n", .{ options.clip, seconds, on, name });
        scene.* = .{ .name = name, .script = files.add(b.fmt("clip-{s}.zon", .{name}), script) };
    }
    return scenes;
}

/// A quality tier: the arguments that select it (for example `--post low`). One approved set exists per tier.
pub const ShotTier = struct {
    name: []const u8,
    args: []const []const u8 = &.{},
};

/// A file the render reads at run time, copied beside the executable (the host resolves `asset_root` from the
/// executable's directory) under `dest`. It is also a cache input of the render.
pub const ShotAsset = struct {
    source: std.Build.LazyPath,
    dest: []const u8,
};

pub const ShotGateOptions = struct {
    exe: *std.Build.Step.Compile,
    /// Empty for the usual `check-shots` and `approve-shots`. A name (one path component) makes a second gate in the same build:
    /// the steps are `check-shots-NAME` and `approve-shots-NAME`, and its renders and diffs go under `NAME/shots/` of the install
    /// prefix, so the two gates never clean each other's output.
    name: []const u8 = "",
    scenes: []const ShotScene,
    tiers: []const ShotTier = &.{.{ .name = "default" }},
    /// Relative to the build root; holds `<tier>/<scene>.png`. Committed.
    approved_dir: []const u8 = "shots/approved",
    shot_flag: []const u8 = "--shot",
    /// Box-filter reduction of every render before it is compared or approved: the approved PNGs stay small.
    downscale: u32 = 1,
    /// Per-pixel Delta E, in full-resolution terms, above which a pixel counts as changed. The comparison divides it by
    /// `downscale` (floor 0.5), because a reduced shot keeps only a share of a thin change's contrast.
    threshold: f32 = 2.5,
    /// FULL-resolution pixels a shot may have changed and still pass (the comparison divides by `downscale` squared,
    /// rounding down). Zero: renders on one renderer are byte-identical.
    max_pixels: u64 = 0,
    /// Run the renders on Mesa lavapipe (Linux only), so approved shots are the same with the same Mesa version. The
    /// step fails with a message elsewhere or when lavapipe is missing, and a render fails when its device is not llvmpipe.
    software: bool = true,
    /// Working directory of the renders; the build root when null.
    cwd: ?std.Build.LazyPath = null,
    /// Files the render reads at run time that are not reached through `cwd`, an absolute asset root or the executable
    /// itself: each is a cache input, so a change re-renders. A render is cached by its arguments, executable and inputs only.
    inputs: []const std.Build.LazyPath = &.{},
    /// Run-time asset files placed beside the executable (a copy of it runs when this is non-empty). Cache inputs too.
    assets: []const ShotAsset = &.{},
};

pub const ShotGate = struct {
    check: *std.Build.Step,
    approve: *std.Build.Step,
};

/// The `shot-diff` tool of the GabKit host package, for `addShotGate`.
pub fn shotDiffTool(gabkit_dep: *std.Build.Dependency) *std.Build.Step.Compile {
    return gabkit_dep.artifact("shot-diff");
}

/// Adds `check-shots` and `approve-shots` to the consumer's build: every scene is rendered at every tier, optionally
/// reduced, and compared with `<approved_dir>/<tier>/<scene>.png`. `check-shots` fails with a diff image under
/// `zig-out/shots/diff/` and the current render under `zig-out/shots/current/`. `approve-shots` copies the current
/// renders into the approved set; the owner runs it, agents only run the check.
pub fn addShotGate(b: *std.Build, gabkit_dep: *std.Build.Dependency, options: ShotGateOptions) ShotGate {
    return addShotGateWith(b, shotDiffTool(gabkit_dep), options);
}

fn addShotGateWith(b: *std.Build, diff_tool: *std.Build.Step.Compile, options: ShotGateOptions) ShotGate {
    // Names become path components under the install prefix, and `clean` deletes whole tier directories: a name that is
    // not one component could point `clean` and the installs somewhere else.
    for (options.tiers) |tier| if (!isPathComponent(tier.name)) std.debug.panic("shot gate: tier name \"{s}\" must be a single path component (no empty name, '/', '\\' or '..')", .{tier.name});
    for (options.scenes) |scene| if (!isPathComponent(scene.name)) std.debug.panic("shot gate: scene name \"{s}\" must be a single path component (no empty name, '/', '\\' or '..')", .{scene.name});
    if (options.downscale == 0) @panic("shot gate: .downscale must be 1 or more (1 keeps full resolution)");
    if (options.name.len != 0 and !isPathComponent(options.name)) std.debug.panic("shot gate: name \"{s}\" must be a single path component (no '/', '\\' or '..')", .{options.name});
    const dash = if (options.name.len == 0) "" else "-";
    const shots_root = if (options.name.len == 0) "shots" else b.fmt("{s}/shots", .{options.name});
    const check = b.step(b.fmt("check-shots{s}{s}", .{ dash, options.name }), "Render the key scenes at every tier and compare them with the approved shots (docs/shot-gate.md)");
    const approve = b.step(b.fmt("approve-shots{s}{s}", .{ dash, options.name }), "Copy the current renders over the approved shots (the owner runs this after looking at the diff)");
    const exe_target = options.exe.rootModuleTarget();
    if (exe_target.os.tag != b.graph.host.result.os.tag or exe_target.cpu.arch != b.graph.host.result.cpu.arch) {
        const foreign = b.addFail(b.fmt("shot gate: {s} is built for {s}-{s}, which cannot run on this {s}-{s} machine; run the gate with a native target", .{
            options.exe.name,
            @tagName(exe_target.cpu.arch),
            @tagName(exe_target.os.tag),
            @tagName(b.graph.host.result.cpu.arch),
            @tagName(b.graph.host.result.os.tag),
        }));
        check.dependOn(&foreign.step);
        approve.dependOn(&foreign.step);
        return .{ .check = check, .approve = approve };
    }
    const update = b.addUpdateSourceFiles();
    approve.dependOn(&update.step);
    const lavapipe: ?[]const u8 = if (options.software) findLavapipe(b) else null;
    if (options.software) {
        const message: ?[]const u8 = if (b.graph.host.result.os.tag != .linux)
            "shot gate: software rendering (Mesa lavapipe) exists only on Linux, so approved shots are made and checked on Linux; set .software = false to approve on this platform"
        else if (lavapipe == null)
            "shot gate: needs Mesa lavapipe (lvp_icd.<arch>.json in /usr/share/vulkan/icd.d) so shots match the approved ones"
        else
            null;
        if (message) |text| {
            const missing = b.addFail(text);
            check.dependOn(&missing.step);
            approve.dependOn(&missing.step);
            return .{ .check = check, .approve = approve };
        }
    }
    // Stale images never survive a run: a crashed render or a missing approved shot leaves nothing that looks current.
    // Whole `shots/current` and `shots/diff` under the install prefix go, so a dropped tier or scene leaves nothing either.
    const current_dir: std.Build.LazyPath = .{ .relative = .{ .base = .install_prefix, .sub_path = b.fmt("{s}/current", .{shots_root}) } };
    const diff_dir: std.Build.LazyPath = .{ .relative = .{ .base = .install_prefix, .sub_path = b.fmt("{s}/diff", .{shots_root}) } };
    const clean = b.addRunArtifact(diff_tool);
    clean.has_side_effects = true;
    clean.addArg("clean");
    clean.addDirectoryArg(current_dir);
    clean.addDirectoryArg(diff_dir);
    // Assets beside the executable: run a copy of it from a staging directory.
    var staged: ?std.Build.LazyPath = null;
    if (options.assets.len != 0) {
        const stage = b.addWriteFiles();
        staged = stage.addCopyFile(options.exe.getEmittedBin(), options.exe.out_filename);
        for (options.assets) |asset| _ = stage.addCopyFile(asset.source, asset.dest);
    }
    for (options.tiers) |tier| for (options.scenes) |scene| {
        const file = b.fmt("{s}.png", .{scene.name});
        // `shot-diff exec` runs the game with the environment given as arguments (so the step's cache key has no
        // inherited environment in it) and prints the game's stderr only when it fails.
        const render = b.addRunArtifact(diff_tool);
        render.step.name = b.fmt("render {s} ({s}/{s})", .{ options.exe.name, tier.name, file });
        render.step.dependOn(&clean.step);
        render.expectExitCode(0);
        render.addArg("exec");
        if (lavapipe) |icd| {
            // The Vulkan loader reads VK_DRIVER_FILES (1.3.234+) or the older VK_ICD_FILENAMES; set both.
            render.addArgs(&.{
                "--env", b.fmt("VK_DRIVER_FILES={s}", .{icd}),
                "--env", b.fmt("VK_ICD_FILENAMES={s}", .{icd}),
                "--env", "GK_REQUIRE_SOFTWARE_GPU=1",
            });
        }
        render.addArg("--");
        if (staged) |exe_copy| render.addFileArg(exe_copy) else render.addArtifactArg(options.exe);
        render.addArgs(scene.args);
        render.addArgs(tier.args);
        if (options.cwd) |cwd| render.setCwd(cwd);
        for (options.inputs) |input| render.addFileInput(input);
        for (options.assets) |asset| render.addFileInput(asset.source);
        var shot: std.Build.LazyPath = undefined;
        if (scene.script) |script| {
            render.addArg("--gk-script");
            render.addFileArg(script);
            render.addArg("--gk-headless");
            render.addArg("--gk-out");
            shot = render.addOutputDirectoryArg("render").path(b, file);
        } else {
            render.addArg(options.shot_flag);
            shot = render.addOutputFileArg(file);
        }
        if (options.downscale > 1) {
            const reduce = b.addRunArtifact(diff_tool);
            reduce.addArg("reduce");
            reduce.addFileArg(shot);
            const reduced = reduce.addOutputFileArg(file);
            reduce.addArg(b.fmt("{d}", .{options.downscale}));
            shot = reduced;
        }
        const label = b.fmt("{s}/{s}", .{ tier.name, scene.name });
        const compare = b.addRunArtifact(diff_tool);
        compare.setCwd(b.path("."));
        compare.has_side_effects = true;
        compare.step.dependOn(&clean.step);
        compare.addArg("compare");
        compare.addArg(b.pathJoin(&.{ options.approved_dir, tier.name, file }));
        compare.addFileArg(shot);
        compare.addArg("--diff");
        compare.addFileArg(diff_dir.path(b, b.pathJoin(&.{ tier.name, file })));
        compare.addArgs(&.{
            "--threshold",  b.fmt("{d}", .{options.threshold}),
            "--max-pixels", b.fmt("{d}", .{options.max_pixels}),
            "--downscale",  b.fmt("{d}", .{options.downscale}),
            "--name",       label,
        });
        check.dependOn(&compare.step);
        check.dependOn(&b.addInstallFileWithDir(shot, .prefix, b.pathJoin(&.{ shots_root, "current", tier.name, file })).step);
        update.addCopyFileToSource(shot, b.pathJoin(&.{ options.approved_dir, tier.name, file }));
    };
    return .{ .check = check, .approve = approve };
}

/// True for a name that is exactly one path component, so joining it under a directory cannot leave that directory.
fn isPathComponent(name: []const u8) bool {
    return name.len != 0 and std.mem.indexOfAny(u8, name, "/\\") == null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

fn findLavapipe(b: *std.Build) ?[]const u8 {
    if (b.graph.host.result.os.tag != .linux) return null;
    const arch = @tagName(b.graph.host.result.cpu.arch);
    for ([_][]const u8{ "/usr/share/vulkan/icd.d", "/etc/vulkan/icd.d", "/usr/local/share/vulkan/icd.d" }) |dir| {
        const path = b.fmt("{s}/lvp_icd.{s}.json", .{ dir, arch });
        if (std.Io.Dir.accessAbsolute(b.graph.io, path, .{})) |_| return path else |_| {}
    }
    return null;
}

/// The `shot-diff` image comparison tool and its tests, built for the machine running the build.
fn addShotDiff(b: *std.Build, stb: *std.Build.Dependency, test_step: *std.Build.Step) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("tools/shot-diff.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    module.addIncludePath(stb.path("."));
    module.addCSourceFile(.{ .file = b.path("tools/shot-png.c"), .flags = &.{} });
    const exe = b.addExecutable(.{ .name = "shot-diff", .root_module = module });
    b.installArtifact(exe);
    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tools/shot_diff.zig"), .target = b.graph.host, .optimize = .Debug }) });
    const run_tests = b.addRunArtifact(tests);
    b.step("test-shot-diff", "Test the shot-diff perceptual comparison").dependOn(&run_tests.step);
    test_step.dependOn(&run_tests.step);
    return exe;
}
