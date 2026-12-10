const std = @import("std");
const libs3d = @import("tools/3d-libs/libs.zig");

/// One Zig module per GabKit subsystem. A game imports only the modules it needs; `deps` is the full set of
/// modules each one may import (no cycles). Tests run per module (`zig build test-<name>`) and together
/// (`zig build test`).
const Mod = struct {
    name: []const u8,
    path: []const u8,
    deps: []const []const u8,
};

const mods = [_]Mod{
    .{ .name = "gk_anim", .path = "src/anim/root.zig", .deps = &.{} },
    .{ .name = "gk_foundation", .path = "src/foundation/root.zig", .deps = &.{} },
    // Deterministic math (sin, cos, pow, ...): below gk_rng, so presentation randomness never reaches the platform libm.
    .{ .name = "gk_dmath", .path = "src/dmath/root.zig", .deps = &.{} },
    .{ .name = "gk_hash", .path = "src/hash/root.zig", .deps = &.{"gk_foundation"} },
    .{ .name = "gk_rng", .path = "src/rng/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_dmath" } },
    .{ .name = "gk_collections", .path = "src/collections/root.zig", .deps = &.{ "gk_foundation", "gk_hash" } },
    .{ .name = "gk_numeric", .path = "src/numeric/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections", "gk_rng", "gk_dmath" } },
    .{ .name = "gk_io", .path = "src/io/root.zig", .deps = &.{"gk_foundation"} },
    .{ .name = "gk_config", .path = "src/config/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections", "gk_io" } },
    .{ .name = "gk_flow", .path = "src/flow/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections", "gk_rng" } },
    .{ .name = "gk_sequencing", .path = "src/sequencing/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections" } },
    .{ .name = "gk_motion", .path = "src/motion/root.zig", .deps = &.{ "gk_rng", "gk_numeric" } },
    .{ .name = "gk_parts", .path = "src/parts/root.zig", .deps = &.{ "gk_foundation", "gk_numeric" } },
    .{ .name = "gk_ui_policy", .path = "src/ui_policy/root.zig", .deps = &.{ "gk_foundation", "gk_collections", "gk_rng", "gk_motion" } },
    .{ .name = "gk_touch", .path = "src/touch/root.zig", .deps = &.{ "gk_numeric", "gk_ui_policy", "gk_parts" } },
    .{ .name = "gk_numfmt", .path = "src/numfmt/root.zig", .deps = &.{} },
    .{ .name = "gk_loc", .path = "src/loc/root.zig", .deps = &.{ "gk_hash", "gk_numfmt" } },
    .{ .name = "gk_assets", .path = "src/assets/root.zig", .deps = &.{"gk_hash"} },
    .{ .name = "gk_mesh", .path = "src/mesh/root.zig", .deps = &.{} },
    .{ .name = "gk_scene3d", .path = "src/scene3d/root.zig", .deps = &.{"gk_mesh"} },
    // The impostor manifest types (docs/formats/impostor.md), shared by `impostor-bake`, its generated module and `gk_impostor`.
    .{ .name = "gk_impostor_layout", .path = "src/impostor/root.zig", .deps = &.{} },
    // The GKAN 3D skeleton and animation container (pure Zig). The ozz-backed runtime is `gk_anim3d`, built only with -Danim3d.
    .{ .name = "gk_gkan", .path = "src/anim3d/gkan.zig", .deps = &.{} },
    .{ .name = "gk_auth", .path = "src/auth/root.zig", .deps = &.{} },
    .{ .name = "gk_store", .path = "src/store/root.zig", .deps = &.{} },
    .{ .name = "gk_analytics", .path = "src/analytics/root.zig", .deps = &.{} },
    // The calendar clock: day math and a trusted time over the host's samples (docs/clock.md).
    .{ .name = "gk_clock", .path = "src/clock/root.zig", .deps = &.{} },
    .{ .name = "gk_world", .path = "src/world/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections", "gk_rng" } },
    .{ .name = "gk_save", .path = "src/save/root.zig", .deps = &.{ "gk_foundation", "gk_hash", "gk_collections", "gk_io", "gk_world" } },
    // Baked scenes and prefabs (GKSC, docs/scene.md): the headless reader and the types the asset bake shares with it.
    .{ .name = "gk_scene", .path = "src/scene/root.zig", .deps = &.{ "gk_hash", "gk_assets", "gk_scene3d", "gk_world", "gk_collections" } },
    .{ .name = "gk_particles", .path = "src/particles/root.zig", .deps = &.{ "gk_anim", "gk_collections", "gk_rng", "gk_motion" } },
};

fn indexOf(name: []const u8) usize {
    for (mods, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return i;
    @panic("unknown GabKit module");
}

/// Optimize mode of the bakers' own Zig code (`gk-sprite-bake`, `gk-loc-bake`, `gk-asset-bake` and the libraries they share), and
/// the identity tool beside the asset baker. A game's build gets ReleaseSafe. `suite/build.zig` sets Debug before it instantiates
/// the packages: the suite only runs the bakers on small fixtures, and Zig's own x86_64 backend compiles them in a fraction of
/// LLVM's time. The C and C++ libraries they link (astc-encoder, cgltf, meshoptimizer, ozz) stay ReleaseSafe.
pub var tool_optimize: std.builtin.OptimizeMode = .ReleaseSafe;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `suite/build.zig` instantiates this package with `.suite = true` so its test steps exist although it is not the root
    // package: the whole suite then runs as one build graph with one cache (AGENTS.md "Build and verify").
    const suite = b.option(bool, "suite", "Define this package's root-only test steps when it is a dependency (set by suite/build.zig)") orelse false;
    const as_root = b.isRoot() or suite;
    const test_all = b.step("test", "Run every module's tests (the ui, host and suite steps are in their own packages: zig build test-all in suite/)");

    if (b.isRoot()) {
        if (b.root.access(b.graph.io, "host/build.zig", .{})) |_| {
            const build_editor = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "scene-edit-bin" });
            build_editor.setCwd(b.path("host"));
            build_editor.stdio = .inherit;
            build_editor.has_side_effects = true;
            const build_cli = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "gk-scene" });
            build_cli.setCwd(b.path("host"));
            build_cli.stdio = .inherit;
            build_cli.has_side_effects = true;
            b.step("gk-scene", "Install the headless scene editor CLI into host/zig-out/bin").dependOn(&build_cli.step);
            const scene_edit = b.addSystemCommand(&.{"./host/zig-out/bin/scene-edit"});
            scene_edit.step.dependOn(&build_editor.step);
            scene_edit.setCwd(b.path("."));
            scene_edit.addPassthruArgs();
            scene_edit.stdio = .inherit;
            scene_edit.has_side_effects = true;
            b.step("scene-edit", "Run the GabKit scene editor").dependOn(&scene_edit.step);
        } else |err| {
            if (err != error.FileNotFound) std.debug.panic("could not check host/build.zig: {s}", .{@errorName(err)});
        }
        // Packs the release tarball (scripts/package.py: host at the root, core in gabkit/, UI in ui/) and builds templates/minimal against
        // it from file:// in an empty cache. The inner builds run the toolchain directly: this step already holds a build-gate slot.
        const test_package = b.addSystemCommand(&.{ "python3", "-I" });
        test_package.addFileArg(b.path("scripts/package.py"));
        test_package.addArgs(&.{ "test", b.root.joinString(b.allocator, "zig-out/test-package") catch @panic("out of memory"), "--zig", b.graph.zig_exe });
        test_package.stdio = .inherit;
        test_package.has_side_effects = true;
        b.step("test-package", "Pack GabKit as a release tarball and build templates/minimal (release and dev-build) from it in an empty cache (needs network)").dependOn(&test_package.step);
        // The published core package omits the separate UI package.
        b.dependOnDirectoryMetadata(b.path("."));
    }

    var made: [mods.len]*std.Build.Module = undefined;
    for (mods, 0..) |m, i| {
        const mod = b.addModule(m.name, .{
            .root_source_file = b.path(m.path),
            .target = target,
            .optimize = optimize,
        });
        for (m.deps) |d| mod.addImport(d, made[indexOf(d)]);
        made[i] = mod;

        const run = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
        const step = b.step(b.fmt("test-{s}", .{m.name[3..]}), b.fmt("Run {s} tests", .{m.name}));
        step.dependOn(&run.step);
        test_all.dependOn(&run.step);
    }

    // gk_analytics.Catalog's compile errors: each case under src/analytics/errors must fail with its message. Part of `test`.
    {
        const analytics_errors = b.step("test-analytics-errors", "Check that gk_analytics.Catalog rejects bad events at compile time");
        for ([_][2][]const u8{
            .{ "long_name", "gk_analytics: event name `a12345678901234567890123456789012345678901` is longer than 40 characters" },
            .{ "reserved_prefix", "gk_analytics: event name `firebase_level` is under a reserved prefix (firebase_, google_, ga_)" },
            .{ "reserved_event", "gk_analytics: event name `session_start` is a reserved Firebase event name" },
            .{ "pii_param", "gk_analytics: param `email` of event `signup` is a personal-data name (the PII deny list)" },
            .{ "bad_type", "has type [2]f32; use an integer that fits in i64, a float, bool, an exhaustive enum, []const u8, or an optional of one" },
            .{ "too_many_params", "gk_analytics: event `wide` has 26 params; Firebase allows 25" },
        }) |case| {
            const obj = b.addObject(.{
                .name = b.fmt("analytics-error-{s}", .{case[0]}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("src/analytics/errors/{s}.zig", .{case[0]})),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "gk_analytics", .module = made[indexOf("gk_analytics")] }},
                }),
            });
            obj.expect_errors = .{ .contains = case[1] };
            analytics_errors.dependOn(&obj.step);
        }
        test_all.dependOn(analytics_errors);
    }

    // gk_world.save's compile errors: each case under src/world/save_errors must fail with its message. Part of `test`.
    {
        const save_errors = b.step("test-world-save-errors", "Check that gk_world.save rejects bad marks at compile time");
        for ([_][2][]const u8{
            .{ "unknown_name", "gk_world.save: Bad.save names `mana`, which is not a field of Bad" },
            .{ "unknown_skip", "gk_world.save: Unit.save_skip names `cache`, which is not a field of Unit" },
            .{ "no_save", "gk_world.save: Bad has no `pub const save`: mark the fields a save keeps, like `pub const save = .{ .battle, .units };` or `pub const save = .all;`" },
            .{ "unsaved_id", "): save that table too, or skip the field with save_skip" },
            .{ "world_too_deep", "nests 62 levels; module data may nest 61" },
        }) |case| {
            const obj = b.addObject(.{
                .name = b.fmt("save-error-{s}", .{case[0]}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("src/world/save_errors/{s}.zig", .{case[0]})),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{
                        .{ .name = "gk_world", .module = made[indexOf("gk_world")] },
                        .{ .name = "gk_save", .module = made[indexOf("gk_save")] },
                    },
                }),
            });
            obj.expect_errors = .{ .contains = case[1] };
            save_errors.dependOn(&obj.step);
        }
        test_all.dependOn(save_errors);
    }

    if (as_root) {
        // The shipped example effects (host/tools/fx) import with the Effect type at compile time and equal their run-time parse.
        const fx_examples = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("host/tools/fx/examples_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gk_particles", .module = made[indexOf("gk_particles")] }},
        }) }));
        b.step("test-particles-examples", "Check the example effects in host/tools/fx").dependOn(&fx_examples.step);
        test_all.dependOn(&fx_examples.step);
    }

    // Umbrella module: `@import("gabkit")` re-exports every subsystem.
    const gabkit = b.addModule("gabkit", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (mods, 0..) |m, i| gabkit.addImport(m.name, made[i]);

    // The NDK sysroot and the iOS SDK: the cross targets and a mobile build of the animation runtime both need them.
    const android_api = b.option(u32, "android-api", "Android API level of the NDK sysroot to link against (default 29)") orelse 29;
    const ndk_opt = b.option([]const u8, "ndk", "Android NDK root (default $ANDROID_NDK_HOME, else ~/Android/Sdk/ndk/27.1.12297006)");
    const ndk_root = ndk_opt orelse b.graph.environ_map.get("ANDROID_NDK_HOME") orelse
        b.fmt("{s}/Android/Sdk/ndk/27.1.12297006", .{b.graph.environ_map.get("HOME") orelse "."});
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk_root});
    const mobile: Mobile = .{ .sysroot = sysroot, .api = android_api, .ios_sdk = b.graph.environ_map.get("IOS_SDKROOT") };

    // The animation runtime links ozz-animation (C++), so it is its own optional module and never part of the umbrella or the ABI
    // library (docs/3d.md "Animation"). Opt out with -Danim3d=false; a package that depends on GabKit opts in with `.anim3d = true`.
    const anim3d_enabled = b.option(bool, "anim3d", "Build the gk_anim3d skeletal animation runtime and its tests (fetches ozz-animation; default: on when GabKit is the root package)") orelse as_root;
    if (anim3d_enabled) addAnim3d(b, target, optimize, mobile, &made, test_all, as_root);

    // C ABI library (exported `gk_*` functions). Owned by the abi work unit.
    // Desktop Linux links libc: std's no-libc Linux path expects a `getauxval` provided by executable startup code,
    // which a shared object does not have, so it resolves from the host process's libc instead. Other desktop
    // targets already link their system library through std.
    const abi = b.createModule(.{
        .root_source_file = b.path("src/abi/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (target.result.os.tag == .linux) true else null,
    });
    abi.addImport("gabkit", gabkit);
    for (mods, 0..) |m, i| abi.addImport(m.name, made[i]);

    const lib_dyn = b.addLibrary(.{ .linkage = .dynamic, .name = "gabkit", .root_module = abi });
    const lib_static = b.addLibrary(.{ .linkage = .static, .name = "gabkit", .root_module = abi });
    const install_dyn = b.addInstallArtifact(lib_dyn, .{});
    const install_static = b.addInstallArtifact(lib_static, .{});
    b.getInstallStep().dependOn(&install_dyn.step);
    b.getInstallStep().dependOn(&install_static.step);
    // Just the libraries, without the other tools the default install step builds.
    const abi_step = b.step("abi", "Install libgabkit.so and libgabkit.a into zig-out/lib");
    abi_step.dependOn(&install_dyn.step);
    abi_step.dependOn(&install_static.step);

    const abi_test = b.addRunArtifact(b.addTest(.{ .root_module = abi }));
    b.step("test-abi", "Run abi tests").dependOn(&abi_test.step);
    test_all.dependOn(&abi_test.step);

    // Tools run on the build machine.
    const host = b.graph.host;
    const host_gabkit = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = host, .optimize = .Debug });
    {
        var host_made: [mods.len]*std.Build.Module = undefined;
        for (mods, 0..) |m, i| {
            // A native debug tool can link the baker and the runtime in one executable.
            const mod = if (optimize == .debug and target.query.eql(host.query)) made[i] else blk: {
                const mod = b.createModule(.{ .root_source_file = b.path(m.path), .target = host, .optimize = .Debug });
                for (m.deps) |d| mod.addImport(d, host_made[indexOf(d)]);
                break :blk mod;
            };
            host_made[i] = mod;
            host_gabkit.addImport(m.name, mod);
        }
    }

    const dmath_vectors = b.addExecutable(.{
        .name = "dmath-vectors",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/numeric/dmath_vectors.zig"),
            .target = host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "gk_rng", .module = host_gabkit.import_table.get("gk_rng").? },
                .{ .name = "gk_dmath", .module = host_gabkit.import_table.get("gk_dmath").? },
            },
        }),
    });
    const dmath_vectors_run = b.addRunArtifact(dmath_vectors);
    const dmath_vectors_file = dmath_vectors_run.addOutputFileArg("dmath_vectors.txt");
    const update_dmath_vectors = b.addUpdateSourceFiles();
    update_dmath_vectors.addCopyFileToSource(dmath_vectors_file, "src/numeric/dmath_vectors.txt");
    b.step("dmath-vectors", "Regenerate the committed deterministic math vectors").dependOn(&update_dmath_vectors.step);

    // Not part of `test`: times the easing functions (`zig build ease-bench`), always in ReleaseFast.
    {
        var fast_made: [mods.len]*std.Build.Module = undefined;
        for (mods, 0..) |m, i| {
            const mod = b.createModule(.{ .root_source_file = b.path(m.path), .target = target, .optimize = .ReleaseFast });
            for (m.deps) |d| mod.addImport(d, fast_made[indexOf(d)]);
            fast_made[i] = mod;
        }
        const ease_bench = b.addExecutable(.{
            .name = "ease-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/motion/ease_bench.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .imports = &.{
                    .{ .name = "gk_motion", .module = fast_made[indexOf("gk_motion")] },
                    .{ .name = "gk_numeric", .module = fast_made[indexOf("gk_numeric")] },
                },
            }),
        });
        const ease_bench_run = b.addRunArtifact(ease_bench);
        b.step("ease-bench", "Time the easing functions: ns per call, deterministic maths against the platform's").dependOn(&ease_bench_run.step);

        // perf_event_open and sched_setaffinity: Linux only.
        if (target.result.os.tag == .linux) {
            const motion_bench = b.addExecutable(.{
                .name = "motion-bench",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/motion/motion_bench.zig"),
                    .target = target,
                    .optimize = .ReleaseFast,
                    .imports = &.{.{ .name = "gk_motion", .module = fast_made[indexOf("gk_motion")] }},
                }),
            });
            const motion_bench_run = b.addRunArtifact(motion_bench);
            b.step("motion-bench", "Time Motions.step: ns per motion and user instructions per step, plain tweens, a mixed bank and a bank with no fast path").dependOn(&motion_bench_run.step);
        }
    }

    // Not part of `test`: times the World containers (`zig build world-bench` in ReleaseFast, `world-bench-debug` in Debug).
    for ([_]struct { step: []const u8, mode: std.builtin.OptimizeMode }{
        .{ .step = "world-bench", .mode = .ReleaseFast },
        .{ .step = "world-bench-debug", .mode = .Debug },
    }) |cfg| {
        var chain: [mods.len]*std.Build.Module = undefined;
        for (mods, 0..) |m, i| {
            const mod = b.createModule(.{ .root_source_file = b.path(m.path), .target = target, .optimize = cfg.mode });
            for (m.deps) |d| mod.addImport(d, chain[indexOf(d)]);
            chain[i] = mod;
        }
        const exe = b.addExecutable(.{
            .name = cfg.step,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/world/bench.zig"),
                .target = target,
                .optimize = cfg.mode,
                .imports = &.{
                    .{ .name = "gk_world", .module = chain[indexOf("gk_world")] },
                    .{ .name = "gk_save", .module = chain[indexOf("gk_save")] },
                },
            }),
        });
        const run_bench = b.addRunArtifact(exe);
        b.step(cfg.step, "Time Table, List, snapshot and save: ns per entity per loop").dependOn(&run_bench.step);
    }

    // The world hash pins and the XXH3 equivalence tests in ReleaseFast, where the vector block loads ship (the module
    // tests above run in `optimize`, Debug by default). Part of `test`.
    {
        var fast_chain: [mods.len]*std.Build.Module = undefined;
        for (mods, 0..) |m, i| {
            const mod = b.createModule(.{ .root_source_file = b.path(m.path), .target = target, .optimize = .ReleaseFast });
            for (m.deps) |d| mod.addImport(d, fast_chain[indexOf(d)]);
            fast_chain[i] = mod;
        }
        const world_mod = mods[indexOf("gk_world")];
        const hash_tests = b.addTest(.{
            .name = "world-hash-fast",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/world/tests_hash.zig"),
                .target = target,
                .optimize = .ReleaseFast,
            }),
        });
        for (world_mod.deps) |d| hash_tests.root_module.addImport(d, fast_chain[indexOf(d)]);
        const run_hash_tests = b.addRunArtifact(hash_tests);
        b.step("test-world-hash-fast", "Run the world hash pins and XXH3 equivalence tests in ReleaseFast").dependOn(&run_hash_tests.step);
        test_all.dependOn(&run_hash_tests.step);

        // The tween bank's golden hashes in ReleaseFast, where `Motions.step` runs its vector path as shipped. Part of `test`.
        const motion_golden = b.addTest(.{
            .name = "motion-golden-fast",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/motion/golden_test.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .imports = &.{
                    .{ .name = "gk_rng", .module = fast_chain[indexOf("gk_rng")] },
                    .{ .name = "gk_numeric", .module = fast_chain[indexOf("gk_numeric")] },
                },
            }),
        });
        const run_motion_golden = b.addRunArtifact(motion_golden);
        // The motion tests again with the four-tween vector step (`gk_motion_lanes` in the root file).
        const motion_lanes4 = b.addTest(.{
            .name = "motion-lanes4-fast",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/motion/lanes4_test.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .imports = &.{
                    .{ .name = "gk_rng", .module = fast_chain[indexOf("gk_rng")] },
                    .{ .name = "gk_numeric", .module = fast_chain[indexOf("gk_numeric")] },
                },
            }),
        });
        const run_motion_lanes4 = b.addRunArtifact(motion_lanes4);
        const golden_step = b.step("test-motion-golden-fast", "Run the Motions golden hashes and tests in ReleaseFast, with the native and the four-lane vector step");
        golden_step.dependOn(&run_motion_golden.step);
        golden_step.dependOn(&run_motion_lanes4.step);
        test_all.dependOn(&run_motion_golden.step);
        test_all.dependOn(&run_motion_lanes4.step);

        // The dmath tests in ReleaseFast: the vector functions as shipped, and the scalar fallback above 2^20.
        const dmath_fast = b.addTest(.{
            .name = "dmath-fast",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/numeric/dmath_test.zig"),
                .target = target,
                .optimize = .ReleaseFast,
                .imports = &.{
                    .{ .name = "gk_dmath", .module = fast_chain[indexOf("gk_dmath")] },
                    .{ .name = "gk_rng", .module = fast_chain[indexOf("gk_rng")] },
                },
            }),
        });
        const run_dmath_fast = b.addRunArtifact(dmath_fast);
        b.step("test-dmath-fast", "Run the dmath tests, vector functions included, in ReleaseFast").dependOn(&run_dmath_fast.step);
        test_all.dependOn(&run_dmath_fast.step);
    }

    const stb = b.dependency("stb", .{});
    const astcenc = astcEncoder(b);
    const host_anim = host_gabkit.import_table.get("gk_anim").?;
    const sprite_baker = b.addExecutable(.{
        .name = "gk-sprite-bake",
        .root_module = spriteBakeModule(b, stb, astcenc, host_anim, "main.zig", tool_optimize),
    }).getEmittedBin();
    b.addNamedLazyPath("gk-sprite-bake", sprite_baker);
    // The baker as a library for the target (the animation editor bakes in process), without astc-encoder.
    const sprite_lib = spriteBakeModule(b, stb, null, made[indexOf("gk_anim")], "lib.zig", optimize);
    sprite_lib.resolved_target = target;
    b.modules.put(b.allocator, "gk_sprite_bake", sprite_lib) catch @panic("OOM");
    if (as_root) {
        const sprite_run = b.addRunFile(sprite_baker);
        sprite_run.addPassthruArgs();
        sprite_run.has_side_effects = true;
        b.step("sprite-bake", "Run the sprite set baker").dependOn(&sprite_run.step);
        addSpriteBakeTests(b, stb, astcenc, sprite_baker, host_anim, test_all);
    }

    // Localization baker: Lokate GabKit-mode output -> a blob per locale, a Zig key module and a missing-cell report.
    // Its rich-text checks come from the UI package's std-only validation core, so it exists only in a full checkout.
    if (b.root.access(b.graph.io, "ui/src/text_api.zig", .{})) |_| {
        const text_api = b.addModule("gk_host_ui_text_api", .{
            .root_source_file = b.path("ui/src/text_api.zig"),
            .target = host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "gk_numfmt", .module = host_gabkit.import_table.get("gk_numfmt").? }},
        });
        const loc_baker_module = b.createModule(.{
            .root_source_file = b.path("tools/loc-bake/main.zig"),
            .target = host,
            .optimize = tool_optimize,
            .imports = &.{
                .{ .name = "gk_loc", .module = host_gabkit.import_table.get("gk_loc").? },
                .{ .name = "gk_ui_text_api", .module = text_api },
            },
        });
        const loc_baker = b.addExecutable(.{ .name = "gk-loc-bake", .root_module = loc_baker_module }).getEmittedBin();
        b.addNamedLazyPath("gk-loc-bake", loc_baker);
        // glTF baking needs cgltf and meshoptimizer, fetched only when asked for: on in this repository, off for a package
        // that depends on GabKit unless it passes `.mesh = true` (docs/3d.md "Libraries").
        const mesh_enabled = b.option(bool, "mesh", "Build the glTF mesh baker (fetches cgltf, meshoptimizer and ozz-animation; default: on when GabKit is the root package)") orelse as_root;
        addAssetBake(b, host_gabkit, stb, astcenc, host_anim, text_api, test_all, mesh_enabled, mobile, as_root);

        // A game that uses GabKit UI and bakes meshes passes `.mesh = true` to both packages; this builds one and fails if
        // the build ends up with two GabKit instances. Not part of `test`: it compiles the baker in its own cache.
        const mesh_consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test", "--summary", "all" });
        mesh_consumer.setCwd(b.path("tests/mesh-consumer"));
        mesh_consumer.has_side_effects = true;
        b.step("test-mesh-consumer", "Build a consumer of gabkit and gabkit_ui that bakes a glTF (one GabKit instance)").dependOn(&mesh_consumer.step);
        // A game that bakes an impostor set and draws it with the host's `gk_impostor` holds two GabKit instances; the manifest type must be one.
        const impostor_consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test", "--summary", "all" });
        impostor_consumer.setCwd(b.path("tests/impostor-consumer"));
        impostor_consumer.has_side_effects = true;
        b.step("test-impostor-consumer", "Build a game that bakes impostors with addImpostors and imports gk_impostor (one manifest type)").dependOn(&impostor_consumer.step);
        if (as_root) {
            const loc_run = b.addRunFile(loc_baker);
            loc_run.addPassthruArgs();
            loc_run.has_side_effects = true;
            b.step("loc-bake", "Run the localization baker: loc-bake -- SOURCE OUT [--fallback source|key] [--missing warn|error] [--pseudo] [--length] [--quiet]").dependOn(&loc_run.step);
            addLocBakeTests(b, loc_baker, text_api, host_gabkit.import_table.get("gk_loc").?, test_all);
        }
    } else |err| {
        if (err != error.FileNotFound) std.debug.panic("could not check ui/src/text_api.zig: {s}", .{@errorName(err)});
    }

    // Config baker: JSON/CSV sources -> GabKit config blobs.
    const bake_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("tools/bake/main.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{.{ .name = "gabkit", .module = host_gabkit }},
    };
    const bake = b.addExecutable(.{ .name = "gk-bake", .root_module = b.createModule(bake_options) });
    b.installArtifact(bake);
    const bake_run = b.addRunArtifact(bake);
    bake_run.addPassthruArgs();
    b.step("bake", "Run the config baker").dependOn(&bake_run.step);
    const gen_f32 = b.addRunArtifact(bake);
    gen_f32.addArg("constants");
    gen_f32.addFileArg(b.path("tools/bake/sample/constants.json"));
    const f32_source = gen_f32.addOutputFileArg("constants-f32.gen.zig");
    const f32_blob = gen_f32.addOutputFileArg("constants-f32.gkcn");
    gen_f32.addArg("--f32");
    const bake_test_module = b.createModule(bake_options);
    bake_test_module.addAnonymousImport("constants_f32", .{ .root_source_file = f32_source });
    bake_test_module.addAnonymousImport("constants_f32_blob", .{ .root_source_file = f32_blob });
    const bake_test = b.addRunArtifact(b.addTest(.{ .root_module = bake_test_module }));
    b.step("test-bake", "Run baker tests").dependOn(&bake_test.step);
    test_all.dependOn(&bake_test.step);

    // Bindings generator: walks the abi module and writes gabkit.h.
    const host_abi = abiModule(b, host, .Debug, true, false); // the runtime allocator is libc malloc
    const bindgen = b.addExecutable(.{
        .name = "gk-bindgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/bindgen/main.zig"),
            .target = host,
            .optimize = .Debug,
            .imports = &.{.{ .name = "gk_abi", .module = host_abi }},
        }),
    });
    const bindgen_run = b.addRunArtifact(bindgen);
    const out_dir = bindgen_run.addOutputDirectoryArg("bindings");
    b.getInstallStep().dependOn(&b.addInstallDirectory(.{
        .source_dir = out_dir,
        .install_dir = .prefix,
        .install_subdir = "bindings",
    }).step);
    b.step("bindings", "Generate gabkit.h into zig-out/bindings").dependOn(&b.addInstallDirectory(.{
        .source_dir = out_dir,
        .install_dir = .prefix,
        .install_subdir = "bindings",
    }).step);
    const bindgen_test = b.addRunArtifact(b.addTest(.{ .root_module = bindgen.root_module }));
    b.step("test-bindgen", "Run bindgen tests").dependOn(&bindgen_test.step);
    test_all.dependOn(&bindgen_test.step);

    // Cross-compiled libraries for mobile hosts: `zig build cross` builds them all into zig-out/cross/<dir>/.
    // `cross` is a compile check: nothing installs its output into a game (the C# hosts that used it are gone), so the
    // optimize mode -Dcross-optimize defaults to Debug, which also keeps every runtime safety check. Pass ReleaseSafe or
    // ReleaseFast for libraries to ship. Android links bionic through a generated --libc file that
    // points at the NDK sysroot at -Dandroid-api, because std's no-libc Linux path expects a `getauxval` from
    // executable startup code that a shared object does not have. The default is API 29: `gk_io` runs on
    // `std.Io.Threaded`, whose threadlocals give the .so a (13 byte) TLS segment, and bionic loads one from API 29
    // on; it also needs `arc4random_buf` (API 28). iOS output is a static archive, so nothing is linked here.
    const cross_optimize = b.option(std.builtin.Optimize, "cross-optimize", "Optimize mode for cross targets (default Debug: `cross` is a compile check)") orelse .debug;
    // Cross outputs are stripped by default (the symbols the host needs are the dynamic ones, which strip keeps);
    // -Dcross-strip=false keeps debug info for symbolication.
    const cross_strip = b.option(bool, "cross-strip", "Strip cross-compiled libraries (default true)") orelse true;
    const cross_all = b.step("cross", "Build GabKit and the SDL host for Android and iOS");
    if (b.isRoot()) {
        const host_cross = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "cross" });
        host_cross.addArgs(&.{
            b.fmt("-Dcross-optimize={s}", .{@tagName(cross_optimize)}),
            b.fmt("-Dcross-strip={s}", .{if (cross_strip) "true" else "false"}),
        });
        host_cross.setCwd(b.path("host"));
        host_cross.setEnvironmentVariable("ANDROID_NDK_HOME", ndk_root);
        cross_all.dependOn(&host_cross.step);
    }
    for (cross_targets) |ct| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = ct.triple }) catch @panic("bad cross target triple");
        const is_android = std.mem.find(u8, ct.triple, "android") != null;
        const lib = b.addLibrary(.{
            .linkage = ct.linkage,
            .name = "gabkit",
            .root_module = abiModule(b, b.resolveTargetQuery(query), cross_optimize, is_android, cross_strip),
        });
        if (is_android) {
            const libc_text = b.fmt(
                "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include/{1s}\ncrt_dir={0s}/usr/lib/{1s}/{2d}\n" ++
                    "cc_dir={0s}/usr/lib/{1s}/{2d}\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
                .{ sysroot, ct.triple, android_api },
            );
            lib.setLibCFile(b.addWriteFiles().add(b.fmt("{s}.libc", .{ct.triple}), libc_text));
        }
        const install = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{ct.dir}) } } });
        b.step(b.fmt("cross-{s}", .{ct.step}), b.fmt("Build libgabkit for {s}", .{ct.triple})).dependOn(&install.step);
        cross_all.dependOn(&install.step);
        // The skeletal animation runtime (ozz) for the same target, as a small library that calls it. iOS needs the SDK headers, so it
        // is built only with IOS_SDKROOT set.
        const is_ios_target = std.mem.find(u8, ct.triple, "ios") != null;
        if (anim3d_enabled and (!is_ios_target or mobile.ios_sdk != null)) if (b.lazyDependency("ozz_animation", .{})) |ozz_dep| {
            const probe = addAnim3dProbe(b, ozz_dep, b.resolveTargetQuery(query), cross_optimize, mobile, "gk_anim3d_probe", ct.linkage == .dynamic);
            const probe_install = b.addInstallArtifact(probe, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("cross/{s}", .{ct.dir}) } } });
            b.step(b.fmt("cross-anim3d-{s}", .{ct.step}), b.fmt("Build the gk_anim3d runtime (ozz) for {s}", .{ct.triple})).dependOn(&probe_install.step);
            cross_all.dependOn(&probe_install.step);
        };
    }

    // G3 third-party libraries (docs/3d.md "Libraries"): compile each for the build machine, Android arm64 and iOS arm64.
    // A build proof only; nothing here is part of `zig build cross` or `zig build test`.
    // Opt in with -Dcheck-3d-libs: declaring the steps fetches all four packages, so they are not defined by default.
    const check_3d = b.option(bool, "check-3d-libs", "Define the check-3d-libs steps (fetches cgltf, meshoptimizer, bc7enc_rdo and ozz-animation)") orelse false;
    if (as_root and check_3d) {
        const check_all = b.step("check-3d-libs", "Build cgltf, meshoptimizer, bc7enc_rdo and ozz-animation for Linux, Android arm64 and iOS arm64");
        const check_targets = [_]struct { name: []const u8, triple: []const u8 }{
            .{ .name = "linux-x86_64", .triple = "x86_64-linux-gnu" },
            .{ .name = "android-arm64", .triple = "aarch64-linux-android" },
            // No iOS SDK here (docs/host.md): iOS compiles only with IOS_SDKROOT set; macOS arm64 is the proxy that proves
            // the sources build on Apple's libc and libc++ ABI.
            .{ .name = "macos-arm64", .triple = "aarch64-macos" },
            .{ .name = "ios-arm64", .triple = "aarch64-ios.14.0" },
        };
        for (check_targets) |ct| {
            const step = b.step(b.fmt("check-3d-libs-{s}", .{ct.name}), b.fmt("Build the G3 libraries for {s}", .{ct.triple}));
            const query = std.Target.Query.parse(.{ .arch_os_abi = ct.triple }) catch @panic("bad check target triple");
            const lib_target = b.resolveTargetQuery(query);
            const is_ios = std.mem.find(u8, ct.triple, "ios") != null;
            if (is_ios and mobile.ios_sdk == null) {
                step.dependOn(&b.addFail("IOS_SDKROOT is not set: the iPhoneOS SDK supplies the C headers an iOS build needs (unverified on this machine)").step);
                continue; // left out of check-3d-libs so the aggregate passes without an SDK
            }
            const recipes = .{
                .{ "cgltf", "cgltf", libs3d.cgltf },
                .{ "meshoptimizer", "meshoptimizer", libs3d.meshoptimizer },
                .{ "bc7enc_rdo", "bc7enc_rdo", libs3d.bc7enc },
                .{ "ozz_animation", "ozz_animation", libs3d.ozz },
                // The G3-2 runtime (ozz base, sampling, blending, local-to-model, the C wrapper) and the bake-time builders.
                .{ "ozz_animation", "gk_ozz_runtime", libs3d.ozzRuntime },
                .{ "ozz_animation", "gk_ozz_offline", libs3d.ozzOfflineStandalone },
            };
            inline for (recipes) |r| {
                if (b.lazyDependency(r[0], .{})) |dep| {
                    const lib = r[2](b, dep, lib_target, .ReleaseSafe);
                    mobile.prepare(b, lib_target, lib, r[1]);
                    step.dependOn(&lib.step);
                }
            }
            check_all.dependOn(step);
        }
    }
}

/// The mobile SDKs a build may need: the Android NDK sysroot (with the API level its libc file targets) and the iPhoneOS SDK
/// (`IOS_SDKROOT`, null when unset).
const Mobile = struct {
    sysroot: []const u8,
    api: u32,
    ios_sdk: ?[]const u8,

    fn isMobile(target: std.Build.ResolvedTarget) bool {
        return target.result.abi.isAndroid() or target.result.os.tag == .ios;
    }

    fn androidTriple(m: Mobile, b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
        _ = m;
        return b.fmt("{s}-linux-{s}", .{ @tagName(target.result.cpu.arch), @tagName(target.result.abi) });
    }

    /// Makes a C or C++ static library, and every static library it links, compile for a mobile `target`: the NDK libc file for
    /// Android, the SDK's headers for iOS. A native target is left alone.
    fn prepare(m: Mobile, b: *std.Build, target: std.Build.ResolvedTarget, lib: *std.Build.Step.Compile, name: []const u8) void {
        const triple = m.androidTriple(b, target);
        const libc_file: ?std.Build.LazyPath = if (target.result.abi.isAndroid()) b.addWriteFiles().add(b.fmt("{s}-{s}.libc", .{ name, triple }), b.fmt(
            "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include/{1s}\ncrt_dir={0s}/usr/lib/{1s}/{2d}\n" ++
                "cc_dir={0s}/usr/lib/{1s}/{2d}\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
            .{ m.sysroot, triple, m.api },
        )) else null;
        const is_ios = target.result.os.tag == .ios;
        m.prepareOne(lib, libc_file, is_ios);
        for (lib.root_module.link_objects.items) |lo| switch (lo) {
            .other_step => |dep_lib| m.prepareOne(dep_lib, libc_file, is_ios),
            else => {},
        };
    }

    fn prepareOne(m: Mobile, lib: *std.Build.Step.Compile, libc_file: ?std.Build.LazyPath, is_ios: bool) void {
        if (libc_file) |f| lib.setLibCFile(f);
        if (is_ios) if (m.ios_sdk) |sdk| lib.root_module.addSystemIncludePath(.{ .cwd_relative = lib.step.owner.pathJoin(&.{ sdk, "usr", "include" }) });
    }

    /// The C headers of a mobile target for a translate-c step.
    fn addTranslateHeaders(m: Mobile, b: *std.Build, target: std.Build.ResolvedTarget, translate: *std.Build.Step.TranslateC) void {
        if (target.result.abi.isAndroid()) {
            translate.defineCMacro("_FORTIFY_SOURCE", "0");
            translate.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ m.sysroot, m.androidTriple(b, target) }) });
            translate.addSystemIncludePath(.{ .cwd_relative = b.fmt("{s}/usr/include", .{m.sysroot}) });
        } else if (target.result.os.tag == .ios) {
            if (m.ios_sdk) |sdk| translate.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "include" }) });
        }
    }
};

/// The C side of `gk_anim3d` for `target`: the ozz runtime library (with the mobile libc and headers when `target` is mobile)
/// and the module that translates `gk_ozz.h` and links it. `lib` is shared with the offline builders so a program holds one ozz.
fn anim3dRuntimeC(b: *std.Build, ozz_dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mobile: Mobile) struct { module: *std.Build.Module, lib: *std.Build.Step.Compile } {
    const translate = b.addTranslateC(.{ .root_source_file = b.path("src/anim3d/c/gk_ozz.h"), .target = target, .optimize = optimize, .link_libc = true });
    mobile.addTranslateHeaders(b, target, translate);
    const lib = libs3d.ozzRuntime(b, ozz_dep, target, optimize);
    mobile.prepare(b, target, lib, "gk_ozz_runtime");
    const module = translate.createModule();
    module.linkLibrary(lib);
    return .{ .module = module, .lib = lib };
}

/// `gk_anim3d` for a mobile `target`, as a fresh module (the registered one is for the build's own target) over a static
/// library with one exported function: proves the Zig and C++ sides compile and link for Android and iOS. The consumer's own
/// artifact still needs its libc file (`zig build cross`'s probe shows how).
fn addAnim3dProbe(b: *std.Build, ozz_dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mobile: Mobile, name: []const u8, dynamic: bool) *std.Build.Step.Compile {
    const rt = anim3dRuntimeC(b, ozz_dep, target, optimize, mobile);
    const gkan = b.createModule(.{ .root_source_file = b.path("src/anim3d/gkan.zig"), .target = target, .optimize = optimize });
    const mesh = b.createModule(.{ .root_source_file = b.path("src/mesh/root.zig"), .target = target, .optimize = optimize });
    const anim3d = b.createModule(.{
        .root_source_file = b.path("src/anim3d/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "gk_gkan", .module = gkan }, .{ .name = "gk_mesh", .module = mesh }, .{ .name = "gk_ozz", .module = rt.module } },
    });
    const root = b.createModule(.{
        .root_source_file = b.path("src/anim3d/probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gk_anim3d", .module = anim3d }},
    });
    const lib = b.addLibrary(.{ .linkage = if (dynamic) .dynamic else .static, .name = name, .root_module = root });
    mobile.prepare(b, target, lib, name);
    return lib;
}

/// `gk_anim3d` and its tests. The C++ side (ozz plus `src/anim3d/c`) is built for `target`; the tests also link the offline
/// builders, because they author rigs with hand-computed keys.
fn addAnim3d(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, mobile: Mobile, made: *const [mods.len]*std.Build.Module, test_all: *std.Build.Step, as_root: bool) void {
    const ozz_dep = b.lazyDependency("ozz_animation", .{}) orelse return;
    const rt = anim3dRuntimeC(b, ozz_dep, target, optimize, mobile);
    const runtime_c = rt.module;
    const anim3d = b.addModule("gk_anim3d", .{
        .root_source_file = b.path("src/anim3d/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_gkan", .module = made[indexOf("gk_gkan")] },
            .{ .name = "gk_mesh", .module = made[indexOf("gk_mesh")] },
            .{ .name = "gk_ozz", .module = runtime_c },
        },
    });
    if (!as_root) return;
    const offline_c = b.addTranslateC(.{ .root_source_file = b.path("tools/asset-bake/ozz_offline.h"), .target = target, .optimize = optimize, .link_libc = true }).createModule();
    offline_c.linkLibrary(libs3d.ozzOffline(b, ozz_dep, target, optimize, rt.lib));
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/anim3d/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_anim3d", .module = anim3d },
            .{ .name = "gk_gkan", .module = made[indexOf("gk_gkan")] },
            .{ .name = "gk_mesh", .module = made[indexOf("gk_mesh")] },
            .{ .name = "gk_ozz", .module = runtime_c },
            .{ .name = "ozz_offline", .module = offline_c },
        },
    }) }));
    b.step("test-anim3d", "Run the gk_anim3d runtime tests (ozz-animation)").dependOn(&tests.step);
    test_all.dependOn(&tests.step);
}

const CrossTarget = struct {
    step: []const u8,
    triple: []const u8,
    linkage: std.builtin.LinkMode,
    /// Install subdirectory under zig-out/cross; Android names match the APK ABI directories.
    dir: []const u8,
};

const cross_targets = [_]CrossTarget{
    .{ .step = "android-arm64", .triple = "aarch64-linux-android", .linkage = .dynamic, .dir = "android/arm64-v8a" },
    .{ .step = "android-x86_64", .triple = "x86_64-linux-android", .linkage = .dynamic, .dir = "android/x86_64" },
    .{ .step = "ios-arm64", .triple = "aarch64-ios.14.0", .linkage = .static, .dir = "ios/arm64" },
    .{ .step = "ios-sim-arm64", .triple = "aarch64-ios.14.0-simulator", .linkage = .static, .dir = "ios-simulator/arm64" },
};

/// The abi root module with a private copy of the whole subsystem graph for `target`, so one build can hold
/// several targets side by side.
fn abiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, link_libc: bool, strip: bool) *std.Build.Module {
    const strip_opt: ?bool = if (strip) true else null;
    var made: [mods.len]*std.Build.Module = undefined;
    const gabkit = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize, .strip = strip_opt });
    for (mods, 0..) |m, i| {
        const mod = b.createModule(.{ .root_source_file = b.path(m.path), .target = target, .optimize = optimize, .strip = strip_opt });
        for (m.deps) |d| mod.addImport(d, made[indexOf(d)]);
        made[i] = mod;
        gabkit.addImport(m.name, mod);
    }
    const abi = b.createModule(.{ .root_source_file = b.path("src/abi/root.zig"), .target = target, .optimize = optimize, .link_libc = if (link_libc) true else null, .strip = strip_opt });
    abi.addImport("gabkit", gabkit);
    for (mods, 0..) |m, i| abi.addImport(m.name, made[i]);
    return abi;
}

/// ASTC block footprints the baker can encode; all square.
pub const AstcBlock = enum { @"4x4", @"5x5", @"6x6", @"8x8" };

pub const SpriteSetOptions = struct {
    name: []const u8,
    /// Directory containing the sidecar, PNG frames or sheet, and JSON descriptor.
    source: std.Build.LazyPath,
    format: enum { png, caelus, aseprite } = .png,
    manifest: ?[]const u8 = null,
    descriptor: []const u8 = "sheet.json",
    image: ?[]const u8 = null,
    page_size: u16 = 2048,
    padding: u16 = 1,
    premultiply: bool = true,
    /// Bake at this fraction of source size. Null uses the manifest or 1.
    scale: ?f64 = null,
    /// Exact N/D spelling. Takes precedence over the decimal scale.
    scale_ratio: ?[]const u8 = null,
    /// Declares the exact number of individually addressable output paths. Null
    /// allows any count and leaves the pages accessed via the output directory.
    page_count: ?usize = 1,
    /// Also bake GPU-compressed `<name>-<i>.astc` pages (same dimensions as the PNGs, tiles aligned to whole
    /// blocks). Null bakes PNG pages only.
    astc: ?AstcBlock = null,
};

pub const BakedSpriteSet = struct {
    blob: std.Build.LazyPath,
    pages: []std.Build.LazyPath,
    /// The `.astc` pages: empty unless `astc` is set, then like `pages`.
    astc_pages: []std.Build.LazyPath,
    zig_module: *std.Build.Module,
    directory: std.Build.LazyPath,
};

pub fn addSpriteSet(b: *std.Build, dep: *std.Build.Dependency, options: SpriteSetOptions) BakedSpriteSet {
    return runSpriteBake(b, dep.namedLazyPath("gk-sprite-bake"), dep.module("gk_anim"), options);
}

fn runSpriteBake(b: *std.Build, baker: std.Build.LazyPath, anim: *std.Build.Module, options: SpriteSetOptions) BakedSpriteSet {
    const run = b.addRunFile(baker);
    run.addArg(options.name);
    // Run hashes directory arguments by path. Snapshot files so edits and wildcard
    // membership changes produce a different input path.
    const snapshot = b.addWriteFiles().addCopyDirectory(options.source, "sources", .{});
    run.addDirectoryArg2(snapshot, .{ .make_absolute = true });
    const output = run.addOutputDirectoryArg2("sprite-set", .{});
    run.addArgs(&.{
        "--format",     @tagName(options.format),
        "--descriptor", options.descriptor,
        "--page-size",  b.fmt("{d}", .{options.page_size}),
        "--padding",    b.fmt("{d}", .{options.padding}),
    });
    if (options.manifest) |manifest| run.addArgs(&.{ "--manifest", manifest });
    if (options.scale_ratio) |ratio| {
        run.addArgs(&.{ "--scale", ratio });
    } else if (options.scale) |scale| {
        run.addArgs(&.{ "--scale", b.fmt("{e}", .{scale}) });
    }
    if (!options.premultiply) run.addArg("--straight");
    if (options.image) |image| run.addArgs(&.{ "--image", image });
    if (options.astc) |block| run.addArgs(&.{ "--astc", @tagName(block) });
    if (options.page_count) |count| run.addArgs(&.{ "--page-count", b.fmt("{d}", .{count}) });

    const pages = b.allocator.alloc(std.Build.LazyPath, options.page_count orelse 0) catch @panic("OOM");
    for (pages, 0..) |*page, i| page.* = output.path(b, b.fmt("{s}-{d}.png", .{ options.name, i }));
    const astc_pages = b.allocator.alloc(std.Build.LazyPath, if (options.astc != null) pages.len else 0) catch @panic("OOM");
    for (astc_pages, 0..) |*page, i| page.* = output.path(b, b.fmt("{s}-{d}.astc", .{ options.name, i }));
    return .{
        .blob = output.path(b, b.fmt("{s}.gkss", .{options.name})),
        .pages = pages,
        .astc_pages = astc_pages,
        .zig_module = b.createModule(.{
            .root_source_file = output.path(b, b.fmt("{s}.zig", .{options.name})),
            .imports = &.{.{ .name = "gk_anim", .module = anim }},
        }),
        .directory = output,
    };
}

pub const ImpostorSetOptions = struct {
    /// Names the files and the generated module.
    name: []const u8,
    /// A directory with the glTF model and the files it names (buffers, textures). It is copied, so an edit of any of them rebakes.
    source: std.Build.LazyPath,
    /// The model's path inside `source`.
    model: []const u8,
    /// The clips to capture as `name[:frames[:once|loop]]`. Empty: every clip of the model.
    clips: []const []const u8 = &.{},
    /// Frames a clip gets when it names no count.
    frames: u32 = 8,
    /// How many directions the model is captured from, turned evenly about the up axis.
    directions: u32 = 8,
    /// The game camera's angle down from the horizon, in degrees.
    pitch_degrees: f32 = 35,
    pixels_per_metre: f32 = 24,
    /// The model's size as the game places it.
    scale: f32 = 1,
    /// Bake the normal texture too (per-pixel lighting). False: colour only.
    normals: bool = true,
    /// The model has glowing (emissive) parts: bake them to `name-emission.png`, a separate texture the runtime adds after the lighting, so the glow stays
    /// lit at night. The file is written even when the model glows nowhere (black). False: the glow is added to the albedo and takes the lighting.
    emission: bool = false,
    /// The coverage a texel needs to stay in the card, 0 to 0.5. 0.5 loses thin parts.
    alpha_cut: f32 = 0.25,
    /// Samples per texel along each axis, for smooth edges.
    supersample: u32 = 4,
    /// Width of each atlas texture in texels.
    atlas_width: u32 = 1024,
    /// The rate the model's animation is sampled at. Null: 30, or what the model's own `.import.zon` says.
    vat_fps: ?u32 = null,
    /// The game's `gk_impostor` module (`host_dep.module("gk_impostor")`): the generated module takes its `Layout` type from it, so the game never holds
    /// two copies of the manifest types, whichever GabKit instances its dependencies resolve to.
    runtime: *std.Build.Module,
    /// Also write plain lit frames and a `sprites.anim.zon` (`frames`), the folder `addSpriteSet` takes.
    sprite_frames: bool = false,
};

pub const BakedImpostorSet = struct {
    /// Everything the baker wrote: the PNGs, `name.zon` and `name.zig`.
    directory: std.Build.LazyPath,
    /// The colour atlas, `name-color.png`.
    color: std.Build.LazyPath,
    /// The normal atlas, `name-normal.png`. Null when `normals` is false.
    normal: ?std.Build.LazyPath,
    /// The emission atlas, `name-emission.png`. Null unless `emission` is set.
    emission: ?std.Build.LazyPath,
    /// The manifest, `name.zon` (docs/formats/impostor.md).
    manifest: std.Build.LazyPath,
    /// `@import` of the typed clip ids (`Clip`) and the manifest (`layout`), a `gk_impostor_layout.Layout` constant.
    zig_module: *std.Build.Module,
    /// The folder of plain frames, when `sprite_frames` is set.
    frames: ?std.Build.LazyPath,
};

/// Bakes a model into an impostor set with `impostor-bake` (docs/impostors.md). The PNGs and the manifest are for the game to load with
/// `gk_impostor`; `zig_module` is the typed view of the manifest, written against `options.runtime`.
pub fn addImpostors(b: *std.Build, dep: *std.Build.Dependency, options: ImpostorSetOptions) BakedImpostorSet {
    const run = b.addRunFile(dep.namedLazyPath("gk-impostor-bake"));
    const snapshot = b.addWriteFiles().addCopyDirectory(options.source, "sources", .{});
    run.addArg(options.model);
    run.addArg("--source");
    run.addDirectoryArg2(snapshot, .{ .make_absolute = true });
    run.addArgs(&.{ "--name", options.name });
    run.addArg("--out");
    const output = run.addOutputDirectoryArg2("impostor-set", .{});
    run.addArg("--work");
    _ = run.addOutputDirectoryArg2("impostor-work", .{});
    for (options.clips) |clip| run.addArgs(&.{ "--clip", clip });
    run.addArgs(&.{
        "--frames",      b.fmt("{d}", .{options.frames}),
        "--directions",  b.fmt("{d}", .{options.directions}),
        "--pitch",       b.fmt("{d}", .{options.pitch_degrees}),
        "--ppm",         b.fmt("{d}", .{options.pixels_per_metre}),
        "--scale",       b.fmt("{d}", .{options.scale}),
        "--alpha-cut",   b.fmt("{d}", .{options.alpha_cut}),
        "--supersample", b.fmt("{d}", .{options.supersample}),
        "--atlas-width", b.fmt("{d}", .{options.atlas_width}),
    });
    if (options.vat_fps) |fps| run.addArgs(&.{ "--vat-fps", b.fmt("{d}", .{fps}) });
    if (!options.normals) run.addArg("--no-normals");
    run.addArg(if (options.emission) "--emission" else "--no-emission");
    var frames: ?std.Build.LazyPath = null;
    if (options.sprite_frames) {
        run.addArg("--sprite-frames");
        frames = run.addOutputDirectoryArg2("impostor-frames", .{});
    }
    return .{
        .directory = output,
        .color = output.path(b, b.fmt("{s}-color.png", .{options.name})),
        .normal = if (options.normals) output.path(b, b.fmt("{s}-normal.png", .{options.name})) else null,
        .emission = if (options.emission) output.path(b, b.fmt("{s}-emission.png", .{options.name})) else null,
        .manifest = output.path(b, b.fmt("{s}.zon", .{options.name})),
        .zig_module = b.createModule(.{
            .root_source_file = output.path(b, b.fmt("{s}.zig", .{options.name})),
            .imports = &.{.{ .name = "gk_impostor", .module = options.runtime }},
        }),
        .frames = frames,
    };
}

pub const LocCatalogOptions = struct {
    /// Lokate's GabKit-mode output: languages.json, <Table>.csv, dynamic.json, styles.json, <Table>.links.json.
    source: std.Build.LazyPath,
    /// What a missing translation shows: the source-language text or `#Table.key`.
    fallback: enum { source, key } = .source,
    /// Whether missing translation cells fail the build.
    missing: enum { warn, err } = .warn,
    /// Also bake a `pseudo` locale (accented Latin, +35% length) for layout checks.
    pseudo: bool = false,
    /// Also bake a `length` locale (the source text padded by 35%, no accents) to check a layout against longer translations.
    length: bool = false,
    /// Print nothing on success: warnings (missing cells) go only to `missing.txt`, so a good bake does not show up
    /// as a noisy build step. Errors always print.
    quiet: bool = true,
};

pub const BakedLocCatalog = struct {
    /// Holds `<locale>.gkloc`, `loc.zig` and `missing.txt`.
    directory: std.Build.LazyPath,
    /// The generated key enums and locale list; imports `gk_loc`.
    zig_module: *std.Build.Module,
    /// One line per missing cell: table, key, locale.
    report: std.Build.LazyPath,

    /// The blob of one locale code, as listed in languages.json (or `pseudo`, `length`).
    pub fn blob(self: BakedLocCatalog, b: *std.Build, code: []const u8) std.Build.LazyPath {
        return self.directory.path(b, b.fmt("{s}.gkloc", .{code}));
    }
};

pub fn addLocCatalog(b: *std.Build, dep: *std.Build.Dependency, options: LocCatalogOptions) BakedLocCatalog {
    return runLocBake(b, dep.namedLazyPath("gk-loc-bake"), dep.module("gk_loc"), options);
}

fn runLocBake(b: *std.Build, baker: std.Build.LazyPath, loc: *std.Build.Module, options: LocCatalogOptions) BakedLocCatalog {
    const run = b.addRunFile(baker);
    // Snapshot the sources: Run hashes directory arguments by path, and edits must change it.
    const snapshot = b.addWriteFiles().addCopyDirectory(options.source, "sources", .{});
    run.addDirectoryArg2(snapshot, .{ .make_absolute = true });
    const output = run.addOutputDirectoryArg2("loc", .{});
    run.addArgs(&.{ "--fallback", @tagName(options.fallback), "--missing", if (options.missing == .err) "error" else "warn" });
    if (options.pseudo) run.addArg("--pseudo");
    if (options.length) run.addArg("--length");
    if (options.quiet) run.addArg("--quiet");
    return .{
        .directory = output,
        .zig_module = b.createModule(.{
            .root_source_file = output.path(b, "loc.zig"),
            .imports = &.{.{ .name = "gk_loc", .module = loc }},
        }),
        .report = output.path(b, "missing.txt"),
    };
}

fn addLocBakeTests(b: *std.Build, baker: std.Build.LazyPath, text_api: *std.Build.Module, loc: *std.Build.Module, test_all: *std.Build.Step) void {
    const fixture = b.path("tests/fixtures/loc/src");
    const test_mod = b.createModule(.{
        .root_source_file = b.path("tools/loc-bake/tests.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{ .{ .name = "gk_loc", .module = loc }, .{ .name = "gk_ui_text_api", .module = text_api } },
    });
    const sources = [_][]const u8{ "languages.json", "styles.json", "dynamic.json", "UI.csv", "Combat.csv", "UI.links.json" };
    for (sources) |name| test_mod.addAnonymousImport(b.fmt("fixture/{s}", .{name}), .{ .root_source_file = fixture.path(b, name) });
    const goldens = [_][]const u8{ "en.gkloc", "vi-VN.gkloc", "ja.gkloc", "pseudo.gkloc", "loc.zig", "missing.txt" };
    for (goldens) |name| test_mod.addAnonymousImport(b.fmt("golden/{s}", .{name}), .{ .root_source_file = b.path(b.fmt("tests/fixtures/loc/golden/{s}", .{name})) });
    const unit = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));

    // End to end through the CLI, with every option.
    const baked = runLocBake(b, baker, loc, .{ .source = fixture, .fallback = .source, .pseudo = true });
    const baked_key = runLocBake(b, baker, loc, .{ .source = fixture, .fallback = .key });
    const strict = b.addRunFile(baker);
    strict.addDirectoryArg2(fixture, .{ .make_absolute = true });
    _ = strict.addOutputDirectoryArg2("strict", .{});
    strict.addArgs(&.{ "--missing", "error" });
    strict.expectExitCode(1);
    strict.expectStdErrMatch("missing translation cell");

    // The generated module must compile with the runtime.
    const gen_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/loc-bake/generated_test.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
        .imports = &.{ .{ .name = "gk_loc", .module = loc }, .{ .name = "baked", .module = baked.zig_module }, .{ .name = "baked_key", .module = baked_key.zig_module } },
    }) });
    gen_test.root_module.addAnonymousImport("blob_en", .{ .root_source_file = baked.blob(b, "en") });
    gen_test.root_module.addAnonymousImport("blob_vi", .{ .root_source_file = baked.blob(b, "vi-VN") });
    gen_test.root_module.addAnonymousImport("blob_ja", .{ .root_source_file = baked.blob(b, "ja") });
    gen_test.root_module.addAnonymousImport("blob_pseudo", .{ .root_source_file = baked.blob(b, "pseudo") });
    gen_test.root_module.addAnonymousImport("blob_key_vi", .{ .root_source_file = baked_key.blob(b, "vi-VN") });
    // Table and key names that look like the generated module's own locals must still compile.
    const clash = runLocBake(b, baker, loc, .{ .source = b.path("tests/fixtures/loc/clash") });
    gen_test.root_module.addImport("clash", clash.zig_module);
    gen_test.root_module.addAnonymousImport("blob_clash_vi", .{ .root_source_file = clash.blob(b, "vi") });
    // Plural keys: the typed accessors, and the blobs of a language with one, three and five forms.
    const plural = runLocBake(b, baker, loc, .{ .source = b.path("tests/fixtures/loc/plural") });
    gen_test.root_module.addImport("baked_plural", plural.zig_module);
    for ([_][]const u8{ "en", "ru", "ja" }) |code| gen_test.root_module.addAnonymousImport(b.fmt("blob_plural_{s}", .{code}), .{ .root_source_file = plural.blob(b, code) });
    const gen_run = b.addRunArtifact(gen_test);

    // Regenerate the committed goldens after an intentional format or fixture change.
    const update = b.addUpdateSourceFiles();
    for (goldens) |name| update.addCopyFileToSource(baked.directory.path(b, name), b.fmt("tests/fixtures/loc/golden/{s}", .{name}));
    b.step("loc-golden", "Regenerate tests/fixtures/loc/golden from the fixture").dependOn(&update.step);

    const loc_step = b.top_level_steps.get("test-loc").?;
    for ([_]*std.Build.Step{ &unit.step, &gen_run.step, &strict.step }) |dep_step| {
        loc_step.step.dependOn(dep_step);
        test_all.dependOn(dep_step);
    }
}

/// astc-encoder 5.7.1's core library (Apache-2.0, vendored in tools/sprite-bake/astcenc; no CLI) with its C header translated as module `astcenc`. Always ReleaseSafe: even
/// the Debug test build would crawl through a Debug encoder.
const AstcEncoder = struct { lib: *std.Build.Step.Compile, header: *std.Build.Module };

fn astcEncoder(b: *std.Build) AstcEncoder {
    const target = b.graph.host;
    const cpu = target.result.cpu;
    // Define sets from Source/cmake_core.cmake. Zig passes the target's CPU features to the compiler, so each set
    // matches what the compiler may emit.
    const none = [_][]const u8{ "-DASTCENC_NEON=0", "-DASTCENC_SVE=0", "-DASTCENC_SSE=0", "-DASTCENC_AVX=0", "-DASTCENC_POPCNT=0", "-DASTCENC_F16C=0" };
    const sse41 = [_][]const u8{ "-DASTCENC_NEON=0", "-DASTCENC_SVE=0", "-DASTCENC_SSE=41", "-DASTCENC_AVX=0", "-DASTCENC_POPCNT=1", "-DASTCENC_F16C=0", "-DASTCENC_X86_GATHERS=0" };
    const avx2 = [_][]const u8{ "-DASTCENC_NEON=0", "-DASTCENC_SVE=0", "-DASTCENC_SSE=41", "-DASTCENC_AVX=2", "-DASTCENC_POPCNT=1", "-DASTCENC_F16C=1", "-DASTCENC_X86_GATHERS=0" };
    const neon = [_][]const u8{ "-DASTCENC_NEON=1", "-DASTCENC_SVE=0", "-DASTCENC_SSE=0", "-DASTCENC_AVX=0", "-DASTCENC_POPCNT=0", "-DASTCENC_F16C=0" };
    const simd: []const []const u8 = switch (cpu.arch) {
        .x86_64 => if (!cpu.has(.x86, .sse4_1) or !cpu.has(.x86, .popcnt)) &none else if (cpu.has(.x86, .avx2) and cpu.has(.x86, .f16c)) &avx2 else &sse41,
        .aarch64 => &neon,
        else => &none,
    };
    // Invariance is astcenc's default (ASTCENC_NO_INVARIANCE is never defined), and the contract setting keeps FMA
    // fusion from varying the output between machines.
    const common = [_][]const u8{ "-std=c++14", "-ffp-contract=off", "-fno-math-errno" };
    const mod = b.createModule(.{ .target = target, .optimize = .ReleaseSafe, .link_libcpp = true });
    mod.addCSourceFiles(.{
        .root = b.path("tools/sprite-bake/astcenc"),
        .files = &.{
            "astcenc_averages_and_directions.cpp",     "astcenc_block_sizes.cpp",
            "astcenc_color_quantize.cpp",              "astcenc_color_unquantize.cpp",
            "astcenc_compress_symbolic.cpp",           "astcenc_compute_variance.cpp",
            "astcenc_decompress_symbolic.cpp",         "astcenc_diagnostic_trace.cpp",
            "astcenc_entry.cpp",                       "astcenc_find_best_partitioning.cpp",
            "astcenc_ideal_endpoints_and_weights.cpp", "astcenc_image.cpp",
            "astcenc_integer_sequence.cpp",            "astcenc_mathlib.cpp",
            "astcenc_mathlib_softfloat.cpp",           "astcenc_partition_tables.cpp",
            "astcenc_percentile_tables.cpp",           "astcenc_pick_best_endpoint_format.cpp",
            "astcenc_quantization.cpp",                "astcenc_symbolic_physical.cpp",
            "astcenc_weight_align.cpp",                "astcenc_weight_quant_xfer_tables.cpp",
        },
        .flags = std.mem.concat(b.allocator, []const u8, &.{ &common, simd }) catch @panic("OOM"),
    });
    const lib = b.addLibrary(.{ .linkage = .static, .name = "astcenc", .root_module = mod });
    const header = b.addTranslateC(.{ .root_source_file = b.path("tools/sprite-bake/astcenc/astcenc.h"), .target = target, .optimize = .ReleaseSafe });
    return .{ .lib = lib, .header = header.createModule() };
}

fn spriteBakeModule(b: *std.Build, stb: *std.Build.Dependency, astcenc: ?AstcEncoder, anim: *std.Build.Module, file: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(b.fmt("tools/sprite-bake/{s}", .{file})),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gk_anim", .module = anim }},
    });
    mod.addIncludePath(stb.path("."));
    mod.addCSourceFile(.{ .file = b.path("tools/sprite-bake/png.c"), .flags = &.{} });
    const options = b.addOptions();
    options.addOption(bool, "astc", astcenc != null);
    mod.addOptions("sprite_bake_options", options);
    if (astcenc) |astc| {
        mod.link_libcpp = true;
        mod.linkLibrary(astc.lib);
        mod.addImport("astcenc", astc.header);
    }
    return mod;
}

fn addSpriteBakeTests(b: *std.Build, stb: *std.Build.Dependency, astcenc: AstcEncoder, baker: std.Build.LazyPath, anim: *std.Build.Module, test_all: *std.Build.Step) void {
    const generate = b.addRunArtifact(b.addExecutable(.{
        .name = "sprite-fixtures",
        .root_module = spriteBakeModule(b, stb, null, anim, "generate-fixtures.zig", .Debug),
    }));
    const inputs = generate.addOutputDirectoryArg2("fixtures", .{});
    const example = SpriteSetOptions{ .name = "example", .source = inputs.path(b, "png") };
    const baked = runSpriteBake(b, baker, anim, example);
    var multipage = example;
    multipage.page_size = 5;
    multipage.page_count = 2;
    const pages = runSpriteBake(b, baker, anim, multipage);
    var caelus_options: SpriteSetOptions = .{
        .name = "caelus",
        .source = inputs.path(b, "caelus"),
        .format = .caelus,
        .premultiply = false,
        .scale = 1,
    };
    const caelus = runSpriteBake(b, baker, anim, caelus_options);
    caelus_options.scale = null;
    const caelus_scaled = runSpriteBake(b, baker, anim, caelus_options);
    var aseprite_options: SpriteSetOptions = .{
        .name = "aseprite",
        .source = inputs.path(b, "aseprite"),
        .format = .aseprite,
    };
    const aseprite = runSpriteBake(b, baker, anim, aseprite_options);
    aseprite_options.scale_ratio = "1/2";
    const aseprite_scaled = runSpriteBake(b, baker, anim, aseprite_options);
    const test_mod = spriteBakeModule(b, stb, astcenc, anim, "tests.zig", .Debug);
    for ([_]AstcBlock{ .@"4x4", .@"6x6" }) |block| {
        var astc_options = example;
        astc_options.astc = block;
        const set = runSpriteBake(b, baker, anim, astc_options);
        test_mod.addAnonymousImport(b.fmt("example_astc{c}_blob", .{@tagName(block)[0]}), .{ .root_source_file = set.blob });
        test_mod.addAnonymousImport(b.fmt("example_astc{c}_png", .{@tagName(block)[0]}), .{ .root_source_file = set.pages[0] });
        test_mod.addAnonymousImport(b.fmt("example_astc{c}_astc", .{@tagName(block)[0]}), .{ .root_source_file = set.astc_pages[0] });
        test_mod.addImport(b.fmt("example_astc{c}", .{@tagName(block)[0]}), set.zig_module);
    }
    for ([_]struct { name: []const u8, set: BakedSpriteSet }{
        .{ .name = "example", .set = baked },
        .{ .name = "caelus", .set = caelus },
        .{ .name = "aseprite", .set = aseprite },
        .{ .name = "caelus_scaled", .set = caelus_scaled },
        .{ .name = "aseprite_scaled", .set = aseprite_scaled },
    }) |fixture| {
        test_mod.addAnonymousImport(b.fmt("{s}_blob", .{fixture.name}), .{ .root_source_file = fixture.set.blob });
        test_mod.addAnonymousImport(b.fmt("{s}_page", .{fixture.name}), .{ .root_source_file = fixture.set.pages[0] });
        test_mod.addImport(fixture.name, fixture.set.zig_module);
    }
    test_mod.addAnonymousImport("multipage_blob", .{ .root_source_file = pages.blob });
    for (pages.pages, 0..) |page, i| {
        test_mod.addAnonymousImport(b.fmt("multipage_page_{d}", .{i}), .{ .root_source_file = page });
    }
    const run = b.addRunArtifact(b.addTest(.{ .root_module = test_mod }));
    const bad_astc = b.addRunFile(baker);
    bad_astc.addArgs(&.{ "bad", "in", "out", "--astc", "7x7" });
    bad_astc.expectExitCode(1);
    bad_astc.expectStdErrMatch("4x4, 5x5, 6x6, 8x8");
    const sprite_test = b.step("test-sprite-bake", "Run sprite baker and importer tests");
    for ([_]*std.Build.Step{ &run.step, &bad_astc.step }) |dep_step| {
        sprite_test.dependOn(dep_step);
        test_all.dependOn(dep_step);
    }

    const step = b.step("sprite-example", "Install the generated example sprite set and its source frames");
    for ([_]struct { source: std.Build.LazyPath, subdir: []const u8 }{
        .{ .source = example.source, .subdir = "sprite-example/source" },
        .{ .source = baked.directory, .subdir = "sprite-example/baked" },
    }) |dir| {
        step.dependOn(&b.addInstallDirectory(.{
            .source_dir = dir.source,
            .install_dir = .prefix,
            .install_subdir = dir.subdir,
        }).step);
    }
}

// --- asset baker -------------------------------------------------------------------------------------------------

pub const AssetsOptions = struct {
    /// The asset root (docs/assets.md): folders of textures, audio, sprite sets, configs, loc catalogs and UI bundles.
    source: std.Build.LazyPath,
    /// Packs that must exist. Documents which packs the game loads; a pack with no assets fails the bake.
    packs: []const []const u8 = &.{},
    /// Names this asset root's incremental cache under the build's local cache (`asset-bake/<cache_name>`, wherever
    /// `--cache-dir` or `ZIG_LOCAL_CACHE_DIR` put it). Default: a hash identifying `source` (owning package and path, or the generated-file index). Each `addAssets` call in one build
    /// needs its own (two roots sharing a cache would prune each other's objects). A call that repeats an earlier call's
    /// cache name with the same `source`, `packs`, `ui_bake`, `glyph_bake` and baker (the same `baker`, or the default baker of the same
    /// core package with the same options apart from `target` and `optimize`) shares that call's bake, so `addGame`'s
    /// `create_game` can call `addAssets` once per profile; the repeat with different settings is a build error.
    /// A generated `source` (the output of another build step) is identified by its position in this build graph, which
    /// changes whenever steps are added or reordered before it: the default name then changes, the cache starts cold and
    /// the old cache directory is left behind unpruned. Pass `.cache_name` explicitly for a generated source.
    cache_name: ?[]const u8 = null,
    /// The `ui-bake` executable, needed only when the root holds `*.ui` folders (the gabkit_ui package names it
    /// `ui-bake`).
    ui_bake: ?std.Build.LazyPath = null,
    /// The `ui-glyph-bake` executable, needed only when a `*.ui` folder sets `.glyphs` (one glyph atlas pack per locale,
    /// docs/text.md#baked-glyph-atlases).
    glyph_bake: ?std.Build.LazyPath = null,
    /// Extra imports of the generated module, for generated sources that need them (a UI bundle's bindings import
    /// `gk_ui`).
    imports: []const std.Build.Module.Import = &.{},
    /// A game's own baker executable (built around `gk_asset_bake` with its config schemas) instead of `gk-asset-bake`.
    baker: ?std.Build.LazyPath = null,
    /// The game's scene types file (docs/scene.md "Game components"): it declares `pub const components = .{ .prop = Prop }`
    /// and may import `gk_scene`. The bake builds `gk-asset-bake` with it, so `*.scene.zon` files can use those components
    /// and every value is checked against its type. The game's rules import the same file. Not with `baker`: a game with its
    /// own baker passes `scene_bake.sceneDef(components)` to `cli.main` itself.
    scene_components: ?std.Build.LazyPath = null,
    /// The key file that seals the entries of assets with the `.seal` import setting (docs/assets.md "Sealing"): 64 hex
    /// digits, outside git (`zig build pack-key` makes one, see `addPackKeyStep`). A game's own baker must read
    /// `--seal-key FILE` like `gk-asset-bake` does. A changed key bakes every pack again.
    seal_key: ?std.Build.LazyPath = null,
};

pub const BakedAssets = struct {
    /// Holds `<pack>.gkpack`, `assets.zig`, `gen/` and `asset-bake.outputs`.
    directory: std.Build.LazyPath,
    /// `assets.zig`: typed ids per kind and the generated per-asset sources. Imports `gk_anim` and `gk_loc`. A call that
    /// shares an earlier bake (`AssetsOptions.cache_name`) gets the earlier module when its core dependency and `imports`
    /// are the same too, else its own module over the same outputs (each profile's ids import that profile's core). A returned
    /// module may be shared that way, so give a profile its imports through `AssetsOptions.imports`, never `addImport` on it.
    zig_module: *std.Build.Module,
    /// `pack_key`: `key()` returns the seal key (stored as XOR shares, not as one literal). Set when `seal_key` is. Import it
    /// where the game opens its packs, and wipe the copy after use (`std.crypto.secureZero`).
    key_module: ?*std.Build.Module = null,

    pub fn pack(self: BakedAssets, b: *std.Build, name: []const u8) std.Build.LazyPath {
        return self.directory.path(b, b.fmt("{s}.gkpack", .{name}));
    }
};

/// A directory under the build's local cache (`.zig-cache`, or wherever `--cache-dir` points).
pub fn localCacheDir(b: *std.Build, sub_path: []const u8) std.Build.LazyPath {
    return std.Build.LazyPath.cache_root.join(b.allocator, sub_path) catch @panic("OOM");
}

/// A hash that tells asset roots apart across packages and build roots: the owning package and path for a source or
/// dependency path, the generated-file index for a generated directory. Two different roots never share the default
/// cache name through a shared display name such as "generated".
fn sourceIdentity(source: std.Build.LazyPath) u64 {
    var h = std.hash.Wyhash.init(0);
    switch (source) {
        .src_path => |sp| builderIdentity(&h, sp.owner, sp.sub_path),
        .dependency => |d| builderIdentity(&h, d.dependency.builder, d.sub_path),
        .generated => |g| {
            h.update(std.mem.asBytes(&g.index));
            h.update(std.mem.asBytes(&g.up));
            h.update(g.sub_path);
        },
        .cwd_relative => |p| h.update(p),
        .relative => |r| {
            h.update(@tagName(r.base));
            h.update(r.sub_path);
        },
    }
    return h.final();
}

fn builderIdentity(h: *std.hash.Wyhash, owner: *std.Build, sub_path: []const u8) void {
    h.update(owner.pkg_hash);
    h.update(owner.root.root_dir.path orelse "");
    h.update(owner.root.sub_path);
    h.update(sub_path);
}

/// Which asset baker a bake runs: an explicit executable, or the default `gk-asset-bake` of a core dependency.
const Baker = union(enum) {
    path: std.Build.LazyPath,
    package: *std.Build.Dependency,
};

/// Everything that decides a bake's outputs. Two calls with one cache name must agree on all of it to share the bake.
const BakeKey = struct {
    source: std.Build.LazyPath,
    packs: []const []const u8,
    ui_bake: ?std.Build.LazyPath,
    glyph_bake: ?std.Build.LazyPath,
    seal_key: ?std.Build.LazyPath,
    baker: Baker,
};

/// One bake of this build and the typed-id modules handed out over it (one per distinct set of module imports).
const Bake = struct {
    key: BakeKey,
    directory: std.Build.LazyPath,
    key_module: ?*std.Build.Module,
    modules: std.ArrayList(*std.Build.Module) = .empty,
};

/// The bakes of this build by cache name; the build script runs once per `zig build`, so this is the whole build.
var bakes: std.StringHashMapUnmanaged(*Bake) = .empty;

fn sameBuilderPath(a: *std.Build, a_sub: []const u8, b: *std.Build, b_sub: []const u8) bool {
    if (!std.mem.eql(u8, a_sub, b_sub)) return false;
    if (a == b) return true;
    return std.mem.eql(u8, a.pkg_hash, b.pkg_hash) and
        std.mem.eql(u8, a.root.root_dir.path orelse "", b.root.root_dir.path orelse "") and
        std.mem.eql(u8, a.root.sub_path, b.root.sub_path);
}

/// The same file or directory: one owner's path (or the same package's path through another instance of it), one generated
/// output, one absolute or special path.
fn sameLazyPath(a: std.Build.LazyPath, b: std.Build.LazyPath) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .src_path => |p| sameBuilderPath(p.owner, p.sub_path, b.src_path.owner, b.src_path.sub_path),
        .dependency => |d| sameBuilderPath(d.dependency.builder, d.sub_path, b.dependency.dependency.builder, b.dependency.sub_path),
        .generated => |g| g.index == b.generated.index and g.up == b.generated.up and std.mem.eql(u8, g.sub_path, b.generated.sub_path),
        .cwd_relative => |p| std.mem.eql(u8, p, b.cwd_relative),
        .relative => |r| r.eql(b.relative),
    };
}

fn sameOption(a: std.Build.PackageOptions.UserProvided, b: std.Build.PackageOptions.UserProvided) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .flag => true,
        .scalar => |s| std.mem.eql(u8, s, b.scalar),
        .list => |l| l.items.len == b.list.items.len and for (l.items, b.list.items) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true,
        .lazy_path => |p| sameLazyPath(p, b.lazy_path),
        .lazy_path_list => |l| l.items.len == b.lazy_path_list.items.len and for (l.items, b.lazy_path_list.items) |x, y| {
            if (!sameLazyPath(x, y)) break false;
        } else true,
        // Not a core option today; never treated as equal.
        .map => false,
    };
}

/// The default baker is built for the build machine, so two instances of one core package whose options differ only in
/// `target` (with `cpu`) and `optimize` build the same baker.
fn sameBaker(a: Baker, b: Baker) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .path => |p| return sameLazyPath(p, b.path),
        .package => |d| {
            const x = d.builder;
            const y = b.package.builder;
            if (!sameBuilderPath(x, "", y, "")) return false;
            const ignored = [_][]const u8{ "target", "cpu", "optimize" };
            var counts: [2]usize = .{ 0, 0 };
            for ([_]*std.Build{ x, y }, &counts) |builder, *count| {
                for (builder.user_input_options.keys()) |name| {
                    for (ignored) |skip| {
                        if (std.mem.eql(u8, name, skip)) break;
                    } else count.* += 1;
                }
            }
            if (counts[0] != counts[1]) return false;
            for (x.user_input_options.keys(), x.user_input_options.values()) |name, value| {
                for (ignored) |skip| {
                    if (std.mem.eql(u8, name, skip)) break;
                } else {
                    const other = y.user_input_options.get(name) orelse return false;
                    if (!sameOption(value, other)) return false;
                }
            }
            return true;
        },
    }
}

fn sameBake(a: BakeKey, b: BakeKey) bool {
    if (!sameLazyPath(a.source, b.source) or !sameBaker(a.baker, b.baker)) return false;
    if ((a.ui_bake == null) != (b.ui_bake == null)) return false;
    if (a.ui_bake) |path| if (!sameLazyPath(path, b.ui_bake.?)) return false;
    if ((a.glyph_bake == null) != (b.glyph_bake == null)) return false;
    if (a.glyph_bake) |path| if (!sameLazyPath(path, b.glyph_bake.?)) return false;
    if ((a.seal_key == null) != (b.seal_key == null)) return false;
    if (a.seal_key) |path| if (!sameLazyPath(path, b.seal_key.?)) return false;
    if (a.packs.len != b.packs.len) return false;
    for (a.packs, b.packs) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

pub fn addAssets(b: *std.Build, dep: *std.Build.Dependency, options: AssetsOptions) BakedAssets {
    const baker: Baker = if (options.scene_components) |types| blk: {
        if (options.baker != null) @panic("addAssets: `scene_components` builds the baker, so it cannot be combined with `baker`; a game's own baker passes `scene_bake.sceneDef(components)` to `cli.main`");
        break :blk .{ .path = sceneBaker(b, dep, types) };
    } else if (options.baker) |path| .{ .path = path } else .{ .package = dep };
    return runAssetBake(b, baker, dep.module("gk_anim"), dep.module("gk_loc"), dep.namedLazyPath("gk-seal"), options);
}

/// The scene bakers of this build, one per core package and types file, so the `addAssets` calls of several profiles share one
/// bake (`sameBake` compares the baker's path).
var scene_bakers: std.ArrayList(struct { dep: *std.Build.Dependency, types: std.Build.LazyPath, exe: std.Build.LazyPath }) = .empty;

/// `gk-asset-bake` built for the build machine with a game's scene types file (`AssetsOptions.scene_components`).
fn sceneBaker(b: *std.Build, dep: *std.Build.Dependency, types: std.Build.LazyPath) std.Build.LazyPath {
    for (scene_bakers.items) |known| {
        if (sameBuilderPath(known.dep.builder, "", dep.builder, "") and sameLazyPath(known.types, types)) return known.exe;
    }
    const exe = sceneBakerExe(b, dep.module("gk_asset_bake"), dep.path("tools/asset-bake/scene_main.zig"), types, tool_optimize);
    scene_bakers.append(b.allocator, .{ .dep = dep, .types = types, .exe = exe }) catch @panic("OOM");
    return exe;
}

fn sceneBakerExe(b: *std.Build, lib: *std.Build.Module, main: std.Build.LazyPath, types: std.Build.LazyPath, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    // The types file sees the baker's own `gk_scene`, so `ObjectRef` and `AssetRef` are the types the bake knows.
    const gk_scene_host = lib.import_table.get("gabkit").?.import_table.get("gk_scene").?;
    return b.addExecutable(.{
        .name = "gk-asset-bake",
        .root_module = b.createModule(.{
            .root_source_file = main,
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gk_asset_bake", .module = lib },
                .{ .name = "scene_components", .module = b.createModule(.{
                    .root_source_file = types,
                    .imports = &.{.{ .name = "gk_scene", .module = gk_scene_host }},
                }) },
            },
        }),
    }).getEmittedBin();
}

/// Where `zig build pack-key` writes the seal key when `PackKeyOptions.path` is left alone.
pub const default_pack_key_path = "secrets/pack.key";

pub const PackKeyOptions = struct {
    /// Relative to the build root. Keep it out of git (`.gitignore` has `secrets/`).
    path: []const u8 = default_pack_key_path,
};

/// Adds the `pack-key` step: `zig build pack-key` creates a random seal key file, or keeps the one that is there. Pass
/// the same path to `AssetsOptions.seal_key`.
pub fn addPackKeyStep(b: *std.Build, dep: *std.Build.Dependency, options: PackKeyOptions) void {
    packKeyStep(b, dep.namedLazyPath("gk-seal"), options.path);
}

fn packKeyStep(b: *std.Build, seal_exe: std.Build.LazyPath, path: []const u8) void {
    const run = b.addRunFile(seal_exe);
    run.setCwd(b.path(""));
    run.addArgs(&.{ "key", path });
    run.has_side_effects = true;
    b.step("pack-key", "Create the pack seal key file (docs/assets.md \"Sealing\"); an existing key is kept").dependOn(&run.step);
}

/// The `pack_key` module of a key file, for a game that seals data without a pack (`addSealedFile`).
pub fn addPackKeyModule(b: *std.Build, dep: *std.Build.Dependency, key: std.Build.LazyPath) *std.Build.Module {
    return packKeyModule(b, dep.namedLazyPath("gk-seal"), key);
}

fn packKeyModule(b: *std.Build, seal_exe: std.Build.LazyPath, key: std.Build.LazyPath) *std.Build.Module {
    const run = b.addRunFile(seal_exe);
    run.addArg("module");
    run.addFileArg(key);
    return b.createModule(.{ .root_source_file = run.addOutputFileArg("pack_key.zig") });
}

pub const SealedFileOptions = struct {
    /// The file to seal (for example `b.path("data/economy.json")`).
    source: std.Build.LazyPath,
    /// The key file, as for `AssetsOptions.seal_key`.
    key: std.Build.LazyPath,
    /// The blob's name, which the same name must open at run time (`gk_assets.seal.openBlob`). Two blobs of one game
    /// should have different names.
    name: []const u8,
};

/// Seals one file at build time into a blob for `@embedFile` and `gk_assets.seal.openBlob` (docs/assets.md "Data compiled
/// into the game"). The result is a file in the build cache: add it to a module with `addAnonymousImport`.
pub fn addSealedFile(b: *std.Build, dep: *std.Build.Dependency, options: SealedFileOptions) std.Build.LazyPath {
    const run = b.addRunFile(dep.namedLazyPath("gk-seal"));
    run.addArg("file");
    run.addFileArg(options.key);
    run.addArg(options.name);
    run.addFileArg(options.source);
    return run.addOutputFileArg("sealed.bin");
}

fn runAssetBake(b: *std.Build, baker: Baker, anim: *std.Build.Module, loc: *std.Build.Module, seal_exe: std.Build.LazyPath, options: AssetsOptions) BakedAssets {
    const key: BakeKey = .{ .source = options.source, .packs = options.packs, .ui_bake = options.ui_bake, .glyph_bake = options.glyph_bake, .seal_key = options.seal_key, .baker = baker };
    const imports = std.mem.concat(b.allocator, std.Build.Module.Import, &.{
        &.{ .{ .name = "gk_anim", .module = anim }, .{ .name = "gk_loc", .module = loc } },
        options.imports,
    }) catch @panic("OOM");
    const cache_name = options.cache_name orelse b.fmt("{x:0>16}", .{sourceIdentity(options.source)});
    const taken = bakes.getOrPut(b.allocator, b.dupe(cache_name)) catch @panic("OOM");
    if (taken.found_existing) {
        const bake = taken.value_ptr.*;
        if (!sameBake(bake.key, key)) std.debug.panic("addAssets: the cache name '{s}' is already used in this build by a call with different settings (source, packs, ui_bake, glyph_bake, seal_key or baker); pass a distinct `.cache_name` to each call", .{cache_name});
        for (bake.modules.items) |module| {
            if (sameImports(module, imports)) return .{ .directory = bake.directory, .zig_module = module, .key_module = bake.key_module };
        }
        return .{ .directory = bake.directory, .zig_module = typedIds(b, bake, imports), .key_module = bake.key_module };
    }
    const bake = b.allocator.create(Bake) catch @panic("OOM");
    taken.value_ptr.* = bake;
    const run = b.addRunFile(switch (baker) {
        .path => |path| path,
        .package => |dep| dep.namedLazyPath("gk-asset-bake"),
    });
    // Snapshot the sources: Run hashes directory arguments by path, and edits must change it.
    const snapshot = b.addWriteFiles().addCopyDirectory(options.source, "assets", .{});
    run.addDirectoryArg2(snapshot, .{ .make_absolute = true });
    bake.* = .{
        .key = key,
        .directory = run.addOutputDirectoryArg2("assets", .{ .make_absolute = true }),
        .key_module = if (options.seal_key) |path| packKeyModule(b, seal_exe, path) else null,
    };
    // The incremental cache outlives any one output directory, so it lives in the build's local cache (honouring
    // `--cache-dir`), not in the step's own directory. It is a pure function of the sources and does not affect what the
    // step produces.
    run.addArg("--cache");
    run.addDirectoryArg2(localCacheDir(b, b.fmt("asset-bake/{s}", .{cache_name})), .{ .make_absolute = true });
    if (options.ui_bake) |exe| {
        run.addArg("--ui-bake");
        run.addFileArg(exe);
    }
    if (options.glyph_bake) |exe| {
        run.addArg("--glyph-bake");
        run.addFileArg(exe);
    }
    if (options.seal_key) |path| {
        run.addArg("--seal-key");
        run.addFileArg(path);
    }
    for (options.packs) |name| run.addArgs(&.{ "--pack", name });
    return .{ .directory = bake.directory, .zig_module = typedIds(b, bake, imports), .key_module = bake.key_module };
}

/// A new typed-id module over `bake`'s outputs, remembered for a later call with the same imports.
fn typedIds(b: *std.Build, bake: *Bake, imports: []const std.Build.Module.Import) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = bake.directory.path(b, "assets.zig"), .imports = imports });
    bake.modules.append(b.allocator, module) catch @panic("OOM");
    return module;
}

fn sameImports(module: *std.Build.Module, imports: []const std.Build.Module.Import) bool {
    if (module.import_table.count() != imports.len) return false;
    for (imports) |import| {
        if (module.import_table.get(import.name) != import.module) return false;
    }
    return true;
}

fn addAssetBake(
    b: *std.Build,
    host_gabkit: *std.Build.Module,
    stb: *std.Build.Dependency,
    astcenc: AstcEncoder,
    anim: *std.Build.Module,
    text_api: *std.Build.Module,
    test_all: *std.Build.Step,
    mesh_enabled: bool,
    mobile: Mobile,
    as_root: bool,
) void {
    const host = b.graph.host;
    const sprite_lib = spriteBakeModule(b, stb, astcenc, anim, "lib.zig", tool_optimize);
    const loc_lib = b.createModule(.{
        .root_source_file = b.path("tools/loc-bake/root.zig"),
        .target = host,
        .optimize = tool_optimize,
        .imports = &.{
            .{ .name = "gk_loc", .module = host_gabkit.import_table.get("gk_loc").? },
            .{ .name = "gk_ui_text_api", .module = text_api },
        },
    });
    const demo_schema = b.createModule(.{
        .root_source_file = b.path("tools/bake/demo_schema.zig"),
        .target = host,
        .optimize = tool_optimize,
        .imports = &.{.{ .name = "gabkit", .module = host_gabkit }},
    });
    // The mesh kind's bake-time libraries (docs/3d.md "Libraries"): never part of a game's runtime.
    const bake_options = b.addOptions();
    bake_options.addOption(bool, "mesh", mesh_enabled);
    var import_list: std.ArrayList(std.Build.Module.Import) = .empty;
    import_list.appendSlice(b.allocator, &.{
        .{ .name = "gabkit", .module = host_gabkit },
        .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
        .{ .name = "sprite_bake", .module = sprite_lib },
        .{ .name = "loc_bake", .module = loc_lib },
        .{ .name = "demo_schema", .module = demo_schema },
        .{ .name = "bake_options", .module = bake_options.createModule() },
    }) catch @panic("OOM");
    if (mesh_enabled) {
        const cgltf_dep = b.lazyDependency("cgltf", .{}) orelse return;
        const meshopt_dep = b.lazyDependency("meshoptimizer", .{}) orelse return;
        const cgltf_c = b.addTranslateC(.{ .root_source_file = cgltf_dep.path("cgltf.h"), .target = host, .optimize = .ReleaseSafe, .link_libc = true }).createModule();
        cgltf_c.linkLibrary(libs3d.cgltf(b, cgltf_dep, host, .ReleaseSafe));
        const meshopt_c = b.addTranslateC(.{ .root_source_file = meshopt_dep.path("src/meshoptimizer.h"), .target = host, .optimize = .ReleaseSafe, .link_libc = true }).createModule();
        meshopt_c.linkLibrary(libs3d.meshoptimizer(b, meshopt_dep, host, .ReleaseSafe));
        // The skeleton and animation bake (docs/formats/anim3d.md): ozz's offline builders behind a small C wrapper.
        const ozz_dep = b.lazyDependency("ozz_animation", .{}) orelse return;
        // The VAT bake samples the clips through the phase-1 runtime (`gk_anim3d`), so the baker holds one ozz library: the
        // runtime's, which the offline builders link against too (host target, so `mobile` changes nothing).
        const rt = anim3dRuntimeC(b, ozz_dep, host, .ReleaseSafe, mobile);
        const ozz_c = b.addTranslateC(.{ .root_source_file = b.path("tools/asset-bake/ozz_offline.h"), .target = host, .optimize = .ReleaseSafe, .link_libc = true }).createModule();
        ozz_c.linkLibrary(libs3d.ozzOffline(b, ozz_dep, host, .ReleaseSafe, rt.lib));
        const anim3d_host = b.createModule(.{
            .root_source_file = b.path("src/anim3d/root.zig"),
            .target = host,
            .optimize = tool_optimize,
            .imports = &.{
                .{ .name = "gk_gkan", .module = host_gabkit.import_table.get("gk_gkan").? },
                .{ .name = "gk_mesh", .module = host_gabkit.import_table.get("gk_mesh").? },
                .{ .name = "gk_ozz", .module = rt.module },
            },
        });
        import_list.appendSlice(b.allocator, &.{
            .{ .name = "cgltf", .module = cgltf_c },
            .{ .name = "meshopt", .module = meshopt_c },
            .{ .name = "ozz_offline", .module = ozz_c },
            .{ .name = "gk_anim3d", .module = anim3d_host },
        }) catch @panic("OOM");
    }
    const imports: []const std.Build.Module.Import = import_list.items;
    // The baker as a library: a game builds its own executable around it to bake its own config schemas.
    const lib_module = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/root.zig"),
        .target = host,
        .optimize = tool_optimize,
        .imports = imports,
    });
    b.modules.put(b.allocator, "gk_asset_bake", lib_module) catch @panic("OOM");

    const scene_bake_module = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/root.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = imports,
    });
    b.modules.put(b.allocator, "gk_scene_edit_asset_bake", scene_bake_module) catch @panic("OOM");
    // Always built for the build machine at ReleaseSafe: `addAssets` shares one bake between core instances that differ only in
    // target, cpu and optimize (`sameBaker`), so this executable and its imports must never depend on those.
    const baker = b.addExecutable(.{
        .name = "gk-asset-bake",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/main.zig"),
            .target = host,
            .optimize = tool_optimize,
            .imports = imports,
        }),
    }).getEmittedBin();
    b.addNamedLazyPath("gk-asset-bake", baker);
    // The sealing helper (`pack-key`, the `pack_key` module, `addSealedFile`): only `gk_assets`, so no baker libraries.
    const seal_exe = b.addExecutable(.{
        .name = "gk-seal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/seal_main.zig"),
            .target = host,
            .optimize = tool_optimize,
            .imports = &.{.{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? }},
        }),
    }).getEmittedBin();
    b.addNamedLazyPath("gk-seal", seal_exe);
    packKeyStep(b, seal_exe, default_pack_key_path);

    // Link the same scene bake paths and build mode as the editor, independent of editor-only code.
    const scene_identity_probe = b.addExecutable(.{
        .name = "scene-bake-identity-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/scene-identity-probe.zig"),
            .target = host,
            .optimize = .Debug,
            .imports = imports,
        }),
    });
    const identity = b.addRunArtifact(b.addExecutable(.{
        .name = "asset-bake-identity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/identity.zig"),
            .target = host,
            .optimize = tool_optimize,
        }),
    }));
    identity.addFileArg(scene_identity_probe.getEmittedBin());
    b.modules.put(b.allocator, "scene_bake_options", b.createModule(.{
        .root_source_file = identity.addOutputFileArg("scene_bake_options.zig"),
    })) catch @panic("OOM");

    const e2e = b.addExecutable(.{
        .name = "asset-bake-e2e",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/e2e.zig"),
            .target = host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
                .{ .name = "gk_mesh", .module = host_gabkit.import_table.get("gk_mesh").? },
            },
        }),
    });
    b.addNamedLazyPath("gk-asset-bake-e2e", e2e.getEmittedBin());
    // The impostor baker (docs/impostors.md): the asset baker in process, then a CPU rasteriser. Needs the mesh baker's libraries.
    const impostor_baker: ?*std.Build.Step.Compile = if (mesh_enabled) blk: {
        const impostor_module = b.createModule(.{
            .root_source_file = b.path("tools/impostor-bake/main.zig"),
            .target = host,
            .optimize = tool_optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "gk_asset_bake", .module = lib_module },
                .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
                .{ .name = "gk_mesh", .module = host_gabkit.import_table.get("gk_mesh").? },
                .{ .name = "gk_impostor_layout", .module = host_gabkit.import_table.get("gk_impostor_layout").? },
            },
        });
        impostor_module.addIncludePath(stb.path("."));
        impostor_module.addCSourceFile(.{ .file = b.path("tools/impostor-bake/stbi.c"), .flags = &.{} });
        const exe = b.addExecutable(.{ .name = "gk-impostor-bake", .root_module = impostor_module });
        b.addNamedLazyPath("gk-impostor-bake", exe.getEmittedBin());
        if (as_root) {
            const test_module = b.createModule(.{
                .root_source_file = b.path("tools/impostor-bake/tests.zig"),
                .target = host,
                .optimize = .Debug,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "gk_asset_bake", .module = lib_module },
                    .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
                    .{ .name = "gk_mesh", .module = host_gabkit.import_table.get("gk_mesh").? },
                    .{ .name = "gk_impostor_layout", .module = host_gabkit.import_table.get("gk_impostor_layout").? },
                },
            });
            test_module.addIncludePath(stb.path("."));
            test_module.addCSourceFile(.{ .file = b.path("tools/impostor-bake/stbi.c"), .flags = &.{} });
            const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_module }));
            run_tests.setCwd(b.path("."));
            const step = b.step("test-impostor-bake", "Run the impostor baker's tests (bakes small fixtures)");
            step.dependOn(&run_tests.step);
            test_all.dependOn(step);
        }
        break :blk exe;
    } else null;
    if (!as_root) return;

    const run = b.addRunFile(baker);
    run.addPassthruArgs();
    run.has_side_effects = true;
    b.step("asset-bake", "Run the asset baker: asset-bake -- SOURCE OUT [--check] [--verbose] [--cache DIR] [--ui-bake EXE] [--pack NAME]").dependOn(&run.step);
    if (impostor_baker) |exe| {
        const impostor_run = b.addRunArtifact(exe);
        impostor_run.addPassthruArgs();
        impostor_run.has_side_effects = true;
        b.step("impostor-bake", "Bake a model into impostor atlases: impostor-bake -- MODEL.glb [--out DIR] [--clip NAME:FRAMES] [--directions N] [--pitch DEG] [--ppm N] [--no-normals] [--sprite-frames DIR] (docs/impostors.md)").dependOn(&impostor_run.step);
    }

    const unit = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/root.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = imports,
    }) }));
    const step = b.step("test-asset-bake", "Run the asset baker's unit tests and the incremental bake proof");
    step.dependOn(&unit.step);
    test_all.dependOn(&unit.step);

    // End to end through the executable: tests/fixtures/assets-project, without its UI bundle (the UI package's
    // `test-assets` step bakes the whole project with ui-bake).
    const e2e_run = b.addRunArtifact(e2e);
    e2e_run.addFileArg(baker);
    // Snapshot the fixture so edits to it rerun the proof.
    e2e_run.addDirectoryArg2(b.addWriteFiles().addCopyDirectory(b.path("tests/fixtures/assets-project"), "assets-project", .{}), .{ .make_absolute = true });
    e2e_run.addDirectoryArg2(localCacheDir(b, "asset-bake-e2e"), .{ .make_absolute = true });
    e2e_run.has_side_effects = true;
    step.dependOn(&e2e_run.step);
    test_all.dependOn(&e2e_run.step);

    // The build helper inside the Zig build cache: bake the fixture with `addAssets`' machinery and compile a test
    // against the packs and the generated module.
    const host_anim = host_gabkit.import_table.get("gk_anim").?;
    const host_loc = host_gabkit.import_table.get("gk_loc").?;
    const build_test_options: AssetsOptions = .{
        .source = b.path("tests/fixtures/assets-project"),
        .cache_name = "build-test",
        .packs = &.{ "main", "boot" },
    };
    const baked = runAssetBake(b, .{ .path = baker }, host_anim, host_loc, seal_exe, build_test_options);
    // A repeated identical call (`addGame`'s `create_game` runs once per profile) shares the bake and the module.
    const repeated = runAssetBake(b, .{ .path = baker }, host_anim, host_loc, seal_exe, build_test_options);
    if (repeated.zig_module != baked.zig_module or repeated.directory.generated.index != baked.directory.generated.index)
        @panic("addAssets: a repeated identical call did not share the bake");
    const build_test = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/build_test.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
            .{ .name = "assets", .module = baked.zig_module },
            .{ .name = "gk_mesh", .module = host_gabkit.import_table.get("gk_mesh").? },
        },
    });
    build_test.addAnonymousImport("main.gkpack", .{ .root_source_file = baked.pack(b, "main") });
    build_test.addAnonymousImport("boot.gkpack", .{ .root_source_file = baked.pack(b, "boot") });
    const build_run = b.addRunArtifact(b.addTest(.{ .root_module = build_test }));
    step.dependOn(&build_run.step);
    test_all.dependOn(&build_run.step);

    // Scenes through the build (docs/scene.md): resss04's landmarks with the game's types file, read back with the same file.
    const scene_types = b.path("tests/fixtures/scene-project/scene_types.zig");
    const scene_baked = runAssetBake(b, .{ .path = sceneBakerExe(b, lib_module, b.path("tools/asset-bake/scene_main.zig"), scene_types, tool_optimize) }, host_anim, host_loc, seal_exe, .{
        .source = b.path("tests/fixtures/scene-project/assets"),
        .cache_name = "scene-test",
        .packs = &.{"main"},
    });
    const host_scene = host_gabkit.import_table.get("gk_scene").?;
    const scene_test = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/scene_build_test.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
            .{ .name = "gk_scene", .module = host_scene },
            .{ .name = "assets", .module = scene_baked.zig_module },
            .{ .name = "scene_types", .module = b.createModule(.{
                .root_source_file = scene_types,
                .imports = &.{.{ .name = "gk_scene", .module = host_scene }},
            }) },
        },
    });
    scene_test.addAnonymousImport("main.gkpack", .{ .root_source_file = scene_baked.pack(b, "main") });
    const scene_run = b.addRunArtifact(b.addTest(.{ .root_module = scene_test }));
    step.dependOn(&scene_run.step);
    test_all.dependOn(&scene_run.step);

    // Sealing through the build (docs/assets.md "Sealing"): bake `tests/fixtures/seal-project` with the published test key,
    // open the sealed pack with the generated `pack_key` module, and scan a ReleaseSafe binary that uses that module for
    // the raw key.
    const test_key = b.path("tests/fixtures/seal/test.key");
    const sealed = runAssetBake(b, .{ .path = baker }, host_anim, host_loc, seal_exe, .{
        .source = b.path("tests/fixtures/seal-project"),
        .cache_name = "seal-test",
        .packs = &.{"main"},
        .seal_key = test_key,
    });
    const sealed_test = b.createModule(.{
        .root_source_file = b.path("tools/asset-bake/seal_build_test.zig"),
        .target = host,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "gk_assets", .module = host_gabkit.import_table.get("gk_assets").? },
            .{ .name = "assets", .module = sealed.zig_module },
            .{ .name = "pack_key", .module = sealed.key_module.? },
        },
    });
    sealed_test.addAnonymousImport("main.gkpack", .{ .root_source_file = sealed.pack(b, "main") });
    const sealed_run = b.addRunArtifact(b.addTest(.{ .root_module = sealed_test }));
    step.dependOn(&sealed_run.step);
    test_all.dependOn(&sealed_run.step);

    const probe = b.addExecutable(.{
        .name = "seal-key-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/seal_probe.zig"),
            .target = host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "pack_key", .module = sealed.key_module.? }},
        }),
    });
    const probe_run = b.addRunArtifact(probe);
    const scan = b.addExecutable(.{
        .name = "seal-key-scan",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/asset-bake/seal_scan.zig"),
            .target = host,
            .optimize = tool_optimize,
        }),
    });
    const scan_run = b.addRunArtifact(scan);
    scan_run.addArtifactArg(probe);
    scan_run.addFileArg(test_key);
    scan_run.addFileArg(probe_run.captureStdOut(.{}));
    step.dependOn(&scan_run.step);
    test_all.dependOn(&scan_run.step);
}
