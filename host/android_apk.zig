const std = @import("std");
const Android = @import("sdl_android.zig");
const Build = std.Build;
const Path = Build.LazyPath;
const Run = Build.Step.Run;

pub const Modules = struct {
    gk_host: *Build.Module,
    gk_ui: *Build.Module,
    asset_ndk: *Build.Module,
};

pub const Options = struct {
    identity: Identity,
    optimize: std.builtin.OptimizeMode = .safe,
    build_tools_version: []const u8 = "36.0.0",
    assets: ?Path = null,
    stored_asset_extensions: []const []const u8 = &.{ "png", "ogg", "mp3", "webp", "ktx", "zip", "jpg", "jpeg", "wav", "opus", "ktx2", "mp4", "webm" },
    symbols_dir: []const u8 = "symbols",
    /// Third-party SDKs and game Java/Kotlin glue. Non-empty selects the Gradle packaging path (android_gradle.zig).
    maven: Maven = .{},
    /// Also build both native libraries when this step runs, with only the NDK required.
    native_step: ?*Build.Step = null,
    create_game: *const fn (*Build, *Build.Dependency, Build.ResolvedTarget, std.builtin.OptimizeMode, Modules) *Build.Module,
};

/// Maven dependencies and the game's own Android sources. Any field set routes the build through Gradle.
pub const Maven = struct {
    /// Exact `group:artifact:version` coordinates (AAR or JAR); no version ranges. Transitive dependencies resolve through Gradle.
    dependencies: []const []const u8 = &.{},
    /// Maven repository URLs searched after Google Maven and Maven Central.
    repositories: []const []const u8 = &.{},
    /// Roots of Java and Kotlin source trees (package folders below each root) compiled into the app.
    java_sources: []const Path = &.{},
    /// Manifest fragments: complete AndroidManifest.xml files merged into the app manifest.
    manifests: []const Path = &.{},
    /// Android `res` directories merged with the generated resources.
    resources: []const Path = &.{},
    /// R8 rules (ProGuard syntax) added to GabKit's keep rules and the libraries' consumer rules.
    proguard_rules: []const Path = &.{},
    /// Source directory (relative to the build root) holding `gradle.lockfile` and `verification-metadata.xml`.
    /// Write them with `addAndroidLockUpdate`; builds then fail on any dependency or checksum change.
    lock_dir: ?[]const u8 = null,
    /// Run R8 minification and resource shrinking on the release build (default on; `false` alone also selects Gradle).
    shrink: bool = true,
    /// GabKit's own store, ads and identity glue (docs/host.md "Store, ads and identity"). Each flag adds the glue's Java
    /// sources, its Maven dependencies, its manifest permissions and its R8 keep rules, and selects the Gradle path.
    glue: Glue = .{},

    pub fn isEmpty(m: Maven) bool {
        return m.dependencies.len == 0 and m.repositories.len == 0 and m.java_sources.len == 0 and
            m.manifests.len == 0 and m.resources.len == 0 and m.proguard_rules.len == 0 and
            m.lock_dir == null and m.shrink and !m.glue.any();
    }
};

/// Opt-in host glue. Default off: a game without store, ads or identity builds exactly as before.
pub const Glue = struct {
    /// Google Play Billing (billing 8.x) behind `gk_host.store`.
    billing: bool = false,
    /// AppLovin MAX core SDK and Google UMP behind `gk_host.ads`. Mediation adapters are the game's own dependencies.
    ads: bool = false,
    /// Play Games Services v2 sign-in behind `gk_host.identity`. Needs `play_games_app_id`.
    identity: bool = false,
    /// Keystore-backed credential storage behind `gk_host.credentials` (no dependencies).
    credentials: bool = false,
    /// The Play Games project id from the Play Console (digits). From the game's build config, never a literal in
    /// source; written to the manifest as `com.google.android.gms.games.APP_ID` through a string resource.
    play_games_app_id: ?[]const u8 = null,
    /// The AdMob app id (`ca-app-pub-<16 digits>~<10 digits>`) whose published GDPR message Google UMP shows through
    /// MAX. Needed with `ads`; written as `com.google.android.gms.ads.APPLICATION_ID` meta-data through a string
    /// resource. From the game's build config, never a literal in source (docs/ads.md "Consent").
    admob_app_id: ?[]const u8 = null,
    /// Firebase Analytics and Crashlytics behind `gk_host.analytics` and `gk_host.firebase` (docs/host.md "Firebase").
    firebase: ?Firebase = null,

    pub fn any(g: Glue) bool {
        return g.billing or g.ads or g.identity or g.credentials or g.firebase != null;
    }
};

/// The firebase glue: Firebase BoM 35.2.0 (firebase-analytics 24.0.0, firebase-crashlytics-ndk 21.1.0), the
/// google-services and Crashlytics Gradle plugins, and GabKit's `GkFirebase` glue. One Firebase project per game; the
/// channel tells dev, beta and release builds apart.
pub const Firebase = struct {
    /// The game's `google-services.json`, from its build config (a path option); copied only into the generated Gradle
    /// project, never into the repo. Its `client` list must hold the app's applicationId.
    google_services: Path,
    /// Sent as the `gk_channel` user property. `release` makes `host.firebase.testCrash` a compile error and
    /// `host.firebase.offer_crash_share` false.
    channel: Channel,
    crashlytics: bool = true,
    analytics: bool = true,
    /// `consent_first` (the default): Analytics collection and analytics storage stay off until the game passes consent
    /// (`host.firebase.grantConsent`); Crashlytics is on. `on`: Analytics collects from the first launch.
    collection: Collection = .consent_first,
    /// With `ads` glue: each MAX impression's revenue is logged as Firebase's `ad_impression` (USD, `appLovin`).
    forward_ad_revenue: bool = true,

    pub const Channel = enum { dev, beta, release };
    pub const Collection = enum { consent_first, on };
};

pub const SmokeOptions = struct {
    apk: Path,
    app_id: []const u8,
    activity: []const u8 = ".MainActivity",
    expect_logs: []const []const u8 = &.{},
    lifecycle_logs: ?struct {
        background: []const u8,
        foreground: []const u8,
        resumed: []const u8,
    } = null,
    artifacts: ?Path = null,
};

pub fn addSmoke(b: *Build, dep: *Build.Dependency, options: SmokeOptions) *Build.Step {
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(dep.path("scripts/android-smoke.py"));
    run.addFileArg(options.apk);
    run.addArgs(&.{ options.app_id, options.activity });
    run.addDirectoryArg2(.cache_root, .{ .make_absolute = true });
    run.addDirectoryArg2(options.artifacts orelse .cache_root, .{ .make_absolute = true });
    if (options.lifecycle_logs) |logs| {
        run.addArgs(&.{ "--lifecycle-logs", logs.background, logs.foreground, logs.resumed });
    }
    for (options.expect_logs) |marker| run.addArg(b.fmt("--expect-log={s}", .{marker}));
    run.has_side_effects = true;
    return &run.step;
}

pub const Identity = struct {
    application_id: []const u8,
    label: []const u8,
    version_code: u32,
    version_name: []const u8,
    min_sdk: u32 = 29,
    target_sdk: u32 = 35,
    orientation: enum { portrait, landscape, sensorPortrait, sensorLandscape, unspecified } = .portrait,
    icons: []const Icon,
    permissions: []const []const u8 = &.{},
    /// Null picks `singleInstance` on the Gradle-free path and `singleTask` on the Gradle path: SDK activities
    /// (ads, billing) must join the game's task, which `singleInstance` would put them out of.
    launch_mode: ?LaunchMode = null,
    signing: union(enum) {
        debug,
        release: struct {
            keystore: Path,
            alias: []const u8,
            store_password: Password,
            key_password: ?Password = null,
        },
    } = .debug,
};

pub const LaunchMode = enum { standard, singleTop, singleTask, singleInstance };

pub const Icon = struct {
    density: enum { ldpi, mdpi, hdpi, xhdpi, xxhdpi, xxxhdpi },
    path: []const u8,
};

pub const Password = union(enum) {
    env: []const u8,
    file: []const u8,
};

pub fn sdkRoot(b: *Build) []const u8 {
    return b.graph.environ_map.get("ANDROID_HOME") orelse
        b.graph.environ_map.get("ANDROID_SDK_ROOT") orelse
        b.fmt("{s}/Android/Sdk", .{b.graph.environ_map.get("HOME") orelse "."});
}

pub const Sdk = struct {
    android_jar: Path,
    aapt2: []const u8,
    d8: Path,
    zipalign: []const u8,
    apksigner: Path,
    java: []const u8,
    javac: []const u8,
    jar: []const u8,
    debug_key: ?struct { keytool: []const u8, directory: Path },

    pub fn init(b: *Build, options: Options) union(enum) { found: Sdk, missing: []const u8 } {
        const root = sdkRoot(b);
        const platform = b.fmt("{s}/platforms/android-{d}/android.jar", .{ root, options.identity.target_sdk });
        const tools = b.pathJoin(&.{ root, "build-tools", options.build_tools_version });
        const exe = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
        const aapt2 = b.fmt("{s}/aapt2{s}", .{ tools, exe });
        const zipalign = b.fmt("{s}/zipalign{s}", .{ tools, exe });
        const d8 = b.pathJoin(&.{ tools, "lib", "d8.jar" });
        const apksigner = b.pathJoin(&.{ tools, "lib", "apksigner.jar" });
        for ([_][]const u8{ platform, d8, apksigner, aapt2, zipalign }) |file| {
            if (!isFile(b, file)) return .{ .missing = b.fmt("Android APK requires {s}", .{file}) };
        }
        var sdk: Sdk = .{
            .android_jar = b.graph.cwdRelativePath(platform),
            .aapt2 = aapt2,
            .d8 = b.graph.cwdRelativePath(d8),
            .zipalign = zipalign,
            .apksigner = b.graph.cwdRelativePath(apksigner),
            .java = undefined,
            .javac = undefined,
            .jar = undefined,
            .debug_key = null,
        };
        inline for (.{ "java", "javac", "jar" }) |name| {
            @field(sdk, name) = b.findProgram(.{ .names = &.{name} }) orelse
                return .{ .missing = "Android APK requires a JDK with " ++ name ++ " on PATH" };
        }
        if (options.identity.signing == .debug) {
            const keytool = b.findProgram(.{ .names = &.{"keytool"} }) orelse
                return .{ .missing = "Android debug signing requires keytool on PATH" };
            const home_var = if (b.graph.host.result.os.tag == .windows) "USERPROFILE" else "HOME";
            const directory = b.graph.environ_map.get("ANDROID_USER_HOME") orelse directory: {
                const home = b.graph.environ_map.get(home_var) orelse
                    return .{ .missing = b.fmt("Android debug signing requires ANDROID_USER_HOME or {s}", .{home_var}) };
                break :directory b.pathJoin(&.{ home, ".android" });
            };
            sdk.debug_key = .{
                .keytool = keytool,
                .directory = b.graph.cwdRelativePath(directory),
            };
        }
        return .{ .found = sdk };
    }
};

pub fn isFile(b: *Build, path: []const u8) bool {
    b.graph.poisonCache();
    const stat = std.Io.Dir.cwd().statFile(b.graph.io, path, .{}) catch return false;
    return stat.kind == .file;
}

pub fn validate(b: *Build, id: Identity) ?[]const u8 {
    if (!validApplicationId(id.application_id)) return "Android APK application_id must have two or more valid Java package segments";
    if (id.version_code == 0 or id.version_code > std.math.maxInt(i32)) return "Android APK version_code must be in 1...2147483647";
    if (id.min_sdk < 29 or id.target_sdk < id.min_sdk) return "Android APK requires target_sdk >= min_sdk >= 29";
    if (id.target_sdk < 34) return "Android APK requires target_sdk >= 34 for the SDL activity manifest";
    if (id.icons.len == 0) return "Android APK requires at least one density-specific PNG icon";
    var densities: std.EnumSet(@FieldType(Icon, "density")) = .empty;
    for (id.icons) |icon| {
        if (densities.contains(icon.density)) return b.fmt("Duplicate Android icon density: {t}", .{icon.density});
        densities.insert(icon.density);
        const path = if (std.fs.path.isAbsolute(icon.path))
            icon.path
        else
            b.root.joinString(b.allocator, icon.path) catch @panic("out of memory");
        if (!std.mem.endsWith(u8, icon.path, ".png") or !isFile(b, path)) {
            return b.fmt("Android APK requires an existing PNG icon: {s}", .{path});
        }
    }
    return null;
}

fn validApplicationId(id: []const u8) bool {
    if (std.mem.indexOfScalar(u8, id, '.') == null) return false;
    var segments = std.mem.splitScalar(u8, id, '.');
    while (segments.next()) |segment| {
        if (segment.len == 0 or !std.ascii.isAlphabetic(segment[0])) return false;
        for (segment[1..]) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
        }
        const keywords = "abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null";
        var reserved = std.mem.tokenizeScalar(u8, keywords, ' ');
        while (reserved.next()) |keyword| {
            if (std.mem.eql(u8, segment, keyword)) return false;
        }
    }
    return true;
}

pub fn failed(b: *Build, message: []const u8) Path {
    const files = b.addWriteFiles();
    files.step.dependOn(&b.addFail(message).step);
    return files.add("unavailable.apk", "");
}

pub const sdl_java_classes = [_][]const u8{
    "HIDDevice",       "HIDDeviceBLESteamController", "HIDDeviceManager", "HIDDeviceUSB",       "SDL",              "SDLActivity",
    "SDLAudioManager", "SDLControllerManager",        "SDLDummyEdit",     "SDLInputConnection", "SDLSensorManager", "SDLSurface",
};

pub fn package(b: *Build, dep: *Build.Dependency, sdl: *Build.Dependency, sdk: Sdk, options: Options, libs: [2]Path, ndk: Android) Path {
    const id = options.identity;
    const activity = activitySource(b, id);
    const src_manifest = b.addWriteFiles().add("AndroidManifest.xml", manifest(b, id, false));
    const res = resourceFiles(b, id);

    const javac = command(b, sdk.javac);
    javac.addArgs(&.{ "-J-XX:-UsePerfData", "--release", "11", "-encoding", "UTF-8", "-classpath" });
    javac.addFileArg(sdk.android_jar);
    javac.addArg("-d");
    const classes = javac.addOutputDirectoryArg("classes");
    javac.addFileArg(activity);
    for (sdl_java_classes) |name| {
        javac.addFileArg(sdl.path(b.fmt("android-project/app/src/main/java/org/libsdl/app/{s}.java", .{name})));
    }

    const jar = command(b, sdk.jar);
    jar.addArgs(&.{ "-J-XX:-UsePerfData", "--create", "--date=1980-01-01T00:00:02Z", "--file" });
    const classes_jar = jar.addOutputFileArg("classes.jar");
    jar.addArg("-C");
    jar.addDirectoryArg(classes);
    jar.addArg(".");

    const d8 = javaTool(b, sdk.java, sdk.d8, "com.android.tools.r8.D8");
    d8.addArgs(&.{ "--min-api", b.fmt("{d}", .{id.min_sdk}), "--lib" });
    d8.addFileArg(sdk.android_jar);
    d8.addArg("--output");
    const dex = d8.addOutputFileArg("dex.zip");
    d8.addFileArg(classes_jar);

    const compile = command(b, sdk.aapt2);
    compile.addArgs(&.{ "compile", "--dir" });
    compile.addDirectoryArg(res.getDirectory().path(b, "res"));
    compile.addArg("-o");
    const resources = compile.addOutputFileArg("resources.zip");

    const link = command(b, sdk.aapt2);
    link.addArgs(&.{ "link", "-I" });
    link.addFileArg(sdk.android_jar);
    link.addArg("--manifest");
    link.addFileArg(src_manifest);
    link.addArg("-o");
    const base = link.addOutputFileArg("base.apk");
    link.addFileArg(resources);

    const pack = apkTool(b, dep, sdk.java, "pack");
    const unaligned = pack.addOutputFileArg("unaligned.apk");
    pack.addFileArg(base);
    pack.addFileArg(dex);
    const stripped = stripLibs(b, ndk, options, libs);
    for (stripped.libs) |lib| pack.addFileArg(lib);
    const report = stripped.report;
    if (options.assets) |assets| {
        pack.addDirectoryArg(stageAssets(b, dep, sdk, assets));
        pack.addArgs(options.stored_asset_extensions);
    }

    const align_apk = command(b, sdk.zipalign);
    align_apk.addArgs(&.{ "-P", "16", "4" });
    align_apk.addFileArg(unaligned);
    const aligned = align_apk.addOutputFileArg("aligned.apk");

    return signApk(b, dep, sdk, id, aligned, &report.step);
}

/// Signs an aligned APK with APK Signature Scheme v2 and v3. `after` runs first (symbol install and build ID report).
pub fn signApk(b: *Build, dep: *Build.Dependency, sdk: Sdk, id: Identity, aligned: Path, after: ?*Build.Step) Path {
    const sign = javaTool(b, sdk.java, sdk.apksigner, "com.android.apksigner.ApkSignerTool");
    if (after) |step| sign.step.dependOn(step);
    sign.addArg("sign");
    switch (id.signing) {
        .debug => {
            const debug_key = sdk.debug_key.?;
            sign.step.dependOn(&debugKeyStep(b, dep, sdk).step);
            sign.addArg("--ks");
            sign.addFileArg(debug_key.directory.path(b, "debug.keystore"));
            sign.addArgs(&.{ "--ks-key-alias", "androiddebugkey", "--ks-pass", "pass:android", "--key-pass", "pass:android" });
        },
        .release => |release| {
            sign.setCwd(b.path("."));
            sign.addArg("--ks");
            sign.addFileArg(release.keystore);
            sign.addArgs(&.{ "--ks-key-alias", release.alias, "--ks-pass" });
            addPassword(b, sign, release.store_password);
            if (release.key_password) |password| {
                sign.addArg("--key-pass");
                addPassword(b, sign, password);
            }
        },
    }
    sign.addArgs(&.{
        "--v1-signing-enabled", "false", "--v2-signing-enabled", "true",
        "--v3-signing-enabled", "true",  "--v4-signing-enabled", "false",
        "--out",
    });
    const apk = sign.addOutputFileArg(b.fmt("{s}.apk", .{id.application_id}));
    sign.addFileArg(aligned);
    return apk;
}

/// The generated `res/` tree: label, version name and launcher icons.
pub fn resourceFiles(b: *Build, id: Identity) *Build.Step.WriteFile {
    const res = b.addWriteFiles();
    _ = res.add("res/values/strings.xml", b.fmt(
        \\<resources>
        \\  <string name="gk_app_label">"{s}"</string>
        \\  <string name="gk_version_name">"{s}"</string>
        \\</resources>
    , .{ escape(b, id.label, true), escape(b, id.version_name, true) }));
    for (id.icons) |icon| {
        const path = if (std.fs.path.isAbsolute(icon.path)) b.graph.cwdRelativePath(icon.path) else b.path(icon.path);
        _ = res.addCopyFile(path, b.fmt("res/mipmap-{t}/gk_launcher.png", .{icon.density}));
    }
    return res;
}

pub const Stripped = struct { libs: [2]Path, report: *Run };

/// Installs the unstripped libraries as symbols, strips the APK copies and prints their build IDs.
pub fn stripLibs(b: *Build, ndk: Android, options: Options, libs: [2]Path) Stripped {
    const report = command(b, ndk.tool(b, "llvm-readelf"));
    report.addArg("--notes");
    report.has_side_effects = true;
    var result: Stripped = .{ .libs = undefined, .report = report };
    for ([_][]const u8{ "arm64-v8a", "x86_64" }, libs, &result.libs) |abi, lib, *out| {
        const symbols = b.addInstallFile(lib, b.pathJoin(&.{ options.symbols_dir, abi, "libmain.so" }));
        report.step.dependOn(&symbols.step);

        const strip = command(b, ndk.tool(b, "llvm-strip"));
        strip.addArgs(&.{ "--strip-all", "-o" });
        const stripped = strip.addOutputFileArg(b.fmt("{s}-libmain.so", .{abi}));
        strip.addFileArg(lib);
        report.addFileArg(stripped);
        out.* = stripped;
    }
    return result;
}

pub fn activitySource(b: *Build, id: Identity) Path {
    return b.addWriteFiles().add("MainActivity.java", b.fmt(
        \\package {s};
        \\
        \\import android.content.Intent;
        \\import android.os.Build;
        \\import android.os.Bundle;
        \\import android.os.Handler;
        \\import android.os.Looper;
        \\import android.util.Log;
        \\import android.view.WindowInsets;
        \\import android.view.WindowManager;
        \\
        \\public final class MainActivity extends org.libsdl.app.SDLActivity {{
        \\    private final Handler shareHandler = new Handler(Looper.getMainLooper());
        \\    private boolean resumed;
        \\
        \\    /** On-screen keyboard height in pixels from the window bottom. Native code polls it (host/src/keyboard.zig). */
        \\    public static volatile int gkKeyboardBottom;
        \\
        \\    @Override
        \\    protected String[] getLibraries() {{
        \\        return new String[] {{ "main" }};
        \\    }}
        \\
        \\    @Override
        \\    protected void onCreate(Bundle savedInstanceState) {{
        \\        super.onCreate(savedInstanceState);
        \\        if (mLayout == null) return; // SDL could not load; it shows its own error
        \\        // Android 10 has no typed insets: the system pans the window there and the inset stays 0.
        \\        if (Build.VERSION.SDK_INT >= 30) {{
        \\            // The game moves its own content, so the system must neither pan nor resize the window.
        \\            getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING);
        \\            mLayout.setOnApplyWindowInsetsListener((view, insets) -> {{
        \\                gkKeyboardBottom = insets.isVisible(WindowInsets.Type.ime())
        \\                    ? insets.getInsets(WindowInsets.Type.ime()).bottom : 0;
        \\                return view.onApplyWindowInsets(insets);
        \\            }});
        \\        }}
        \\    }}
        \\
        \\    @Override
        \\    protected void onResume() {{
        \\        super.onResume();
        \\        resumed = true;
        \\    }}
        \\
        \\    @Override
        \\    protected void onPause() {{
        \\        resumed = false;
        \\        super.onPause();
        \\    }}
        \\
        \\    public boolean gkShareText(String title, String body) {{
        \\        return shareHandler.post(() -> {{
        \\            if (!resumed || isFinishing() || isDestroyed()) {{
        \\                Log.w("GabKit", "Skipped the share sheet because the activity is paused or closing");
        \\                return;
        \\            }}
        \\            try {{
        \\                Intent send = new Intent(Intent.ACTION_SEND);
        \\                send.setType("text/plain");
        \\                send.putExtra(Intent.EXTRA_TITLE, title);
        \\                send.putExtra(Intent.EXTRA_SUBJECT, title);
        \\                send.putExtra(Intent.EXTRA_TEXT, body);
        \\                startActivity(Intent.createChooser(send, title));
        \\            }} catch (RuntimeException failure) {{
        \\                Log.w("GabKit", "Could not open the share sheet", failure);
        \\            }}
        \\        }});
        \\    }}
        \\}}
    , .{id.application_id}));
}

/// Validates and stages the asset tree under a path keyed by its contents; the result holds `assets/`.
pub fn stageAssets(b: *Build, dep: *Build.Dependency, sdk: Sdk, assets: Path) Path {
    // Validate the source on every build: WriteFile ignores links even when its staged tree is cached.
    const check_assets = apkTool(b, dep, sdk.java, "check-assets");
    check_assets.addDirectoryArg(assets);
    check_assets.has_side_effects = true;
    // A Run directory argument hashes its path. Stage the tree under a path keyed by its contents.
    const stage = b.addWriteFiles();
    stage.step.dependOn(&check_assets.step);
    _ = stage.addCopyDirectory(assets, "assets", .{});
    return stage.getDirectory();
}

/// Creates the shared debug keystore when missing; the keystore is `<debug_key.directory>/debug.keystore`.
pub fn debugKeyStep(b: *Build, dep: *Build.Dependency, sdk: Sdk) *Run {
    const debug_key = sdk.debug_key.?;
    const key = apkTool(b, dep, sdk.java, "debug-key");
    key.addDirectoryArg2(debug_key.directory, .{ .make_absolute = true });
    key.addFileArg2(b.graph.cwdRelativePath(debug_key.keytool), .{ .make_absolute = true });
    key.has_side_effects = true;
    return key;
}

fn command(b: *Build, executable: []const u8) *Run {
    const run = b.addSystemCommand(&.{executable});
    run.addFileInput(b.graph.cwdRelativePath(executable));
    return run;
}

fn javaTool(b: *Build, java: []const u8, jar: Path, main: []const u8) *Run {
    const run = command(b, java);
    run.addArgs(&.{ "-XX:-UsePerfData", "--enable-native-access=ALL-UNNAMED" });
    run.addDirectoryArg2(.cache_root, .{ .prefix = "-Djava.io.tmpdir=", .make_absolute = true });
    run.addArg("-cp");
    run.addFileArg(jar);
    run.addArg(main);
    return run;
}

pub fn apkTool(b: *Build, dep: *Build.Dependency, java: []const u8, action: []const u8) *Run {
    const run = command(b, java);
    run.addArg("-XX:-UsePerfData");
    run.addDirectoryArg2(.cache_root, .{ .prefix = "-Djava.io.tmpdir=", .make_absolute = true });
    run.addFileArg(dep.path("tools/AndroidApk.java"));
    run.addArg(action);
    return run;
}

fn addPassword(b: *Build, run: *Run, password: Password) void {
    switch (password) {
        .env => |name| run.addArg(b.fmt("env:{s}", .{name})),
        // Passwords only unlock the key. A file argument would persist a digest of the secret.
        .file => |path| run.addArg(b.fmt("file:{s}", .{path})),
    }
}

/// `gradle` drops what AGP generates from `build.gradle.kts`: package, version, uses-sdk and native library extraction.
pub fn manifest(b: *Build, id: Identity, gradle: bool) []const u8 {
    var permissions: std.ArrayList(u8) = .empty;
    for (id.permissions) |permission| {
        permissions.appendSlice(b.allocator, b.fmt("    <uses-permission android:name=\"{s}\" />\n", .{
            escape(b, permission, false),
        })) catch @panic("out of memory");
    }
    return b.fmt(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android"{s}>
        \\{s}    <uses-feature android:name="android.hardware.vulkan.version"
        \\        android:version="0x00401000" android:required="true" />
        \\    <uses-feature android:name="android.hardware.touchscreen" android:required="false" />
        \\{s}    <application android:label="@string/gk_app_label" android:icon="@mipmap/gk_launcher"
        \\        {s}android:hardwareAccelerated="true" android:isGame="true" android:appCategory="game"
        \\        android:enableOnBackInvokedCallback="false"
        \\        android:theme="@android:style/Theme.Material.NoActionBar.Fullscreen">
        \\        <activity android:name=".MainActivity" android:exported="true" android:launchMode="{t}"
        \\            android:configChanges="mcc|mnc|touchscreen|colorMode|layoutDirection|locale|grammaticalGender|fontScale|fontWeightAdjustment|orientation|uiMode|screenLayout|screenSize|smallestScreenSize|keyboard|keyboardHidden|navigation|density"
        \\            android:screenOrientation="{t}">
        \\            <intent-filter>
        \\                <action android:name="android.intent.action.MAIN" />
        \\                <category android:name="android.intent.category.LAUNCHER" />
        \\            </intent-filter>
        \\        </activity>
        \\    </application>
        \\</manifest>
    , .{
        if (gradle) "" else b.fmt("\n    package=\"{s}\" android:versionCode=\"{d}\" android:versionName=\"@string/gk_version_name\"", .{ id.application_id, id.version_code }),
        if (gradle) "" else b.fmt("    <uses-sdk android:minSdkVersion=\"{d}\" android:targetSdkVersion=\"{d}\" />\n", .{ id.min_sdk, id.target_sdk }),
        permissions.items,
        if (gradle) "" else "android:extractNativeLibs=\"false\" ",
        id.launch_mode orelse (if (gradle) LaunchMode.singleTask else LaunchMode.singleInstance),
        id.orientation,
    });
}

fn escape(b: *Build, raw: []const u8, resource: bool) []const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (raw) |byte| {
        const replacement: []const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => if (resource) "\\&quot;" else "&quot;",
            '\\' => if (resource) "\\\\" else "\\",
            '\n' => if (resource) "\\n" else "&#10;",
            '\r' => if (resource) "\\r" else "&#13;",
            '\t' => if (resource) "\\t" else "&#9;",
            else => &.{byte},
        };
        escaped.appendSlice(b.allocator, replacement) catch @panic("out of memory");
    }
    return escaped.items;
}
