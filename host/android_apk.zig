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
    /// Also build the app's native libraries (`abis`) when this step runs, with only the NDK required.
    native_step: ?*Build.Step = null,
    /// The host package's options for the app's ABIs (`addGame`'s `GameOptions.host`). Only options the game set reach the host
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
    /// The native ABIs the app builds, packs and ships. Null picks the profile's default: `.dev` arm64-v8a only (a phone; the
    /// x86_64 compile is the long half of a dev build), `.release` both. Add `.x86_64` to a dev app to run it on an emulator;
    /// give a release app `&.{.arm64_v8a}` to drop x86_64. An ABI left out is not compiled, stripped, archived as symbols or
    /// listed in the Gradle `abiFilters`.
    abis: ?[]const Abi = null,
    create_game: *const fn (*Build, *Build.Dependency, Build.ResolvedTarget, std.builtin.OptimizeMode, Modules) *Build.Module,
};

/// A native ABI an app can ship. `zig build cross` keeps compiling both (a compile check, not an app).
pub const Abi = enum {
    arm64_v8a,
    x86_64,

    /// The APK `lib/<dir>/` and symbols directory name.
    pub fn dir(abi: Abi) []const u8 {
        return switch (abi) {
            .arm64_v8a => "arm64-v8a",
            .x86_64 => "x86_64",
        };
    }

    pub fn arch(abi: Abi) std.Target.Cpu.Arch {
        return switch (abi) {
            .arm64_v8a => .aarch64,
            .x86_64 => .x86_64,
        };
    }
};

const all_abis: []const Abi = &.{ .arm64_v8a, .x86_64 };
const arm64_only: []const Abi = &.{.arm64_v8a};

/// The ABIs of an app: `Options.abis`, or the profile's default.
pub fn abisOf(options: Options) []const Abi {
    return options.abis orelse switch (options.profile) {
        .dev => arm64_only,
        .release => all_abis,
    };
}

/// A reason `abis` is unusable (empty or repeated), or null.
pub fn validateAbis(abis: ?[]const Abi) ?[]const u8 {
    const list = abis orelse return null;
    if (list.len == 0) return "Options.abis is empty: an app needs at least one ABI";
    for (list, 0..) |abi, i| for (list[0..i]) |earlier| if (abi == earlier) return "Options.abis lists an ABI twice";
    return null;
}

test "abis default to arm64 for a dev app and both for a release app" {
    const t = std.testing;
    const base: Options = .{ .identity = undefined, .create_game = undefined };
    var dev = base;
    dev.profile = .dev;
    try t.expectEqualSlices(Abi, &.{.arm64_v8a}, abisOf(dev));
    try t.expectEqualSlices(Abi, &.{ .arm64_v8a, .x86_64 }, abisOf(base));
    dev.abis = &.{ .arm64_v8a, .x86_64 };
    try t.expectEqual(@as(usize, 2), abisOf(dev).len);
    var release = base;
    release.abis = &.{.arm64_v8a};
    try t.expectEqualSlices(Abi, &.{.arm64_v8a}, abisOf(release));
    try t.expect(validateAbis(null) == null);
    try t.expect(validateAbis(&.{.x86_64}) == null);
    try t.expect(validateAbis(&.{}) != null);
    try t.expect(validateAbis(&.{ .x86_64, .x86_64 }) != null);
}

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
    /// Online and metered state of the default network behind `gk_host.connectivity` (no dependencies). Adds the
    /// `ACCESS_NETWORK_STATE` permission; a game without the flag asks for none.
    connectivity: bool = false,
    /// Local notifications behind `gk_host.notifications` (no dependencies; docs/host.md "Local notifications"): alarms through
    /// `AlarmManager` (inexact, so no exact-alarm permission), the tap activity and the receivers. Adds the `POST_NOTIFICATIONS`
    /// permission, and nothing else. A game without the flag asks for no notification permission.
    notifications: bool = false,
    /// With `notifications`: set the scheduled notifications again after a reboot or an app update (a reboot clears every alarm; an update may). Adds
    /// the `RECEIVE_BOOT_COMPLETED` permission, so it is a separate choice.
    notifications_boot: bool = false,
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
        return g.billing or g.ads or g.identity or g.credentials or g.connectivity or g.notifications or g.firebase != null;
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
    /// `harden`: a release build that links no unsaved World names, error names or debug log strings. Errors print as `E<code>` and
    /// `gk-crash` decodes them with the unstripped binary (docs/host.md "Hardened builds"). Release profile only, and a configure
    /// error together with `agent_control`, `profiler` or `capture`.
    harden: bool = false,
};

/// What `validateProfile` checks, so the rules are testable without a build graph.
pub const ProfileCheck = struct {
    profile: Profile,
    optimize: std.builtin.OptimizeMode,
    agent_control: ?bool = null,
    capture: ?bool = null,
    profiler: ?bool = null,
    asset_hot_reload: ?bool = null,
    ui_hot_reload: ?bool = null,
    harden: bool = false,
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
        .profiler = options.host.profiler,
        .asset_hot_reload = options.host.asset_hot_reload,
        .ui_hot_reload = options.host.ui_hot_reload,
        .harden = options.host.harden,
        .dev_listen_port = options.dev_listen_port,
        .release_signing = options.identity.signing == .release,
        .firebase_channel = if (options.maven.glue.firebase) |f| f.channel else null,
    };
}

/// The first reason an app's profile and its signing, channel and host options do not go together, or null. A release APK
/// must stay non-debuggable and carry no live control; a dev APK must never be signed or labelled for users.
pub fn validateProfile(check: ProfileCheck) ?[]const u8 {
    if (check.harden) {
        if (check.profile == .dev) return "HostOptions.harden needs profile = .release: a dev app carries live control and every name";
        if (check.optimize == .debug) return "HostOptions.harden needs a release optimize mode (safe, fast or small), not Debug";
        if (check.agent_control == true or check.profiler == true or check.capture == true)
            return "HostOptions.harden must not be combined with agent_control, profiler or capture: they carry World paths and command names";
        if (check.asset_hot_reload == true or check.ui_hot_reload == true)
            return "HostOptions.harden must not be combined with asset_hot_reload or ui_hot_reload: they link every error name";
    }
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
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .fast, .harden = true, .agent_control = false, .profiler = false, .capture = false }) == null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true, .agent_control = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true, .profiler = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true, .capture = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true, .asset_hot_reload = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .safe, .harden = true, .ui_hot_reload = true }) != null);
    try t.expect(validateProfile(.{ .profile = .release, .optimize = .debug, .harden = true }) != null);
    try t.expect(validateProfile(.{ .profile = .dev, .optimize = .safe, .harden = true }) != null);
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
    target_sdk: u32 = 36,
    /// The manifest's `screenOrientation`, and on Android the host's `SDL_HINT_ORIENTATIONS` (a game that sets the hint itself
    /// wins): SDL asks for an orientation again from its resizable window and would override the manifest otherwise.
    orientation: Orientation = .portrait,
    icons: []const Icon,
    permissions: []const []const u8 = &.{},
    /// `.immersive` (default): the system bars are hidden until a swipe, the game draws behind the display cutout and the
    /// safe area is what a bar, the cutout or a mandatory gesture takes; the back-gesture strips come from `host.gestures`.
    /// `.visible` keeps the activity that predates it (bars shown, no cutout drawing) and generates none of that code.
    /// Docs: host.md "System bars, cutout and gesture exclusion".
    system_bars: SystemBars = .immersive,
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

pub const Orientation = enum { portrait, landscape, sensorPortrait, sensorLandscape, unspecified };

pub const SystemBars = enum { immersive, visible };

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

/// Stack of SDL's game thread (`SDLThread`, which runs `main`). SDL creates it with `new Thread(new SDLMain(), "SDLThread")`
/// in a static method with no hook, and ART's default is about 1 MB: a game with a 1.26 MB frame overflowed it on a device
/// while desktop's 8 MB main thread hid the class. `patchSdlActivity` raises it; the value is a hint ART honours.
pub const game_thread_stack_bytes: u64 = 8 << 20;

/// SHA-256 of the SDL 3.4.20 Java files this code was reviewed against. A different file stops the build until the patch
/// (`SDLActivity`) or `GkSurface`, the generated copy of SDL's inset handling (`SDLSurface`), is re-derived.
const sdl_activity_sha256 = "b2e27cad28956bd35a401e4a12c2fbb0041aeafe3cd2f1bd177141c97dd80b98";
const sdl_surface_sha256 = "94762faf8067f9ff64b96c8be13c04c1d6daa5561b59f753e9ad0c0aa30e23c8";

const thread_start_old = "mSDLThread = new Thread(new SDLMain(), \"SDLThread\");";

/// `SDLActivity.java` with the game thread's stack raised. The pinned text must occur exactly once.
pub fn patchSdlActivity(a: std.mem.Allocator, source: []const u8) error{ SourceChanged, OutOfMemory }![]const u8 {
    if (std.mem.count(u8, source, thread_start_old) != 1) return error.SourceChanged;
    const new = try std.fmt.allocPrint(a, "mSDLThread = new Thread(null, new SDLMain(), \"SDLThread\", {d}L);", .{game_thread_stack_bytes});
    defer a.free(new);
    return std.mem.replaceOwned(u8, a, source, thread_start_old, new);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// One SDL Java class for javac or Gradle: the pinned file, except `SDLActivity`, which carries the stack patch. Reads the
/// pinned sources at configure time and panics when one is not the reviewed file (docs/host.md "Android game thread").
pub fn sdlJava(b: *Build, sdl: *Build.Dependency, name: []const u8) Path {
    const relative = b.fmt("android-project/app/src/main/java/org/libsdl/app/{s}.java", .{name});
    const pinned = if (std.mem.eql(u8, name, "SDLActivity")) sdl_activity_sha256 else if (std.mem.eql(u8, name, "SDLSurface")) sdl_surface_sha256 else return sdl.path(relative);
    b.dependOnFileMetadata(sdl.path(relative));
    const io = b.graph.io;
    const dir = sdl.builder.root.openDir(io, ".", .{}) catch @panic("Cannot open the pinned SDL directory");
    defer dir.close(io);
    const original = dir.readFileAlloc(io, relative, b.allocator, .limited(1 << 20)) catch @panic("Cannot read a pinned SDL Java file");
    if (!std.mem.eql(u8, &sha256Hex(original), pinned))
        std.debug.panic("SDL's {s}.java is not the reviewed 3.4.20 file: re-derive the SDLActivity thread patch and GkSurface (android_apk.zig), then update the SHA-256", .{name});
    if (!std.mem.eql(u8, name, "SDLActivity")) return sdl.path(relative);
    const patched = patchSdlActivity(b.allocator, original) catch |failure| switch (failure) {
        error.SourceChanged => @panic("SDLActivity.java no longer has the exact `new Thread(new SDLMain(), \"SDLThread\")` text the stack patch replaces"),
        error.OutOfMemory => @panic("out of memory"),
    };
    return b.addWriteFiles().add("SDLActivity.java", patched);
}

pub fn package(b: *Build, dep: *Build.Dependency, sdl: *Build.Dependency, sdk: Sdk, options: Options, libs: []const Lib, ndk: Android) Path {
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
        javac.addFileArg(sdlJava(b, sdl, name));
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
    const stripped = stripLibs(b, dep, sdk, ndk, options, libs);
    pack.addArg(b.fmt("{d}", .{stripped.libs.len}));
    for (stripped.libs) |lib| {
        pack.addArg(lib.abi.dir());
        pack.addFileArg(lib.path);
    }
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

/// A built `libmain.so` for one ABI.
pub const Lib = struct { abi: Abi, path: Path };

pub const Stripped = struct { libs: []const Lib, report: *Run };

/// Installs the unstripped libraries as symbols, strips the APK copies and prints their build IDs.
pub fn stripLibs(b: *Build, dep: *Build.Dependency, sdk: Sdk, ndk: Android, options: Options, libs: []const Lib) Stripped {
    const report = command(b, ndk.tool(b, "llvm-readelf"));
    report.addArg("--notes");
    report.has_side_effects = true;
    const out = b.allocator.alloc(Lib, libs.len) catch @panic("out of memory");
    // An ABI this app does not build keeps no symbols from an earlier build: a stale `<symbols_dir>/<abi>` would be archived
    // and uploaded as this build's. The removal is recursive, so `symbols_dir` must stay inside the install prefix.
    if (options.symbols_dir.len == 0 or std.fs.path.isAbsolute(options.symbols_dir) or
        std.mem.indexOf(u8, options.symbols_dir, "..") != null)
        std.debug.panic("symbols_dir '{s}' must be a non-empty relative path inside the install prefix", .{options.symbols_dir});
    for (std.enums.values(Abi)) |abi| {
        const selected = for (libs) |lib| {
            if (lib.abi == abi) break true;
        } else false;
        if (selected) continue;
        const stale = apkTool(b, dep, sdk.java, "remove-tree");
        stale.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = b.pathJoin(&.{ options.symbols_dir, abi.dir() }) } });
        stale.has_side_effects = true;
        report.step.dependOn(&stale.step);
    }
    for (libs, out) |lib, *stripped_lib| {
        const abi = lib.abi.dir();
        const symbols = b.addInstallFile(lib.path, b.pathJoin(&.{ options.symbols_dir, abi, "libmain.so" }));
        report.step.dependOn(&symbols.step);

        const strip = command(b, ndk.tool(b, "llvm-strip"));
        strip.addArgs(&.{ "--strip-all", "-o" });
        const stripped = strip.addOutputFileArg(b.fmt("{s}-libmain.so", .{abi}));
        strip.addFileArg(lib.path);
        report.addFileArg(stripped);
        stripped_lib.* = .{ .abi = lib.abi, .path = stripped };
    }
    return .{ .libs = out, .report = report };
}

/// The release activity has no `getArguments` override: no argument of the launch reaches the game. The dev one starts live
/// control (`dev_method`) and nothing else differs. `Identity.system_bars == .visible`
/// generates exactly the activity that predates immersive mode: every insertion is empty, and each ends a line and
/// starts with a newline, so an empty one leaves the bytes untouched.
pub fn activitySource(b: *Build, id: Identity, profile: Profile, listen_port: u16) Path {
    return b.addWriteFiles().add("MainActivity.java", activityText(b.allocator, id, profile, listen_port));
}

fn activityText(a: std.mem.Allocator, id: Identity, profile: Profile, listen_port: u16) []const u8 {
    const immersive: Immersive = if (id.system_bars == .immersive) .on else .off;
    const dev_method = if (profile == .dev) print(a,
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
    return print(a,
        \\package {s};
        \\
        \\import android.content.Intent;
        \\import android.os.Build;
        \\import android.os.Bundle;
        \\import android.os.Handler;
        \\import android.os.Looper;
        \\import android.util.Log;
        \\import android.view.WindowInsets;
        \\import android.view.WindowManager;{s}
        \\
        \\public final class MainActivity extends org.libsdl.app.SDLActivity {{
        \\    private final Handler shareHandler = new Handler(Looper.getMainLooper());
        \\    private boolean resumed;
        \\
        \\    /** On-screen keyboard height in pixels from the window bottom. Native code polls it (host/src/keyboard.zig). */
        \\    public static volatile int gkKeyboardBottom;{s}
        \\
        \\    @Override
        \\    protected String[] getLibraries() {{
        \\        return new String[] {{ "main" }};
        \\    }}{s}
        \\
        \\    @Override
        \\    protected void onCreate(Bundle savedInstanceState) {{{s}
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
        \\        }}{s}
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
        \\    }}{s}
        \\}}
    , .{
        id.application_id,
        immersive.imports,
        immersive.fields,
        dev_method,
        immersive.on_create_head,
        immersive.on_create_tail,
        immersive.methods,
    });
}

/// The generated activity's system UI code (docs/host.md "System bars, cutout and gesture exclusion"). SDL queues its own
/// window style (bars visible, `FLAG_FORCE_NOT_FULLSCREEN`) from `onCreate`, so the bars are hidden again from a post that
/// lands after it and on every focus gain (share sheet, app switch, a swiped-in bar). `GkSurface` replaces SDL's inset
/// handling: SDL's `SDLSurface.onApplyWindowInsets` keeps the back-gesture strips in the safe area and reports nothing on
/// Android 10. Re-check it against `SDLSurface.java` on each SDL upgrade.
const Immersive = struct {
    imports: []const u8,
    fields: []const u8,
    on_create_head: []const u8,
    on_create_tail: []const u8,
    methods: []const u8,

    const off: Immersive = .{ .imports = "", .fields = "", .on_create_head = "", .on_create_tail = "", .methods = "" };

    const on: Immersive = .{
        .imports =
        \\
        \\import android.content.Context;
        \\import android.graphics.Insets;
        \\import android.graphics.Rect;
        \\import android.view.DisplayCutout;
        \\import android.view.View;
        \\import android.view.Window;
        \\import android.view.WindowInsetsController;
        \\import java.util.ArrayList;
        ,
        .fields =
        \\
        \\
        \\    /** System gesture insets (left, top, right, bottom) in pixels, replaced whole by the surface. Native code polls it (host/src/gestures.zig). */
        \\    public static volatile int[] gkGestureInsets = new int[4];
        ,
        .on_create_head =
        \\
        \\        // Draw into the display cutout on the short edges; Android 10 has the mode but not SDL's setting of it.
        \\        if (Build.VERSION.SDK_INT >= 28) {
        \\            WindowManager.LayoutParams attributes = getWindow().getAttributes();
        \\            attributes.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
        \\            getWindow().setAttributes(attributes);
        \\        }
        ,
        .on_create_tail =
        \\
        \\        gkRefreshSystemUi();
        ,
        .methods =
        \\
        \\
        \\    @Override
        \\    public void onWindowFocusChanged(boolean hasFocus) {
        \\        super.onWindowFocusChanged(hasFocus);
        \\        if (hasFocus && mLayout != null) gkRefreshSystemUi();
        \\    }
        \\
        \\    @Override
        \\    protected org.libsdl.app.SDLSurface createSDLSurface(Context context) {
        \\        return new GkSurface(context);
        \\    }
        \\
        \\    private void gkRefreshSystemUi() {
        \\        gkApplySystemUi();
        \\        shareHandler.post(this::gkApplySystemUi); // after the window style SDL queued from onCreate
        \\    }
        \\
        \\    private void gkApplySystemUi() {
        \\        Window window = getWindow();
        \\        if (Build.VERSION.SDK_INT >= 30) {
        \\            window.setDecorFitsSystemWindows(false);
        \\            WindowInsetsController controller = window.getInsetsController();
        \\            if (controller != null) {
        \\                controller.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
        \\                controller.hide(WindowInsets.Type.systemBars());
        \\            }
        \\        } else {
        \\            window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE
        \\                | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
        \\                | View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
        \\                | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY);
        \\            window.addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
        \\        }
        \\        // SDL's window style sets this flag, which keeps the bars on every API level.
        \\        window.clearFlags(WindowManager.LayoutParams.FLAG_FORCE_NOT_FULLSCREEN);
        \\        // SDL zeroes the insets it reports when it applies its window style; ask for them again.
        \\        if (mSurface != null) mSurface.requestApplyInsets();
        \\    }
        \\
        \\    /** Sets the surface's system gesture exclusion rects from x, y, width, height quadruples in surface pixels
        \\     *  (an empty array clears them). Queued to the UI thread, like gkShareText. */
        \\    public boolean gkSetGestureExclusion(int[] xywh) {
        \\        final int[] quads = xywh.clone();
        \\        return shareHandler.post(() -> {
        \\            if (mSurface == null || Build.VERSION.SDK_INT < 29) return;
        \\            ArrayList<Rect> rects = new ArrayList<>();
        \\            for (int i = 0; i + 3 < quads.length; i += 4) {
        \\                rects.add(new Rect(quads[i], quads[i + 1], quads[i] + quads[i + 2], quads[i + 1] + quads[i + 3]));
        \\            }
        \\            mSurface.setSystemGestureExclusionRects(rects);
        \\            Log.i("GabKit", "Gesture exclusion: " + rects.size() + " rects on a " + mSurface.getWidth() + "x" + mSurface.getHeight() + " surface");
        \\        });
        \\    }
        \\
        \\    /** The safe area is the system bars, the display cutout, the mandatory gestures and the tappable element; the
        \\     *  back-gesture strips are published apart in gkGestureInsets. */
        \\    private static final class GkSurface extends org.libsdl.app.SDLSurface {
        \\        GkSurface(Context context) {
        \\            super(context);
        \\        }
        \\
        \\        @Override
        \\        public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
        \\            int left;
        \\            int top;
        \\            int right;
        \\            int bottom;
        \\            if (Build.VERSION.SDK_INT >= 30) {
        \\                Insets safe = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout()
        \\                    | WindowInsets.Type.mandatorySystemGestures() | WindowInsets.Type.tappableElement());
        \\                Insets gestures = insets.getInsets(WindowInsets.Type.systemGestures());
        \\                gkGestureInsets = new int[] { gestures.left, gestures.top, gestures.right, gestures.bottom };
        \\                left = safe.left;
        \\                top = safe.top;
        \\                right = safe.right;
        \\                bottom = safe.bottom;
        \\                if (insets.isVisible(WindowInsets.Type.ime())) {
        \\                    if (!mKeyboardVisible) {
        \\                        mKeyboardVisible = true;
        \\                        org.libsdl.app.SDLActivity.onNativeScreenKeyboardShown();
        \\                    }
        \\                } else if (mKeyboardVisible) {
        \\                    mKeyboardVisible = false;
        \\                    org.libsdl.app.SDLActivity.onNativeScreenKeyboardHidden();
        \\                }
        \\            } else {
        \\                // Android 10 has the same insets as getters. Its system window insets are not read: with the stable
        \\                // layout flags they include the hidden navigation bar (about 48 dp at the side in landscape with three
        \\                // buttons) and, at the bottom, the keyboard the system pans the window for. The bars are hidden, so the
        \\                // safe area is the cutout, the mandatory gestures and the tappable element, as on Android 11.
        \\                Insets mandatory = insets.getMandatorySystemGestureInsets();
        \\                Insets tappable = insets.getTappableElementInsets();
        \\                Insets gestures = insets.getSystemGestureInsets();
        \\                gkGestureInsets = new int[] { gestures.left, gestures.top, gestures.right, gestures.bottom };
        \\                left = Math.max(mandatory.left, tappable.left);
        \\                top = Math.max(mandatory.top, tappable.top);
        \\                right = Math.max(mandatory.right, tappable.right);
        \\                bottom = Math.max(mandatory.bottom, tappable.bottom);
        \\                DisplayCutout cutout = insets.getDisplayCutout();
        \\                if (cutout != null) {
        \\                    left = Math.max(left, cutout.getSafeInsetLeft());
        \\                    top = Math.max(top, cutout.getSafeInsetTop());
        \\                    right = Math.max(right, cutout.getSafeInsetRight());
        \\                    bottom = Math.max(bottom, cutout.getSafeInsetBottom());
        \\                }
        \\            }
        \\            org.libsdl.app.SDLActivity.onNativeInsetsChanged(left, right, top, bottom);
        \\            return insets;
        \\        }
        \\    }
        ,
    };
};

fn print(a: std.mem.Allocator, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(a, format, args) catch @panic("out of memory");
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

const test_identity: Identity = .{ .application_id = "dev.example.game", .label = "Game", .version_code = 1, .version_name = "1", .icons = &.{} };

fn activityFor(a: std.mem.Allocator, bars: SystemBars, profile: Profile) []const u8 {
    var id = test_identity;
    id.system_bars = bars;
    return activityText(a, id, profile, if (profile == .dev) 7777 else 0);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "system_bars visible generates the activity that predates immersive mode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = activityFor(arena.allocator(), .visible, .release);
    for ([_][]const u8{ "gkApplySystemUi", "GkSurface", "gkGestureInsets", "gkSetGestureExclusion", "SHORT_EDGES", "createSDLSurface", "onWindowFocusChanged", "import android.view.View" }) |code| {
        try std.testing.expect(!contains(text, code));
    }
    try std.testing.expect(contains(text, "gkShareText"));
    try std.testing.expect(contains(text, "gkKeyboardBottom"));
    // The bytes of the activity before `system_bars` existed: the import block and the class start are unchanged.
    try std.testing.expect(contains(text, "import android.view.WindowManager;\n\npublic final class MainActivity extends org.libsdl.app.SDLActivity {\n"));
    try std.testing.expect(contains(text, "    protected void onCreate(Bundle savedInstanceState) {\n        super.onCreate(savedInstanceState);\n"));
    try std.testing.expect(contains(text, "        }\n    }\n\n    @Override\n    protected void onResume() {"));
    try std.testing.expect(std.mem.endsWith(u8, text, "        });\n    }\n}"));
    // SHA-256 of the generated files as of 064beeab, before `system_bars`: `.visible` is exactly that code.
    try std.testing.expectEqualStrings("f35817dad6f845359b2e91572172f25888e184d0619c0c412c212234622c4d4d", &sha256Hex(text));
    try std.testing.expectEqualStrings("b20d6d3094c98625b767501e730c38103cfd82fc795f9885dc90ce3bfa60b785", &sha256Hex(activityFor(arena.allocator(), .visible, .dev)));
}

test "immersive is the default and release and dev differ only in the dev method" {
    try std.testing.expectEqual(SystemBars.immersive, test_identity.system_bars);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const release = activityFor(a, .immersive, .release);
    const dev = activityFor(a, .immersive, .dev);
    for ([_][]const u8{ "gkApplySystemUi", "GkSurface", "gkGestureInsets", "gkSetGestureExclusion", "SHORT_EDGES", "createSDLSurface", "BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE", "setSystemGestureExclusionRects" }) |code| {
        try std.testing.expect(contains(release, code));
        try std.testing.expect(contains(dev, code));
    }
    try std.testing.expect(!contains(release, "getSystemWindowInset"));
    try std.testing.expect(contains(release, "        }\n        // SDL's window style sets this flag, which keeps the bars on every API level.\n        window.clearFlags(WindowManager.LayoutParams.FLAG_FORCE_NOT_FULLSCREEN);"));
    try std.testing.expect(!contains(release, "getArguments"));
    try std.testing.expect(contains(dev, "getArguments"));
    const start = std.mem.indexOf(u8, dev, "\n\n    private static final int GK_LISTEN_PORT").?;
    const marker = "getFilesDir().getAbsolutePath() };\n    }";
    const end = std.mem.indexOf(u8, dev, marker).? + marker.len;
    try std.testing.expectEqualStrings(release, try std.mem.concat(a, u8, &.{ dev[0..start], dev[end..] }));
}

test "the generated activity's braces and parentheses balance in every mode" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]SystemBars{ .immersive, .visible }) |bars| for ([_]Profile{ .release, .dev }) |profile| {
        const text = activityFor(arena.allocator(), bars, profile);
        var braces: i32 = 0;
        var parens: i32 = 0;
        for (text) |c| switch (c) {
            '{' => braces += 1,
            '}' => braces -= 1,
            '(' => parens += 1,
            ')' => parens -= 1,
            else => {},
        };
        try std.testing.expectEqual(@as(i32, 0), braces);
        try std.testing.expectEqual(@as(i32, 0), parens);
    };
}

test "the SDLActivity patch gives SDLThread an 8 MB stack" {
    const original = "                if (mSDLThread == null) {\n                    mSDLThread = new Thread(new SDLMain(), \"SDLThread\");\n                    mSurface.enableSensor(Sensor.TYPE_ACCELEROMETER, true);\n";
    const patched = try patchSdlActivity(std.testing.allocator, original);
    defer std.testing.allocator.free(patched);
    try std.testing.expectEqualStrings("                if (mSDLThread == null) {\n                    mSDLThread = new Thread(null, new SDLMain(), \"SDLThread\", 8388608L);\n                    mSurface.enableSensor(Sensor.TYPE_ACCELEROMETER, true);\n", patched);
    try std.testing.expectEqual(@as(u64, 8 * 1024 * 1024), game_thread_stack_bytes);
    // A moved or doubled target is an error, never a silent skip.
    try std.testing.expectError(error.SourceChanged, patchSdlActivity(std.testing.allocator, "no thread here"));
    try std.testing.expectError(error.SourceChanged, patchSdlActivity(std.testing.allocator, original ++ original));
}
