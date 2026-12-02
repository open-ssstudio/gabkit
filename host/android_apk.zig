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
    /// The host package's options for both ABIs (`addGame`'s `GameOptions.host`). Only options the game set reach the host
    /// dependency, so the default gives the dependency a game gets today. A game that sets any of them must take its host from
    /// `modules.gk_host`, never from its own `b.dependency` inside `create_game`: that would be a second host instance, which
    /// `requireSingleHost` refuses. History options never apply (Android builds compile the rewind history out).
    host: HostOptions = .{},
    /// `.release` (default): no agent control, no `getArguments` override, a non-debuggable manifest. `.dev`: live control on
    /// (`--gk-listen`), profiler and capture on unless `host` says otherwise, INTERNET and `debuggable` in the manifest, and a
    /// `MainActivity.getArguments` that starts the control server and writes its discovery file to the app's `files/`
    /// (docs/host.md "Android dev loop"). Chosen here in build.zig by declaring two apps, never by a command flag.
    profile: Profile = .release,
    /// Dev profile: the port live control listens on. 0 picks a free one (`gk-ctl --adb` reads it from the discovery file).
    /// An intent extra `gk_listen` overrides it per launch.
    dev_listen_port: u16 = 0,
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

/// The two build profiles of an app (docs/dev-loop.md). They are fixed in build.zig, never chosen by a per-command flag.
pub const Profile = enum {
    /// Desktop: Debug, Zig's own backend and linker, DevTools and agent control on. Android: the caller's optimize mode, agent
    /// control, profiler and capture on, a debuggable APK with INTERNET, a `MainActivity` that starts live control.
    dev,
    /// Desktop: LLVM ReleaseSafe (ReleaseFast with `GameOptions.release_optimize`), no dev tools. Android: the app as built
    /// before profiles existed; agent control and capture are refused.
    release,
};

/// The host package's `-D` options for `GameOptions.host` and `Options.host`. `null` keeps the package's own default for the profile: on in the dev
/// profile (Debug), off in release.
pub const HostOptions = struct {
    /// `effekseer`: build the parked Effekseer runtime and expose `host.efk` (docs/host.md).
    effekseer: bool = false,
    /// `profiler`: compile the frame profiler (CPU scopes, counters, overlay, `gk-ctl profile`). `true` keeps it in release.
    profiler: ?bool = null,
    /// `capture`: compile `--gk-capture`, `--gk-record`, the live `record` command and the `media_start` / `media_stop` steps
    /// (docs/host.md "Capture video and audio"). `true` keeps them in release; off, they are refused and not compiled.
    capture: ?bool = null,
    /// `agent-control`: compile the live-control server (`--gk-listen`, `gk-ctl`, scripts, `--gk-script`). The dev profile always has it
    /// on, whatever this says. In release `null` (the default) keeps the package's default (off) and `true` keeps it in the binary
    /// (a desktop game only: an Android release app refuses it).
    agent_control: ?bool = null,
    /// `check-revision`: make the drawer verify that a layer's revision advanced whenever its contents changed.
    check_revision: ?bool = null,
    /// `asset-hot-reload`: compile `host.asset_reload`, the asset watcher and live `push` (docs/assets.md).
    asset_hot_reload: ?bool = null,
    /// `ui-hot-reload`: compile `host.ui_reload`, the `.ui.zon` hot reload helper.
    ui_hot_reload: ?bool = null,
    /// `history-seconds`: the dev profile's rewind history depth (D1; default 30). `Config.history` and `--gk-history SECONDS`
    /// override it at run time. Passed to the dev profile only: release builds have no history.
    history_seconds: ?u16 = null,
    /// `history-mb`: the dev profile's memory cap for the history's ring of World images, in MiB (default 256).
    history_mb: ?u32 = null,
};

/// What `validateProfile` checks, so the rules are testable without a build graph.
pub const ProfileCheck = struct {
    profile: Profile,
    optimize: std.builtin.OptimizeMode,
    agent_control: ?bool = null,
    capture: ?bool = null,
    dev_listen_port: u16 = 0,
    release_signing: bool = false,
    firebase_channel: ?Firebase.Channel = null,
};

pub fn profileCheck(options: Options) ProfileCheck {
    return .{
        .profile = options.profile,
        .optimize = options.optimize,
        .agent_control = options.host.agent_control,
        .capture = options.host.capture,
        .dev_listen_port = options.dev_listen_port,
        .release_signing = options.identity.signing == .release,
        .firebase_channel = if (options.maven.glue.firebase) |f| f.channel else null,
    };
}

/// The first reason an app's profile and its signing, channel and host options do not go together, or null. A release APK
/// must stay non-debuggable and carry no live control; a dev APK must never be signed or labelled for users.
pub fn validateProfile(check: ProfileCheck) ?[]const u8 {
    switch (check.profile) {
        .dev => {
            if (check.release_signing) return "profile = .dev is debuggable and carries live control: it must not be signed with a release key (use the debug signing)";
            if (check.firebase_channel) |channel| if (channel == .release)
                return "profile = .dev must not use the Firebase release channel (use .dev or .beta)";
        },
        .release => {
            if (check.agent_control == true) return "profile = .release must not compile agent control (HostOptions.agent_control): an Android release APK has no live control; declare a second app with profile = .dev";
            if (check.capture == true) return "profile = .release must not compile capture (HostOptions.capture): declare a second app with profile = .dev";
            if (check.dev_listen_port != 0) return "dev_listen_port needs profile = .dev";
            const user_facing = check.release_signing or (check.firebase_channel != null and check.firebase_channel.? != .dev);
            if (check.optimize == .debug and user_facing)
                return "profile = .release with optimize = .debug cannot use release signing or a beta or release Firebase channel: a Debug build is for development";
        },
    }
    return null;
}

test "profile rules keep a release APK free of live control and a dev APK off release keys" {
    const t = std.testing;
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .release_signing = true, .firebase_channel = .release }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .agent_control = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .capture = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .agent_control = false, .capture = false }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .dev_listen_port = 4021 }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug, .firebase_channel = .dev }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug, .release_signing = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug, .firebase_channel = .beta }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug, .firebase_channel = .release }) != null);
    try t.expect(validateProfile(.{ .profile = .dev, .optimize = .safe }) == null);
    try t.expect(validateProfile(.{ .profile = .dev, .optimize = .debug, .firebase_channel = .beta, .dev_listen_port = 4021 }) == null);
    try t.expect(validateProfile(.{ .profile = .dev, .optimize = .safe, .release_signing = true }) != null);
    try t.expect(validateProfile(.{ .profile = .dev, .optimize = .safe, .firebase_channel = .release }) != null);
}

pub fn validFirebaseAppId(id: []const u8) bool {
    var parts = std.mem.splitScalar(u8, id, ':');
    const version = parts.next() orelse return false;
    const project = parts.next() orelse return false;
    const platform = parts.next() orelse return false;
    const hash = parts.next() orelse return false;
    if (parts.next() != null or !std.mem.eql(u8, platform, "android")) return false;
    for ([_][]const u8{ version, project }) |digits| {
        if (digits.len == 0) return false;
        for (digits) |c| if (!std.ascii.isDigit(c)) return false;
    }
    if (hash.len == 0) return false;
    for (hash) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn validTesterEntry(item: []const u8) bool {
    if (item.len == 0 or item[0] == '-') return false;
    for (item) |c| if (c == ',' or c <= ' ' or c == 0x7f) return false;
    return true;
}

test "firebase app ids and tester entries" {
    try std.testing.expect(validFirebaseAppId("1:123456789012:android:0123456789abcdef"));
    try std.testing.expect(!validFirebaseAppId("1:123456789012:ios:0123456789abcdef"));
    try std.testing.expect(!validFirebaseAppId("1:1234:android:ABC"));
    try std.testing.expect(!validFirebaseAppId("1:android:abc"));
    try std.testing.expect(!validFirebaseAppId("1:12:android:abc:d"));
    try std.testing.expect(validTesterEntry("qa-team"));
    try std.testing.expect(validTesterEntry("a.b@example.com"));
    try std.testing.expect(!validTesterEntry("a,b"));
    try std.testing.expect(!validTesterEntry("-x"));
    try std.testing.expect(!validTesterEntry("a b"));
    try std.testing.expect(!validTesterEntry(""));
}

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
    /// Adds `android.permission.VIBRATE` so `host.haptics` can vibrate; without it haptics do nothing and log once.
    vibrate: bool = false,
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
    const activity = activitySource(b, id, options.profile, options.dev_listen_port);
    const src_manifest = b.addWriteFiles().add("AndroidManifest.xml", manifest(b, id, false, options.profile));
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

/// The release activity has no `getArguments` override: no argument of the launch reaches the game. The dev one starts live
/// control (`dev_method`) and nothing else differs.
pub fn activitySource(b: *Build, id: Identity, profile: Profile, listen_port: u16) Path {
    const dev_method = if (profile == .dev) b.fmt(
        \\
        \\
        \\    private static final int GK_LISTEN_PORT = {d};
        \\
        \\    /** Dev profile: starts live control (docs/host.md "Android dev loop"). The intent extra {{@code gk_listen}} (int) picks the
        \\     *  port on a cold start. No other launch extra reaches the host: any app can start the exported launcher. The discovery
        \\     *  file goes to files/gk-ctl. */
        \\    @Override
        \\    protected String[] getArguments() {{
        \\        int port = GK_LISTEN_PORT;
        \\        Intent launch = getIntent();
        \\        if (launch != null) port = launch.getIntExtra("gk_listen", port);
        \\        if (port < 0 || port > 65535) port = GK_LISTEN_PORT;
        \\        return new String[] {{ "--gk-listen=" + port, "--gk-out", getFilesDir().getAbsolutePath() }};
        \\    }}
    , .{listen_port}) else "";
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
        \\    }}{s}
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
    , .{ id.application_id, dev_method }));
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
/// The dev profile adds INTERNET (live control listens on loopback) and, on the Gradle-free path, `android:debuggable` (`gk-ctl --adb`
/// reads the discovery file with `adb run-as`); on the Gradle path the build type's `isDebuggable` does that (android_gradle.zig).
pub fn manifest(b: *Build, id: Identity, gradle: bool, profile: Profile) []const u8 {
    const permissions = permissionElements(b.allocator, id, profile) catch @panic("out of memory");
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
        permissions,
        if (gradle) "" else if (profile == .dev) "android:extractNativeLibs=\"false\" android:debuggable=\"true\" " else "android:extractNativeLibs=\"false\" ",
        id.launch_mode orelse (if (gradle) LaunchMode.singleTask else LaunchMode.singleInstance),
        id.orientation,
    });
}

/// The `uses-permission` lines: INTERNET on the dev profile, `Identity.permissions`, and VIBRATE for `Identity.vibrate`,
/// each once. `arena` must be an arena: the escaped permission names are never freed one by one.
fn permissionElements(arena: std.mem.Allocator, id: Identity, profile: Profile) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var internet = profile == .dev;
    var vibrate = id.vibrate;
    for (id.permissions) |permission| {
        if (std.mem.eql(u8, permission, "android.permission.INTERNET")) internet = false;
        if (std.mem.eql(u8, permission, "android.permission.VIBRATE")) vibrate = false;
    }
    if (internet) try out.appendSlice(arena, "    <uses-permission android:name=\"android.permission.INTERNET\" />\n");
    if (vibrate) try out.appendSlice(arena, "    <uses-permission android:name=\"android.permission.VIBRATE\" />\n");
    for (id.permissions) |permission| {
        try out.print(arena, "    <uses-permission android:name=\"{s}\" />\n", .{try escapeAlloc(arena, permission, false)});
    }
    return out.toOwnedSlice(arena);
}

test "manifest permissions: VIBRATE only with Identity.vibrate, each permission once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Identity = .{ .application_id = "a.b", .label = "A", .version_code = 1, .version_name = "1", .icons = &.{} };
    const none = try permissionElements(a, base, .release);
    try std.testing.expectEqualStrings("", none);
    var with = base;
    with.vibrate = true;
    try std.testing.expectEqualStrings("    <uses-permission android:name=\"android.permission.VIBRATE\" />\n", try permissionElements(a, with, .release));
    // The dev profile still adds INTERNET first; a listed VIBRATE is not repeated.
    with.permissions = &.{ "android.permission.VIBRATE", "android.permission.CAMERA" };
    const dev = try permissionElements(a, with, .dev);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, dev, "android.permission.VIBRATE"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, dev, "android.permission.INTERNET"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, dev, "android.permission.CAMERA"));
    // Listed without the flag: kept as the game wrote it.
    var listed = base;
    listed.permissions = &.{"android.permission.VIBRATE"};
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try permissionElements(a, listed, .release), "android.permission.VIBRATE"));
}

fn escape(b: *Build, raw: []const u8, resource: bool) []const u8 {
    return escapeAlloc(b.allocator, raw, resource) catch @panic("out of memory");
}

/// `arena` must be an arena (the result is not freed on its own).
fn escapeAlloc(arena: std.mem.Allocator, raw: []const u8, resource: bool) error{OutOfMemory}![]const u8 {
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
        try escaped.appendSlice(arena, replacement);
    }
    return escaped.items;
}
