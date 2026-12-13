const std = @import("std");
const host = @import("gabkit_host");
const app_id = "dev.gabkit.consumer";
const stress_id = "dev.gabkit.textstress";
const sdk_id = "dev.gabkit.consumer.sdk";
const dev_id = "dev.gabkit.consumer.dev";
/// A placeholder: the distribute steps are checked as dry runs only (scripts/android-gradle-check.py distribute).
const placeholder_firebase_app_id = "1:000000000000:android:0000000000000000";
const Identity = @FieldType(host.AndroidApkOptions, "identity");
const icons: @FieldType(Identity, "icons") = &.{
    .{ .density = .mdpi, .path = "icons/mdpi.png" },
    .{ .density = .hdpi, .path = "icons/hdpi.png" },
    .{ .density = .xhdpi, .path = "icons/xhdpi.png" },
    .{ .density = .xxhdpi, .path = "icons/xxhdpi.png" },
    .{ .density = .xxxhdpi, .path = "icons/xxxhdpi.png" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Consumer optimization") orelse .safe;
    const dep = b.dependency("gabkit_host", .{ .target = target, .optimize = optimize });
    const host_module = dep.module("gk_host");
    const ui = host_module.import_table.get("gk_ui").?;
    const text = host_module.import_table.get("gk_ui_text").?;
    if (ui.import_table.get("gk_ui_text_api").? != text.import_table.get("gk_ui_text_api").?)
        @panic("gk_ui and gk_ui_text must share the consumer's text API module");
    var desktop_exe: ?*std.Build.Step.Compile = null;
    if (target.result.abi.isAndroid()) {
        const lib = host.addMobileApp(b, host_module, mobileGame(b, dep, target, optimize));
        lib.root_module.strip = b.option(bool, "cross-strip", "Strip the Android library") orelse lib.root_module.strip;
        b.installArtifact(lib);
    } else {
        // The desktop game builds in two fixed profiles (docs/dev-loop.md): `zig build dev` for the watcher, `zig build release`
        // (also the default step) for the LLVM ReleaseSafe binary. `-Doptimize` still sizes the checks and the Android builds below.
        // `.host` sets the host package's options for both profiles: the release profile keeps the frame profiler.
        // `-Down-check` is the pattern for a game with its own `check` (GameOptions.check_step): no top-level step from `addGame`, the game's own
        // `check` depends on `Game.check`. `consumer-check-step` runs both forms.
        const own_check = b.option(bool, "own-check", "Register the consumer's own `check` step over addGame's (check_step = null)") orelse false;
        const game = host.addGame(b, .{ .name = "consumer", .target = target, .create_game = desktopGame, .host = .{ .profiler = true }, .check_step = if (own_check) null else "check" });
        if (own_check) b.step("check", "The consumer's own check").dependOn(game.check);
        // `desktopGame` calls `addAssets` once per profile with the default cache name: one bake, a typed-id module per profile.
        const dev_bake = baked_assets[0].?;
        const release_bake = baked_assets[1].?;
        if (dev_bake.directory.generated.index != release_bake.directory.generated.index or dev_bake.zig_module == release_bake.zig_module)
            @panic("addAssets in create_game: the profiles must share one bake and import their own core");
        // An import added after `addGame` must still reach Zig's build graph (`addGame` never caches the module graph).
        const dev_options = b.addOptions();
        dev_options.addOption(bool, "consumer_dev", true);
        game.dev.root_module.addOptions("consumer_dev_options", dev_options);
        const fixture = b.addInstallFileWithDir(b.path("assets/fixture/message.txt"), .bin, "fixture/message.txt");
        b.getInstallStep().dependOn(&fixture.step);
        // The dev binary lives in `game.dev_bin`, so its copy of the file sits beside it.
        const dev_fixture = b.addInstallFileWithDir(b.path("assets/fixture/message.txt"), game.dev_bin, "fixture/message.txt");
        dev_fixture.step.dependOn(game.marker); // it reads a file the edits change: the marker stamps first
        game.dev_build.dependOn(&dev_fixture.step);
        // The baked pack beside each profile: `zig-out/dev/assets` for dev-build, `zig-out/assets` for `release`.
        game.installAssets(b, dev_bake);
        b.installArtifact(game.release);
        desktop_exe = game.release;
        addCheckSmoke(b, host.addGame(b, .{ .name = "gabkit-check", .target = target, .create_game = checkDesktopGame, .step_prefix = "check-", .check_step = null, .host = .{ .profiler = true } }));
    }

    // A consumer-owned sprite material (docs/host.md "Custom materials"): `materials/stripes.frag` is compiled by
    // `scripts/shaders.sh --material` into `materials/compiled`, which is checked in; a normal build only embeds it.
    // `-Dregenerate-materials` rebuilds it (GABKIT_GLSLANG / GABKIT_SPIRV_CROSS name built tools, else GabKit's pinned
    // glslang and SPIRV-Cross are fetched and built).
    const stripes = host.addMaterialShader(b, dep, .{
        .name = "stripes",
        .compiled = "materials/compiled",
        .source = b.path("materials/stripes.frag"),
        .samplers = 1,
        .regenerate = b.option(bool, "regenerate-materials", "Recompile materials/*.frag with shaders.sh --material") orelse false,
    });
    const material_check = b.addExecutable(.{ .name = "material-check", .root_module = b.createModule(.{
        .root_source_file = b.path("src/material_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "gk_host", .module = host_module }, .{ .name = "stripes_material", .module = stripes } },
    }) });
    if (target.result.os.tag == .linux) {
        material_check.use_lld = true;
        material_check.use_llvm = true;
    }
    // A screen names the shader in its `.materials`: the bake checks it against the shader's layout file.
    const stripes_ui = host.gabkit_ui_build.addUiBake(b, host.uiDependency(dep, target, optimize), .{
        .project = b.path("materials/ui"),
        .out_name = "stripes.uib",
        .material_layouts = &.{host.materialLayout(stripes)},
    });
    material_check.root_module.addAnonymousImport("stripes.uib", .{ .root_source_file = stripes_ui.uib });
    // `gk_env3d` is an optional module of the host package: one file that imports it through the dependency proves a consumer gets it
    // from the package's `.paths`. This fixture uses a checkout path; the fetched-tarball route is `zig build test-package` in the
    // GabKit root (scripts/package.py, templates/minimal). Built with the consumer, never run.
    if (!target.result.abi.isAndroid()) {
        const env3d_check = b.addExecutable(.{ .name = "env3d-check", .root_module = b.createModule(.{
            .root_source_file = b.path("src/env3d_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "gk_host", .module = host_module }, .{ .name = "gk_env3d", .module = dep.module("gk_env3d") } },
        }) });
        if (target.result.os.tag == .linux) {
            env3d_check.use_lld = true;
            env3d_check.use_llvm = true;
        }
        b.installArtifact(env3d_check);
    }
    if (!target.result.abi.isAndroid()) {
        const run_check = b.addRunArtifact(material_check);
        b.step("material-check", "Register and draw the consumer's own custom sprite material (needs a GPU; skips without one)").dependOn(&run_check.step);
    }

    // Visual regression gate (docs/shot-gate.md): `check-shots` renders the scenes headless and compares them with `shots/approved`.
    if (desktop_exe) |exe| _ = host.addShotGate(b, dep, .{
        .exe = exe,
        .scenes = &.{
            .{ .name = "title", .script = b.path("shots/title.zon") },
            .{ .name = "typing", .script = b.path("shots/typing.zon") },
        },
        // The consumer reads fixture/message.txt through the host's asset root, which is beside the executable.
        .assets = &.{.{ .source = b.path("assets/fixture/message.txt"), .dest = "fixture/message.txt" }},
    });

    const apk = host.addAndroidApk(b, dep, .{
        .optimize = optimize,
        .native_step = b.step("apk-modules", "Build the APK game for both ABIs without packaging"),
        .create_game = apkGame,
        .assets = b.path("assets"),
        .identity = .{
            .application_id = app_id,
            .label = "GabKit Consumer",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
        },
    });
    b.step("apk", "Build and install the signed consumer APK").dependOn(
        &b.addInstallFile(apk, app_id ++ ".apk").step,
    );

    // Third-party SDKs: Play Billing and the AppLovin MAX core SDK (no mediation adapters) through Gradle.
    // `-Dfirebase-config` serves the SDK variant (`apk-sdk`) and the device check app (`apk-check`).
    const firebase_config = b.option([]const u8, "firebase-config", "google-services.json for the SDK variant and the check app (default: the fake placeholder)");
    const sdk_maven: host.AndroidMaven = .{
        .dependencies = &.{ "com.android.billingclient:billing:8.3.0", "com.applovin:applovin-sdk:13.7.0" },
        .java_sources = &.{b.path("sdk/java")},
        // GabKit's own glue: Play Billing, AppLovin MAX with UMP, Play Games sign-in and the Keystore credential store.
        .glue = .{
            .billing = true,
            .ads = true,
            .identity = true,
            .credentials = true,
            .connectivity = true,
            .notifications = true,
            // A placeholder: the real Play Games project id goes in with -Dplay-games-app-id (docs/host.md owner steps).
            // Placeholder too: the AdMob app id whose GDPR message UMP shows (-Dadmob-app-id, docs/ads.md "Consent").
            .admob_app_id = b.option([]const u8, "admob-app-id", "AdMob app id (ca-app-pub-...~...) for Google UMP in the SDK variant") orelse "ca-app-pub-0000000000000000~0000000000",
            .play_games_app_id = b.option([]const u8, "play-games-app-id", "Play Games project id (digits) for the SDK variant") orelse "000000000000",
            // Firebase Analytics and Crashlytics (dev channel: the demo's Firebase row). The committed JSON is a fake
            // placeholder project; a real one comes in with -Dfirebase-config=PATH and is copied only into the generated
            // Gradle project. Its client list must hold the SDK variant's application id (-Dsdk-app-id).
            .firebase = .{
                .google_services = if (firebase_config) |path| .{ .cwd_relative = path } else b.path("sdk/google-services.json"),
                .channel = .dev,
            },
        },
        .manifests = &.{ b.path("sdk/AndroidManifest.xml"), b.path("sdk/AndroidManifest2.xml") },
        .proguard_rules = &.{b.path("sdk/rules.pro")},
        .lock_dir = "sdk/lock",
    };
    // Test ids, keys and the license-tester account setup are in docs/host.md "Owner steps"; nothing real lives in the repo.
    // The SDK variant's package; a real Firebase or Play app sets its own (-Dsdk-app-id). Output names keep sdk_id.
    const sdk_app_id = b.option([]const u8, "sdk-app-id", "Application id of the SDK variant (default " ++ sdk_id ++ ")") orelse sdk_id;
    const demo_options = host.examples.storeDemoOptions(b, sdk_app_id);
    sdk_game_options = demo_options;
    const sdk_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .create_game = sdkGame,
        .assets = b.path("assets"),
        .symbols_dir = "sdk-symbols",
        .identity = .{
            .application_id = sdk_app_id,
            .label = "GabKit Consumer SDK",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
        },
        .maven = sdk_maven,
    });
    // Every JNI method the Zig glue looks up must exist in the dex with its exact signature (scripts/android-glue-check.py).
    const check_apk = b.addSystemCommand(&.{ "python3", "-I" });
    check_apk.addFileArg(dep.path("scripts/android-glue-check.py"));
    check_apk.addFileArg(sdk_app.apk);
    check_apk.addFileArg(dep.path("src/glue_methods.zig"));
    const check_aab = b.addSystemCommand(&.{ "python3", "-I" });
    check_aab.addFileArg(dep.path("scripts/android-glue-check.py"));
    check_aab.addFileArg(sdk_app.aab.?);
    check_aab.addFileArg(dep.path("src/glue_methods.zig"));
    const apk_sdk = b.step("apk-sdk", "Build the signed consumer APK with GabKit's store, ads and identity glue and check its JNI surface");
    apk_sdk.dependOn(&b.addInstallFile(sdk_app.apk, sdk_id ++ ".apk").step);
    apk_sdk.dependOn(&check_apk.step);
    const aab_sdk = b.step("aab-sdk", "Build the signed consumer AAB with GabKit's store, ads and identity glue and check its JNI surface");
    aab_sdk.dependOn(&b.addInstallFile(sdk_app.aab.?, sdk_id ++ ".aab").step);
    aab_sdk.dependOn(&check_aab.step);
    if (sdk_app.update_locks) |step| b.step("sdk-locks", "Rewrite the SDK variant's lock files in sdk/lock").dependOn(step);
    if (sdk_app.upload_symbols) |step| b.step("sdk-firebase-symbols", "Upload the SDK variant's native symbols to Crashlytics (network)").dependOn(step);
    // App Distribution with a placeholder app id. Credentials come from the environment; run it with GABKIT_FIREBASE_DRY_RUN=1.
    b.step("sdk-distribute", "Upload the SDK variant's mapping and symbols, then distribute it (dry run with GABKIT_FIREBASE_DRY_RUN=1)").dependOn(host.addAppDistribution(b, dep, .{
        .source = .{ .app = sdk_app },
        .firebase_app_id = placeholder_firebase_app_id,
        .groups = &.{"gabkit-testers"},
    }));

    // Firebase without ads (scripts/android-gradle-check.py firebase): the ad id permissions that Firebase Analytics
    // declares must be removed from the merged manifest. The fake placeholder config, no lock files.
    const noads_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .create_game = firebaseGame,
        .assets = b.path("assets"),
        .symbols_dir = "fbnoads-symbols",
        .identity = .{
            .application_id = "dev.gabkit.consumer.fbnoads",
            .label = "GabKit Consumer Firebase",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
        },
        .maven = .{ .glue = .{ .firebase = .{ .google_services = b.path("sdk/google-services.json"), .channel = .dev } } },
    });
    b.step("apk-firebase-noads", "Build the consumer APK with the Firebase glue and no ads (Gradle)").dependOn(
        &b.addInstallFile(noads_app.apk, "dev.gabkit.consumer.fbnoads.apk").step,
    );

    // Release signing check (scripts/android-gradle-check.py signing): a keystore path relative to this build root.
    if (b.option([]const u8, "release-keystore", "Keystore (relative to this build root) for apk-sdk-release")) |keystore| {
        const key_password_file = b.option([]const u8, "release-key-password-file", "Key password file for apk-sdk-release") orelse
            @panic("-Drelease-key-password-file is required with -Drelease-keystore");
        const release_app = host.addAndroidApp(b, dep, .{
            .optimize = optimize,
            .create_game = apkGame,
            .assets = b.path("assets"),
            .symbols_dir = "sdk-release-symbols",
            .identity = .{
                .application_id = sdk_id ++ "rel",
                .label = "GabKit Consumer SDK",
                .version_code = 1,
                .version_name = "1.0",
                .icons = icons,
                .signing = .{ .release = .{
                    .keystore = b.path(keystore),
                    .alias = "rel",
                    .store_password = .{ .env = "GK_TEST_STORE_PASSWORD" },
                    .key_password = .{ .file = key_password_file },
                } },
            },
            .maven = sdk_maven,
        });
        b.step("apk-sdk-release", "Build the release-signed SDK variant APK").dependOn(
            &b.addInstallFile(release_app.apk, sdk_id ++ "rel.apk").step,
        );
        b.step("aab-sdk-release", "Build the release-signed SDK variant AAB").dependOn(
            &b.addInstallFile(release_app.aab.?, sdk_id ++ "rel.aab").step,
        );
    }

    // The dev profile (docs/host.md "Android dev loop"): a debuggable APK with live control and the profiler and capture on, and
    // Effekseer (`host.efk`) through APK assets. Install it, start it, then `zig build apk-dev-ctl -- shot s.png`.
    const dev_assets = b.addWriteFiles();
    _ = dev_assets.addCopyDirectory(b.path("assets"), ".", .{});
    _ = dev_assets.addCopyFile(b.path("../data/efk/Simple_Sprite_FixedYAxis.efk"), "efk/Simple_Sprite_FixedYAxis.efk");
    _ = dev_assets.addCopyFile(b.path("../data/efk/Texture/Particle01.png"), "efk/Texture/Particle01.png");
    const dev_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .profile = .dev,
        .host = .{ .effekseer = true },
        .create_game = efkGame,
        .assets = dev_assets.getDirectory(),
        .symbols_dir = "dev-symbols",
        .identity = .{
            .application_id = dev_id,
            .label = "GabKit Consumer Dev",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
            .vibrate = true,
        },
    });
    b.step("apk-dev", "Build the dev-profile consumer APK (debuggable, live control, Effekseer)").dependOn(
        &b.addInstallFile(dev_app.apk, dev_id ++ ".apk").step,
    );
    b.step("apk-dev-ctl", "Run gk-ctl over adb against the running dev APK: zig build apk-dev-ctl -- <command>").dependOn(&dev_app.gk_ctl.?.step);
    // A dev app distributes only with allow_dev_profile: this step must refuse (scripts/android-gradle-check.py distribute).
    b.step("apk-dev-distribute", "Must refuse: a dev-profile app is not distributed by default").dependOn(host.addAppDistribution(b, dep, .{
        .source = .{ .app = dev_app },
        .firebase_app_id = placeholder_firebase_app_id,
    }));
    // The stage-5 emulator build: the dev profile with x86_64 opted in (it builds arm64-v8a only by default, GKIT-D139). Built only
    // when this step runs.
    const dev_emulator_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .profile = .dev,
        .abis = &.{ .arm64_v8a, .x86_64 },
        .host = .{ .effekseer = true },
        .create_game = efkGame,
        .assets = dev_assets.getDirectory(),
        .symbols_dir = "dev-emulator-symbols",
        .identity = .{
            .application_id = dev_id ++ "emulator",
            .label = "GabKit Consumer Dev Emulator",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
            .vibrate = true,
        },
    });
    b.step("apk-dev-emulator", "Build the dev-profile consumer APK with arm64-v8a and x86_64 (for an x86_64 emulator)").dependOn(
        &b.addInstallFile(dev_emulator_app.apk, dev_id ++ "emulator.apk").step,
    );
    // The same profile through Gradle: the debuggable build type and its own `-dev` work directory.
    const dev_gradle_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .profile = .dev,
        .create_game = firebaseGame,
        .assets = b.path("assets"),
        .symbols_dir = "dev-gradle-symbols",
        .identity = .{
            .application_id = dev_id ++ "gradle",
            .label = "GabKit Consumer Dev Gradle",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
            .vibrate = true,
        },
        .maven = .{ .shrink = false },
    });
    b.step("apk-dev-gradle", "Build the dev-profile consumer APK through Gradle (debuggable build type)").dependOn(
        &b.addInstallFile(dev_gradle_app.apk, dev_id ++ "gradle.apk").step,
    );

    // The 0.1.1 device check app (GKIT-80.5, CHECK.md): a dev-profile app with the Firebase glue (Crashlytics collects from the first launch;
    // analytics wait for consent, which this app never asks for), installed through App Distribution on a phone that blocks `adb install` and
    // driven with `gk-ctl --adb`. Its application id is `-Dsdk-app-id`, so it matches the `google-services.json` of `-Dfirebase-config`.
    const check_version_code = b.option(u32, "check-version-code", "versionCode of the check app (default 1)") orelse 1;
    const check_notes = b.option([]const u8, "check-release-notes", "Release notes of check-distribute (default: the subject of the last commit)");
    const check_app = host.addAndroidApp(b, dep, .{
        .optimize = optimize,
        .profile = .dev,
        .create_game = checkAndroidGame,
        .assets = b.path("assets"),
        .symbols_dir = "check-symbols",
        .identity = .{
            .application_id = sdk_app_id,
            .label = "GabKit Check",
            .version_code = check_version_code,
            .version_name = "0.3.0-rc.2-check",
            .orientation = .portrait,
            .icons = icons,
            .vibrate = true,
        },
        .maven = .{
            .glue = .{ .firebase = .{
                .google_services = if (firebase_config) |path| .{ .cwd_relative = path } else b.path("sdk/google-services.json"),
                .channel = .dev,
            } },
        },
    });
    b.step("apk-check", "Build the dev-profile 0.1.1 device check app (Firebase glue; -Dsdk-app-id, -Dfirebase-config, -Dcheck-version-code)").dependOn(
        &b.addInstallFile(check_app.apk, "gabkit-check.apk").step,
    );
    b.step("apk-check-ctl", "Run gk-ctl over adb against the running check app: zig build apk-check-ctl -Dsdk-app-id=ID -- <command>").dependOn(&check_app.gk_ctl.?.step);
    const check_notes_file: ?std.Build.LazyPath = if (check_notes) |notes| b.addWriteFiles().add("check-release-notes.txt", notes) else null;
    b.step("check-distribute", "Distribute the check app to the App Distribution group `all` (-Dcheck-release-notes=TEXT; dry run with GABKIT_FIREBASE_DRY_RUN=1)").dependOn(host.addAppDistribution(b, dep, .{
        .source = .{ .app = check_app },
        .groups = &.{"all"},
        .release_notes_file = check_notes_file,
        .allow_dev_profile = true,
    }));

    // A release-profile app on a Debug build: addHost's Debug defaults (live control, capture) must not reach it
    // (scripts/android-gradle-check.py profiles).
    const release_debug_app = host.addAndroidApp(b, dep, .{
        .optimize = .debug,
        .create_game = apkGame,
        .assets = b.path("assets"),
        .symbols_dir = "release-debug-symbols",
        .identity = .{
            .application_id = dev_id ++ "reldebug",
            .label = "GabKit Consumer Release Debug",
            .version_code = 1,
            .version_name = "1.0",
            .icons = icons,
        },
    });
    b.step("apk-release-debug", "Build a release-profile consumer APK with optimize = .debug (no live control)").dependOn(
        &b.addInstallFile(release_debug_app.apk, dev_id ++ "reldebug.apk").step,
    );

    const stress_apk = host.addAndroidApk(b, dep, .{
        .optimize = .fast,
        .create_game = stressGame,
        .assets = b.path("text-stress-assets"),
        .symbols_dir = "text-stress-symbols",
        .identity = .{
            .application_id = stress_id,
            .label = "GabKit Text Stress",
            .version_code = 1,
            .version_name = "1.0",
            .orientation = .portrait,
            .icons = icons,
        },
    });
    b.step("text-stress-apk", "Build and install the signed Android text stress APK").dependOn(
        &b.addInstallFile(stress_apk, stress_id ++ ".apk").step,
    );

    const smoke = host.addAndroidSmoke(b, dep, .{
        .apk = apk,
        .app_id = app_id,
        .expect_logs = &.{ "GabKit first frame submitted", "GabKit asset (23 bytes): GabKit asset round trip" },
        .lifecycle_logs = .{
            .background = "GabKit lifecycle .background",
            .foreground = "GabKit lifecycle .foreground",
            .resumed = "GabKit resumed frame submitted",
        },
        .artifacts = dep.path("artifacts"),
    });
    b.step("android-smoke", "Install and exercise the APK in an isolated Android emulator").dependOn(smoke);
}

fn mobileGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = dep.path("example/mobile.zig"),
        .target = target,
        .optimize = optimize,
    });
}

/// Each profile's `addAssets` result, in `addGame`'s order (dev, release).
var baked_assets: [2]?host.gabkit_build.BakedAssets = .{ null, null };

/// The desktop game: the example plus a typed-id module baked from `bake/`, the asset bake called from `create_game`.
fn desktopGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    const assets = host.gabkit_build.addAssets(b, core, .{ .source = b.path("bake"), .packs = &.{"main"} });
    baked_assets[if (baked_assets[0] == null) 0 else 1] = assets;
    const example = mobileGame(b, dep, target, optimize);
    example.addImport("gk_host", dep.module("gk_host"));
    return b.createModule(.{
        .root_source_file = b.addWriteFiles().add("desktop_game.zig",
            \\const example = @import("example");
            \\pub const panic = example.panic;
            \\pub const main = example.main;
            \\comptime {
            \\    _ = @import("assets").entries;
            \\}
        ),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "example", .module = example }, .{ .name = "assets", .module = assets.zig_module } },
    });
}

fn apkGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const example = mobileGame(b, dep, target, optimize);
    example.addImport("gk_host", modules.gk_host);
    example.omit_frame_pointer = false;
    return b.createModule(.{
        .root_source_file = b.addWriteFiles().add("apk_game.zig",
            \\const example = @import("example");
            \\pub const panic = example.panic;
            \\comptime {
            \\    _ = example;
            \\    _ = @import("host_from_dependency").sdl.SDL_Log;
            \\}
        ),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "example", .module = example },
            // The app's own host: a second dependency instance (other options, as on a Debug release app) is refused at configure time.
            .{ .name = "host_from_dependency", .module = modules.gk_host },
        },
    });
}

/// The dev app's game: Effekseer through APK assets (`src/efk_game.zig`), on the app's own `gk_host`.
fn efkGame(
    b: *std.Build,
    _: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const game = b.createModule(.{
        .root_source_file = b.path("src/efk_game.zig"),
        .target = target,
        .optimize = optimize,
    });
    game.addImport("gk_host", modules.gk_host);
    game.omit_frame_pointer = false;
    return game;
}

/// `apkGame` without its second host instance: with the Firebase glue the app's `gk_host` has other options than the
/// dependency's default one, and both would claim the same root file.
fn firebaseGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const example = mobileGame(b, dep, target, optimize);
    example.addImport("gk_host", modules.gk_host);
    example.omit_frame_pointer = false;
    return b.createModule(.{
        .root_source_file = b.addWriteFiles().add("firebase_game.zig",
            \\const example = @import("example");
            \\pub const panic = example.panic;
            \\comptime { _ = example; }
        ),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "example", .module = example }},
    });
}

var sdk_game_options: ?*std.Build.Module = null;

/// The SDK variant's game: the store, ads and identity demo with the build's ids (`host.examples.storeDemoOptions`).
fn sdkGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const demo = b.createModule(.{
        .root_source_file = dep.path("example/store_demo.zig"),
        .target = target,
        .optimize = optimize,
    });
    demo.addImport("gk_host", modules.gk_host);
    demo.addImport("store_demo_options", sdk_game_options.?);
    demo.omit_frame_pointer = false;
    return b.createModule(.{
        .root_source_file = b.addWriteFiles().add("sdk_game.zig",
            \\const demo = @import("demo");
            \\pub const panic = demo.panic;
            \\comptime { _ = demo; }
        ),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "demo", .module = demo }},
    });
}

fn stressGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    _: host.AndroidApkModules,
) *std.Build.Module {
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = dep.path("tools/text-stress-android.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gk_rng", .module = core.module("gk_rng") }},
    });
}

/// The check game's module (`src/check_game.zig`) with its two logic imports; `gk_host` is added by the caller.
fn checkModule(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const core = dep.builder.dependency("gabkit", .{ .target = target, .optimize = optimize });
    return b.createModule(.{
        .root_source_file = b.path("src/check_game.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gk_touch", .module = core.module("gk_touch") },
            .{ .name = "gk_parts", .module = core.module("gk_parts") },
        },
    });
}

fn checkDesktopGame(b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return checkModule(b, dep, target, optimize);
}

fn checkAndroidGame(
    b: *std.Build,
    dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: host.AndroidApkModules,
) *std.Build.Module {
    const game = checkModule(b, dep, target, optimize);
    game.addImport("gk_host", modules.gk_host);
    game.omit_frame_pointer = false;
    return game;
}

/// `check-smoke`: the check game headless at a phone preset under `check/check.zon`, which drives the stick and both buttons and
/// compares every probe through the game's `check.assert`; its shot is `zig-out/check-smoke/check.png`.
fn addCheckSmoke(b: *std.Build, game: host.Game) void {
    const run = b.addRunArtifact(game.release);
    run.addArg("--gk-script");
    run.addFileArg(b.path("check/check.zon"));
    run.addArgs(&.{ "--gk-headless", "--gk-device", "pixel3xl_landscape_left", "--gk-out" });
    run.addArg("zig-out/check-smoke");
    run.setEnvironmentVariable("XDG_DATA_HOME", "zig-out/check-smoke/prefs");
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.stdio = .inherit;
    b.step("check-smoke", "Run the 0.1.1 device check game headless under check/check.zon and compare every probe").dependOn(&run.step);
}
