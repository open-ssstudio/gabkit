//! Opt-in Gradle (Android Gradle Plugin) packaging for apps with Maven dependencies (docs/host.md "Android APK").
//! The Gradle-free pipeline in android_apk.zig stays the default; this path generates a minimal Gradle project from the
//! same inputs, runs the pinned wrapper and returns the signed APK and AAB.
const std = @import("std");
const apk = @import("android_apk.zig");
const Android = @import("sdl_android.zig");
const Build = std.Build;
const Path = Build.LazyPath;
const Run = Build.Step.Run;
const Options = apk.Options;

pub const App = struct {
    apk: Path,
    /// Null on the Gradle-free path, which has no bundle support.
    aab: ?Path = null,
    /// Rewrites `gradle.lockfile` and `verification-metadata.xml` in `maven.lock_dir`; null without Gradle.
    update_locks: ?*Build.Step = null,
    /// Uploads the native symbols to Crashlytics (`:app:uploadCrashlyticsSymbolFileRelease`, needs the network); null
    /// without `Glue.firebase` with Crashlytics. Run it once per AAB sent to the store.
    upload_symbols: ?*Build.Step = null,
    /// The profile the app was declared with (`Options.profile`).
    profile: apk.Profile = .release,
    /// Dev profile only: `gk-ctl` over adb for this app (`--adb <application id>`, the build root as its directory). Wire it to a step
    /// and pass the command after `--` (docs/host.md "Android dev loop").
    gk_ctl: ?*Build.Step.Run = null,
    application_id: []const u8 = "",
    /// With Crashlytics and R8: this build's archived mapping id (`mappingFileId.txt`), which `addAppDistribution` compares with the APK.
    mapping_id: ?Path = null,
    /// The game's `google-services.json` (a path only), for `addAppDistribution`'s Firebase app id lookup.
    google_services: ?Path = null,
};

pub const billing_dependency = "com.android.billingclient:billing:8.3.0";
pub const applovin_dependency = "com.applovin:applovin-sdk:13.7.0";
/// Google's User Messaging Platform: the consent form MAX shows to GDPR users.
pub const ump_dependency = "com.google.android.ump:user-messaging-platform:4.0.0";
pub const play_games_dependency = "com.google.android.gms:play-services-games-v2:22.1.0";
/// Firebase BoM 35.2.0's versions, written as exact coordinates (the BoM itself is not used; the locks pin the rest).
pub const firebase_analytics_dependency = "com.google.firebase:firebase-analytics:24.0.0";
pub const firebase_crashlytics_dependency = "com.google.firebase:firebase-crashlytics-ndk:21.1.0";

/// Returns the first problem with the glue options, or null.
pub fn validateGlue(b: *Build, glue: apk.Glue) ?[]const u8 {
    if (glue.identity) {
        const id = glue.play_games_app_id orelse return "Glue.identity needs play_games_app_id (the Play Games project id from the Play Console)";
        if (id.len == 0) return "Glue.play_games_app_id is empty";
        for (id) |c| if (c < '0' or c > '9') return b.fmt("Glue.play_games_app_id must be digits: {s}", .{id});
    }
    if (glue.firebase) |firebase| {
        if (!firebase.analytics and !firebase.crashlytics) return "Glue.firebase needs analytics or crashlytics (or leave firebase null)";
    }
    if (glue.notifications_boot and !glue.notifications) return "Glue.notifications_boot needs Glue.notifications";
    if (glue.ads) {
        const id = glue.admob_app_id orelse return "Glue.ads needs admob_app_id (ca-app-pub-<16 digits>~<10 digits>): Google UMP shows the GDPR message of that AdMob app (docs/ads.md)";
        if (!validAdmobAppId(id)) return b.fmt("Glue.admob_app_id must look like ca-app-pub-1234567890123456~1234567890: {s}", .{id});
    }
    return null;
}

/// `ca-app-pub-` + 16 digits + `~` + 10 digits (Google's documented format).
pub fn validAdmobAppId(id: []const u8) bool {
    const prefix = "ca-app-pub-";
    if (id.len != prefix.len + 16 + 1 + 10 or !std.mem.startsWith(u8, id, prefix)) return false;
    const rest = id[prefix.len..];
    for (rest[0..16]) |c| if (c < '0' or c > '9') return false;
    if (rest[16] != '~') return false;
    for (rest[17..]) |c| if (c < '0' or c > '9') return false;
    return true;
}

test "admob app id format" {
    try std.testing.expect(validAdmobAppId("ca-app-pub-1234567890123456~1234567890"));
    try std.testing.expect(!validAdmobAppId("ca-app-pub-1234567890123456/1234567890"));
    try std.testing.expect(!validAdmobAppId("ca-app-pub-123~123"));
    try std.testing.expect(!validAdmobAppId(""));
    try std.testing.expect(!validAdmobAppId("ca-app-pub-123456789012345a~1234567890"));
}

fn addUnique(b: *Build, list: *std.ArrayList([]const u8), coordinate: []const u8) void {
    for (list.items) |have| if (std.mem.eql(u8, have, coordinate)) return;
    list.append(b.allocator, coordinate) catch @panic("out of memory");
}

/// Adds the selected glue's Java sources, dependencies, manifest fragments, resources and keep rules to `maven`. The
/// result has `glue` cleared: it is plain Maven options for `project` and `appBuild`.
pub fn withGlue(b: *Build, dep: *Build.Dependency, maven: apk.Maven) apk.Maven {
    const glue = maven.glue;
    var out = maven;
    // Firebase stays: `project` and `appBuild` add its plugins, JSON and symbols.
    out.glue = .{ .firebase = glue.firebase };
    if (!glue.any()) return out;
    var sources: std.ArrayList(Path) = .empty;
    var deps: std.ArrayList([]const u8) = .empty;
    var rules: std.ArrayList(Path) = .empty;
    var fragments: std.ArrayList(Path) = .empty;
    var resources: std.ArrayList(Path) = .empty;
    sources.appendSlice(b.allocator, maven.java_sources) catch @panic("out of memory");
    deps.appendSlice(b.allocator, maven.dependencies) catch @panic("out of memory");
    rules.appendSlice(b.allocator, maven.proguard_rules) catch @panic("out of memory");
    fragments.appendSlice(b.allocator, maven.manifests) catch @panic("out of memory");
    resources.appendSlice(b.allocator, maven.resources) catch @panic("out of memory");
    sources.append(b.allocator, dep.path("android/glue/common")) catch @panic("out of memory");
    inline for (.{
        .{ "billing", &[_][]const u8{billing_dependency}, true },
        .{ "ads", &[_][]const u8{ applovin_dependency, ump_dependency }, true },
        .{ "identity", &[_][]const u8{play_games_dependency}, false },
        .{ "credentials", &[_][]const u8{}, false },
        .{ "connectivity", &[_][]const u8{}, true },
        .{ "notifications", &[_][]const u8{}, false },
    }) |entry| {
        if (@field(glue, entry[0])) {
            sources.append(b.allocator, dep.path("android/glue/" ++ entry[0])) catch @panic("out of memory");
            for (entry[1]) |coordinate| addUnique(b, &deps, coordinate);
            rules.append(b.allocator, dep.path("android/glue/rules/" ++ entry[0] ++ ".pro")) catch @panic("out of memory");
            if (entry[2]) fragments.append(b.allocator, dep.path("android/glue/manifests/" ++ entry[0] ++ ".xml")) catch @panic("out of memory");
        }
    }
    if (glue.notifications) {
        fragments.append(b.allocator, b.addWriteFiles().add("notifications.xml", notificationsManifest(b.allocator, glue.notifications_boot) catch @panic("out of memory"))) catch @panic("out of memory");
    }
    if (glue.ads) {
        // GkAds hands each impression's revenue to GkAdsRevenue: Firebase's `ad_impression`, or nothing.
        const forward = if (glue.firebase) |f| f.analytics and f.forward_ad_revenue else false;
        sources.append(b.allocator, dep.path(if (forward) "android/glue/ads-revenue/firebase" else "android/glue/ads-revenue/none")) catch @panic("out of memory");
    }
    if (glue.firebase) |firebase| {
        sources.append(b.allocator, dep.path("android/glue/firebase/main")) catch @panic("out of memory");
        sources.append(b.allocator, dep.path(if (firebase.analytics) "android/glue/firebase/analytics" else "android/glue/firebase/analytics-off")) catch @panic("out of memory");
        sources.append(b.allocator, dep.path(if (firebase.crashlytics) "android/glue/firebase/crashlytics" else "android/glue/firebase/crashlytics-off")) catch @panic("out of memory");
        if (firebase.analytics) addUnique(b, &deps, firebase_analytics_dependency);
        if (firebase.crashlytics) addUnique(b, &deps, firebase_crashlytics_dependency);
        rules.append(b.allocator, dep.path("android/glue/rules/firebase.pro")) catch @panic("out of memory");
        fragments.append(b.allocator, b.addWriteFiles().add("firebase.xml", firebaseManifest(b.allocator, firebase, glue.ads) catch @panic("out of memory"))) catch @panic("out of memory");
    }
    if (glue.ads) {
        const generated = b.addWriteFiles();
        fragments.append(b.allocator, generated.add("admob.xml",
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
            \\    <application>
            \\        <meta-data android:name="com.google.android.gms.ads.APPLICATION_ID" android:value="@string/gabkit_admob_app_id" />
            \\    </application>
            \\</manifest>
            \\
        )) catch @panic("out of memory");
        _ = generated.add("res/values/gabkit_admob.xml", b.fmt(
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<resources>
            \\    <string name="gabkit_admob_app_id" translatable="false">{s}</string>
            \\</resources>
            \\
        , .{glue.admob_app_id.?}));
        resources.append(b.allocator, generated.getDirectory().path(b, "res")) catch @panic("out of memory");
    }
    if (glue.identity) {
        const generated = b.addWriteFiles();
        fragments.append(b.allocator, generated.add("play-games.xml",
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
            \\    <application>
            \\        <meta-data android:name="com.google.android.gms.games.APP_ID" android:value="@string/gabkit_play_games_app_id" />
            \\    </application>
            \\</manifest>
            \\
        )) catch @panic("out of memory");
        _ = generated.add("res/values/gabkit_play_games.xml", b.fmt(
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<resources>
            \\    <string name="gabkit_play_games_app_id" translatable="false">{s}</string>
            \\</resources>
            \\
        , .{glue.play_games_app_id.?}));
        resources.append(b.allocator, generated.getDirectory().path(b, "res")) catch @panic("out of memory");
    }
    out.java_sources = sources.items;
    out.dependencies = deps.items;
    out.proguard_rules = rules.items;
    out.manifests = fragments.items;
    out.resources = resources.items;
    return out;
}

/// The notifications glue's manifest (docs/host.md "Local notifications"): the one permission every app needs, the alarm receiver and the
/// tap activity. `boot` adds `RECEIVE_BOOT_COMPLETED` and the receiver that sets the alarms again after a reboot or an update (a reboot clears alarms, an update may).
fn notificationsManifest(gpa: std.mem.Allocator, boot: bool) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android">
        \\    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
        \\{s}    <application>
        \\        <receiver android:name="dev.gabkit.glue.GkNotificationReceiver" android:exported="false" />
        \\{s}        <activity android:name="dev.gabkit.glue.GkNotificationTapActivity" android:exported="false"
        \\            android:theme="@android:style/Theme.NoDisplay" android:excludeFromRecents="true" android:taskAffinity="" />
        \\    </application>
        \\</manifest>
        \\
    , .{
        if (boot) "    <uses-permission android:name=\"android.permission.RECEIVE_BOOT_COMPLETED\" />\n" else "",
        if (boot)
            \\        <receiver android:name="dev.gabkit.glue.GkNotificationBootReceiver" android:exported="true">
            \\            <intent-filter>
            \\                <action android:name="android.intent.action.BOOT_COMPLETED" />
            \\                <action android:name="android.intent.action.MY_PACKAGE_REPLACED" />
            \\            </intent-filter>
            \\        </receiver>
            \\
        else
            "",
    });
}

test "notifications manifest: the boot receiver and its permission only with boot" {
    const gpa = std.testing.allocator;
    const plain = try notificationsManifest(gpa, false);
    defer gpa.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "POST_NOTIFICATIONS") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "GkNotificationReceiver") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "RECEIVE_BOOT_COMPLETED") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "GkNotificationBootReceiver") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "SCHEDULE_EXACT_ALARM") == null);
    const boot = try notificationsManifest(gpa, true);
    defer gpa.free(boot);
    try std.testing.expect(std.mem.indexOf(u8, boot, "RECEIVE_BOOT_COMPLETED") != null);
    try std.testing.expect(std.mem.indexOf(u8, boot, "GkNotificationBootReceiver") != null);
}

/// The collection defaults as manifest meta-data (docs/host.md "Firebase"): nothing reaches Analytics before the game
/// passes consent under `consent_first`; Crashlytics is on in both modes.
fn firebaseManifest(gpa: std.mem.Allocator, firebase: apk.Firebase, ads: bool) error{OutOfMemory}![]const u8 {
    const on = firebase.collection == .on;
    var entries: std.ArrayList(u8) = .empty;
    defer entries.deinit(gpa);
    for ([_]struct { []const u8, bool }{
        .{ "firebase_analytics_collection_enabled", firebase.analytics and on },
        .{ "google_analytics_default_allow_analytics_storage", on },
        .{ "google_analytics_default_allow_ad_storage", false },
        .{ "google_analytics_default_allow_ad_user_data", false },
        .{ "google_analytics_default_allow_ad_personalization_signals", false },
        .{ "google_analytics_adid_collection_enabled", ads },
        .{ "firebase_crashlytics_collection_enabled", firebase.crashlytics },
        .{ "google_analytics_tcf_data_enabled", true },
    }) |entry| try entries.print(gpa, "        <meta-data android:name=\"{s}\" android:value=\"{s}\" />\n", .{
        entry[0], if (entry[1]) "true" else "false",
    });
    // Without ads the advertising id permissions that firebase-analytics (play-services-measurement) declares are
    // removed: a game with no ads asks for no ad id.
    var removed: std.ArrayList(u8) = .empty;
    defer removed.deinit(gpa);
    if (!ads) for (ad_id_permissions) |permission|
        try removed.print(gpa, "    <uses-permission android:name=\"{s}\" tools:node=\"remove\" />\n", .{permission});
    return std.fmt.allocPrint(gpa,
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<manifest xmlns:android="http://schemas.android.com/apk/res/android" xmlns:tools="http://schemas.android.com/tools">
        \\{s}    <application>
        \\{s}    </application>
        \\</manifest>
        \\
    , .{ removed.items, entries.items });
}

/// The ad id permissions Firebase Analytics' measurement library declares.
pub const ad_id_permissions = [_][]const u8{
    "com.google.android.gms.permission.AD_ID",
    "android.permission.ACCESS_ADSERVICES_AD_ID",
    "android.permission.ACCESS_ADSERVICES_ATTRIBUTION",
};

test "firebase manifest defaults: consent first keeps Analytics off, Crashlytics on, ad id only with ads" {
    const gpa = std.testing.allocator;
    const fake: Path = .{ .cwd_relative = "google-services.json" };
    const first = try firebaseManifest(gpa, .{ .google_services = fake, .channel = .dev }, false);
    defer gpa.free(first);
    for ([_][]const u8{
        "\"firebase_analytics_collection_enabled\" android:value=\"false\"",
        "\"google_analytics_default_allow_analytics_storage\" android:value=\"false\"",
        "\"google_analytics_default_allow_ad_storage\" android:value=\"false\"",
        "\"google_analytics_default_allow_ad_user_data\" android:value=\"false\"",
        "\"google_analytics_default_allow_ad_personalization_signals\" android:value=\"false\"",
        "\"google_analytics_adid_collection_enabled\" android:value=\"false\"",
        "\"firebase_crashlytics_collection_enabled\" android:value=\"true\"",
        "\"google_analytics_tcf_data_enabled\" android:value=\"true\"",
        "<uses-permission android:name=\"com.google.android.gms.permission.AD_ID\" tools:node=\"remove\" />",
        "<uses-permission android:name=\"android.permission.ACCESS_ADSERVICES_AD_ID\" tools:node=\"remove\" />",
        "<uses-permission android:name=\"android.permission.ACCESS_ADSERVICES_ATTRIBUTION\" tools:node=\"remove\" />",
        "xmlns:tools=\"http://schemas.android.com/tools\"",
    }) |want| if (std.mem.indexOf(u8, first, want) == null) {
        std.debug.print("missing {s} in\n{s}", .{ want, first });
        return error.TestUnexpectedResult;
    };
    const on = try firebaseManifest(gpa, .{ .google_services = fake, .channel = .release, .collection = .on, .crashlytics = false }, true);
    defer gpa.free(on);
    for ([_][]const u8{
        "\"firebase_analytics_collection_enabled\" android:value=\"true\"",
        "\"google_analytics_default_allow_analytics_storage\" android:value=\"true\"",
        "\"google_analytics_default_allow_ad_storage\" android:value=\"false\"",
        "\"google_analytics_adid_collection_enabled\" android:value=\"true\"",
        "\"firebase_crashlytics_collection_enabled\" android:value=\"false\"",
    }) |want| try std.testing.expect(std.mem.indexOf(u8, on, want) != null);
    // With ads the ad id stays.
    try std.testing.expect(std.mem.indexOf(u8, on, "tools:node=\"remove\"") == null);
}

/// Returns the first problem with the Maven options, or null.
pub fn validate(b: *Build, maven: apk.Maven) ?[]const u8 {
    if (validateGlue(b, maven.glue)) |message| return message;
    if (b.graph.host.result.os.tag == .windows) return "The Android Gradle path needs a Linux or macOS build host (it runs gradlew)";
    for (maven.dependencies) |coordinate| {
        var parts = std.mem.splitScalar(u8, coordinate, ':');
        var count: usize = 0;
        var version: []const u8 = "";
        while (parts.next()) |part| : (count += 1) {
            if (part.len == 0 or std.mem.indexOfAny(u8, part, " \t\"\\$") != null)
                return b.fmt("Android maven dependency must be group:artifact:version: {s}", .{coordinate});
            version = part;
        }
        if (count != 3) return b.fmt("Android maven dependency must be group:artifact:version: {s}", .{coordinate});
        if (std.mem.indexOfAny(u8, version, "+[](),") != null)
            return b.fmt("Android maven dependency needs an exact version, not a range: {s}", .{coordinate});
    }
    for (maven.repositories) |url| {
        if (!std.mem.startsWith(u8, url, "https://") or std.mem.indexOfAny(u8, url, " \t\"\\$") != null)
            return b.fmt("Android maven repository must be an https URL: {s}", .{url});
    }
    return null;
}

pub fn package(
    b: *Build,
    dep: *Build.Dependency,
    sdl: *Build.Dependency,
    sdk: apk.Sdk,
    options: Options,
    libs: []const apk.Lib,
    ndk: Android,
) App {
    const id = options.identity;
    const maven = options.maven;
    const jarsigner = b.findProgram(.{ .names = &.{"jarsigner"} }) orelse
        return .{ .apk = apk.failed(b, "Android bundle signing requires jarsigner on PATH") };
    const stripped = apk.stripLibs(b, dep, sdk, ndk, options, libs);

    // Gradle builds unsigned: AGP would store digests of the signing passwords in its execution history.
    const build = tool(b, dep, sdk, options, project(b, dep, sdl, sdk, options, stripped.libs, libs, true), stripped.report);
    build.addArg("--apk");
    const unsigned_apk = build.addOutputFileArg("unsigned.apk");
    build.addArg("--aab");
    const unsigned_aab = build.addOutputFileArg("unsigned.aab");
    if (maven.lock_dir) |dir| {
        if (!locksPresent(b, dir)) build.step.dependOn(&b.addFail(b.fmt(
            "Android maven lock_dir {s} lacks gradle.lockfile or verification-metadata.xml: run the lock update step first",
            .{dir},
        )).step);
    }

    var after: ?*Build.Step = &stripped.report.step;
    var mapping: ?Path = null;
    var mapping_id: ?Path = null;
    if (maven.shrink) {
        build.addArg("--mapping");
        mapping = build.addOutputFileArg("mapping.txt");
        const install = b.addInstallFile(mapping.?, b.pathJoin(&.{ options.symbols_dir, "mapping.txt" }));
        install.step.dependOn(&stripped.report.step);
        after = &install.step;
        // The Crashlytics mapping id this build injected, archived beside mapping.txt: the upload step sends the mapping
        // under it, and the Firebase CLI takes the resource file (`--resource-file`) for a later upload.
        if (maven.glue.firebase) |firebase| if (firebase.crashlytics) {
            build.addArg("--mapping-id");
            const dir = build.addOutputDirectoryArg("crashlytics-mapping-id");
            mapping_id = dir.path(b, "mappingFileId.txt");
            for ([_][]const u8{ "mappingFileId.txt", "com_google_firebase_crashlytics_mappingfileid.xml" }) |name| {
                const id_install = b.addInstallFile(dir.path(b, name), b.pathJoin(&.{ options.symbols_dir, name }));
                id_install.step.dependOn(after.?);
                after = &id_install.step;
            }
        };
    }
    const key_step: ?*Build.Step = if (id.signing == .debug) &apk.debugKeyStep(b, dep, sdk).step else null;
    const signed_apk = apk.signApk(b, dep, sdk, id, unsigned_apk, after);
    const signed_aab = signBundle(b, sdk, jarsigner, id, unsigned_aab, after, key_step);

    var update_step: ?*Build.Step = null;
    if (maven.lock_dir) |dir| {
        // Regenerate from scratch: the existing lock files are left out of the project.
        const update = tool(b, dep, sdk, options, project(b, dep, sdl, sdk, options, stripped.libs, libs, false), stripped.report);
        update.addArgs(&.{ "--update-locks", fromRoot(b, dir) });
        update.has_side_effects = true;
        update_step = &update.step;
    }
    var upload_step: ?*Build.Step = null;
    if (maven.glue.firebase) |firebase| if (firebase.crashlytics) {
        // The same project as the build, so the symbols match the APK's build IDs; online, whatever GABKIT_GRADLE_OFFLINE says.
        const upload = tool(b, dep, sdk, options, project(b, dep, sdl, sdk, options, stripped.libs, libs, true), stripped.report);
        upload.addArg("--upload-symbols");
        if (mapping_id) |id_file| {
            // Exactly the build's archived pair: the step never injects a new id or reruns R8.
            upload.addArg("--upload-mapping");
            upload.addFileArg(mapping.?);
            upload.addFileArg(id_file);
        }
        upload.has_side_effects = true;
        upload.step.dependOn(&build.step);
        upload_step = &upload.step;
    };
    return .{
        .apk = signed_apk,
        .aab = signed_aab,
        .update_locks = update_step,
        .upload_symbols = upload_step,
        .mapping_id = mapping_id,
        .google_services = if (maven.glue.firebase) |firebase| firebase.google_services else null,
    };
}

fn locksPresent(b: *Build, dir: []const u8) bool {
    return apk.isFile(b, fromRoot(b, b.pathJoin(&.{ dir, "gradle.lockfile" }))) and
        apk.isFile(b, fromRoot(b, b.pathJoin(&.{ dir, "verification-metadata.xml" })));
}

/// Signs the bundle with jarsigner. Passwords go through `:env`/`:file` so they never reach the command line.
fn signBundle(b: *Build, sdk: apk.Sdk, jarsigner: []const u8, id: apk.Identity, input: Path, after: ?*Build.Step, key_step: ?*Build.Step) Path {
    const sign = b.addSystemCommand(&.{jarsigner});
    sign.addFileInput(b.graph.cwdRelativePath(jarsigner));
    sign.addArg("-J-XX:-UsePerfData");
    if (after) |step| sign.step.dependOn(step);
    if (key_step) |step| sign.step.dependOn(step);
    sign.addArg("-keystore");
    var alias: []const u8 = "androiddebugkey";
    switch (id.signing) {
        .debug => {
            sign.addFileArg(sdk.debug_key.?.directory.path(b, "debug.keystore"));
            sign.addArgs(&.{ "-storepass", "android", "-keypass", "android" });
        },
        .release => |release| {
            sign.setCwd(b.path("."));
            sign.addFileArg(release.keystore);
            alias = release.alias;
            jarsignerPassword(b, sign, "-storepass", release.store_password);
            if (release.key_password) |password| jarsignerPassword(b, sign, "-keypass", password);
        },
    }
    // Pinned so the algorithm does not follow the JDK's default. RSA keys only: an EC key needs SHA256withECDSA.
    sign.addArgs(&.{ "-digestalg", "SHA-256", "-sigalg", "SHA256withRSA", "-signedjar" });
    const signed = sign.addOutputFileArg(b.fmt("{s}.aab", .{id.application_id}));
    sign.addFileArg(input);
    sign.addArg(alias);
    return signed;
}

fn jarsignerPassword(b: *Build, run: *Run, option: []const u8, value: apk.Password) void {
    switch (value) {
        .env => |name| run.addArgs(&.{ b.fmt("{s}:env", .{option}), name }),
        .file => |path| run.addArgs(&.{ b.fmt("{s}:file", .{option}), path }),
    }
}

/// Runs `AndroidApk.java gradle` on a generated project. The caller adds the output arguments.
fn tool(b: *Build, dep: *Build.Dependency, sdk: apk.Sdk, options: Options, project_dir: Path, report: *Run) *Run {
    const id = options.identity;
    const run = apk.apkTool(b, dep, sdk.java, "gradle");
    run.addDirectoryArg(project_dir);
    run.addDirectoryArg2(.cache_root, .{ .make_absolute = true });
    run.addArgs(&.{ apk.sdkRoot(b), id.application_id });
    // Builds are capped by the machine's launcher when it exists (it adds the CPU and worker limits).
    if (b.findProgram(.{ .names = &.{"gradle-limited"} })) |launcher| run.addArgs(&.{ "--launcher", launcher });
    if (b.graph.environ_map.get("GABKIT_GRADLE_OFFLINE") != null) run.addArg("--offline");
    // Its own work directory: a dev build never shares Gradle's state with the release build of the same application id.
    if (options.profile == .dev) run.addArg("--dev");
    // Copied by the tool into the work directory only: never into the cached project or the outputs.
    if (options.maven.glue.firebase) |firebase| {
        run.addArg("--google-services");
        run.addFileArg(firebase.google_services);
        // R8's mapping goes to Crashlytics with the upload step; a normal build skips that task.
        if (firebase.crashlytics and options.maven.shrink) run.addArg("--crashlytics-mapping");
    }
    run.step.dependOn(&report.step);
    return run;
}

/// The Gradle project: wrapper, generated build files, sources, resources, libraries and assets.
fn project(b: *Build, dep: *Build.Dependency, sdl: *Build.Dependency, sdk: apk.Sdk, options: Options, libs: []const apk.Lib, unstripped: []const apk.Lib, with_locks: bool) Path {
    const id = options.identity;
    const maven = options.maven;
    const files = b.addWriteFiles();

    for ([_][]const u8{
        "gradlew",
        "gradlew.bat",
        "gradle.properties",
        "gradle/libs.versions.toml",
        "gradle/wrapper/gradle-wrapper.jar",
        "gradle/wrapper/gradle-wrapper.properties",
    }) |name| _ = files.addCopyFile(dep.path(b.pathJoin(&.{ "android", "gradle", name })), name);
    _ = files.add("settings.gradle.kts", settings(b, maven));
    _ = files.add("app/build.gradle.kts", appBuild(b, options));

    _ = files.add("app/src/main/AndroidManifest.xml", apk.manifest(b, id, true, options.profile));
    for (maven.manifests, 0..) |fragment, index| _ = files.addCopyFile(fragment, b.fmt("fragments/{d:0>3}.xml", .{index}));

    const resources = apk.resourceFiles(b, id).getDirectory().path(b, "res");
    _ = files.addCopyDirectory(resources, "app/src/main/res", .{});
    // Each game directory stays apart so AGP merges it with the generated resources or reports a duplicate.
    for (maven.resources, 0..) |dir, index| _ = files.addCopyDirectory(dir, b.fmt("app/res-game-{d}", .{index}), .{});

    const package_dir = std.mem.replaceOwned(u8, b.allocator, id.application_id, ".", "/") catch @panic("out of memory");
    _ = files.addCopyFile(apk.activitySource(b, id, options.profile, options.dev_listen_port), b.fmt("app/src/main/java/{s}/MainActivity.java", .{package_dir}));
    for (apk.sdl_java_classes) |name| {
        _ = files.addCopyFile(apk.sdlJava(b, sdl, name), b.fmt("app/src/main/java/org/libsdl/app/{s}.java", .{name}));
    }
    for (maven.java_sources, 0..) |dir, index| _ = files.addCopyDirectory(dir, b.fmt("app/java-game-{d}", .{index}), .{});

    for (libs, unstripped) |lib, full| {
        const abi = lib.abi.dir();
        _ = files.addCopyFile(lib.path, b.fmt("app/src/main/jniLibs/{s}/libmain.so", .{abi}));
        // Crashlytics reads the symbols from the unstripped copies (the same files as `symbols_dir`, so the build IDs match).
        if (maven.glue.firebase) |firebase| if (firebase.crashlytics) {
            _ = files.addCopyFile(full.path, b.fmt("app/symbols/{s}/libmain.so", .{abi}));
        };
    }
    if (options.assets) |assets| {
        const staged = apk.stageAssets(b, dep, sdk, assets).path(b, "assets");
        _ = files.addCopyDirectory(staged, "app/src/main/assets", .{});
    }

    _ = files.add("app/proguard-gabkit.pro", b.fmt(
        \\# GabKit: native code calls these classes through JNI.
        \\-keep class org.libsdl.app.** {{ *; }}
        \\-keep class {s}.MainActivity {{ *; }}
        \\
    , .{id.application_id}));
    for (maven.proguard_rules, 0..) |rules, index| _ = files.addCopyFile(rules, b.fmt("app/proguard-game-{d}.pro", .{index}));

    // A missing pair fails the build in `package`; the update step runs without them.
    if (with_locks) if (maven.lock_dir) |dir| if (locksPresent(b, dir)) {
        _ = files.addCopyFile(b.path(b.pathJoin(&.{ dir, "gradle.lockfile" })), "app/gradle.lockfile");
        _ = files.addCopyFile(b.path(b.pathJoin(&.{ dir, "verification-metadata.xml" })), "gradle/verification-metadata.xml");
    };
    return files.getDirectory();
}

fn settings(b: *Build, maven: apk.Maven) []const u8 {
    var extra: std.ArrayList(u8) = .empty;
    for (maven.repositories) |url| {
        extra.appendSlice(b.allocator, b.fmt("        maven(\"{s}\")\n", .{url})) catch @panic("out of memory");
    }
    return render(b,
        \\pluginManagement {
        \\    repositories {
        \\        google()
        \\        mavenCentral()
        \\    }
        \\}
        \\
        \\dependencyResolutionManagement {
        \\    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
        \\    repositories {
        \\        google()
        \\        mavenCentral()
        \\@@EXTRA@@    }
        \\}
        \\
        \\rootProject.name = "gabkit-app"
        \\include(":app")
        \\
    , &.{.{ "@@EXTRA@@", extra.items }});
}

fn appBuild(b: *Build, options: Options) []const u8 {
    const id = options.identity;
    const maven = options.maven;
    var no_compress: std.ArrayList(u8) = .empty;
    for (options.stored_asset_extensions, 0..) |extension, index| {
        no_compress.appendSlice(b.allocator, b.fmt("{s}\"{s}\"", .{ if (index == 0) "" else ", ", kotlin(b, extension) })) catch @panic("out of memory");
    }
    var abi_filters: std.ArrayList(u8) = .empty;
    for (apk.abisOf(options), 0..) |abi, index| {
        abi_filters.appendSlice(b.allocator, b.fmt("{s}\"{s}\"", .{ if (index == 0) "" else ", ", abi.dir() })) catch @panic("out of memory");
    }
    var rules: std.ArrayList(u8) = .empty;
    for (0..maven.proguard_rules.len) |index| {
        rules.appendSlice(b.allocator, b.fmt(", \"proguard-game-{d}.pro\"", .{index})) catch @panic("out of memory");
    }
    var dependencies: std.ArrayList(u8) = .empty;
    for (maven.dependencies) |coordinate| {
        dependencies.appendSlice(b.allocator, b.fmt("    implementation(\"{s}\")\n", .{coordinate})) catch @panic("out of memory");
    }
    var sources: std.ArrayList(u8) = .empty;
    for (0..maven.java_sources.len) |index| {
        sources.appendSlice(b.allocator, b.fmt("            java.srcDir(\"java-game-{d}\")\n", .{index})) catch @panic("out of memory");
    }
    for (0..maven.resources.len) |index| {
        sources.appendSlice(b.allocator, b.fmt("            res.srcDir(\"res-game-{d}\")\n", .{index})) catch @panic("out of memory");
    }
    var plugins: []const u8 = "";
    var crashlytics: []const u8 = "";
    var locking: []const u8 = "";
    if (maven.glue.firebase) |firebase| {
        plugins = "    alias(libs.plugins.google.services)\n";
        // Firebase's Kotlin 2 dependencies resolve kotlin-stdlib-common (an empty module since Kotlin 2) through a
        // constraint that `--write-locks` never records, so a locked build would refuse it. It stays checksum-verified.
        locking =
            \\
            \\dependencyLocking {
            \\    ignoredDependencies.add("org.jetbrains.kotlin:kotlin-stdlib-common")
            \\}
            \\
        ;
        if (firebase.crashlytics) {
            plugins = "    alias(libs.plugins.google.services)\n    alias(libs.plugins.firebase.crashlytics)\n";
            // Native symbols from app/symbols. With R8 the plugin injects a mapping id into the app (with the mapping
            // upload off it injects zeros, and deobfuscation never matches); the tool skips the upload task in a normal
            // build, so it stays offline, and the upload step runs it.
            crashlytics = if (maven.shrink)
                \\            configure<com.google.firebase.crashlytics.buildtools.gradle.CrashlyticsExtension> {
                \\                nativeSymbolUploadEnabled = true
                \\                unstrippedNativeLibsDir = file("symbols")
                \\                mappingFileUploadEnabled = true
                \\            }
                \\
            else
                \\            configure<com.google.firebase.crashlytics.buildtools.gradle.CrashlyticsExtension> {
                \\                nativeSymbolUploadEnabled = true
                \\                unstrippedNativeLibsDir = file("symbols")
                \\                mappingFileUploadEnabled = false
                \\            }
                \\
            ;
        }
    }
    return render(b,
        \\plugins {
        \\    alias(libs.plugins.android.application)
        \\@@PLUGINS@@}
        \\
        \\android {
        \\    namespace = "@@ID@@"
        \\    compileSdk = @@TARGET@@
        \\    buildToolsVersion = "@@TOOLS@@"
        \\
        \\    defaultConfig {
        \\        applicationId = "@@ID@@"
        \\        minSdk = @@MIN@@
        \\        targetSdk = @@TARGET@@
        \\        versionCode = @@CODE@@
        \\        versionName = "@@NAME@@"
        \\        // Only the ABIs this build has libmain.so for: an SDK's other native libraries must not claim more.
        \\        ndk {
        \\            abiFilters += listOf(@@ABIS@@)
        \\        }
        \\    }
        \\
        \\    compileOptions {
        \\        sourceCompatibility = JavaVersion.VERSION_11
        \\        targetCompatibility = JavaVersion.VERSION_11
        \\    }
        \\
        \\    // The same stored-versus-deflated split as the Gradle-free APK and the bundle's uncompressed globs.
        \\    androidResources {
        \\        noCompress += listOf(@@STORED@@)
        \\    }
        \\
        \\    // Native libraries are loaded straight from the APK (16 KiB aligned) and arrive stripped.
        \\    packaging {
        \\        jniLibs {
        \\            useLegacyPackaging = false
        \\            keepDebugSymbols += "**/libmain.so"
        \\        }
        \\    }
        \\
        \\    buildTypes {
        \\        release {
        \\            isMinifyEnabled = @@SHRINK@@
        \\            isShrinkResources = @@SHRINK@@@@DEBUGGABLE@@
        \\@@CRASHLYTICS@@            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-gabkit.pro"@@RULES@@)
        \\        }
        \\    }
        \\
        \\    // Game directories stay separate from the generated sources and resources.
        \\    sourceSets {
        \\        getByName("main") {
        \\@@SOURCES@@        }
        \\    }
        \\
        \\    lint {
        \\        checkReleaseBuilds = false
        \\    }
        \\}
        \\
        \\// Lock what ships; gradle.lockfile pins every transitive version (see the lock update step).
        \\configurations.configureEach {
        \\    if (name == "releaseCompileClasspath" || name == "releaseRuntimeClasspath") {
        \\        resolutionStrategy.activateDependencyLocking()
        \\    }
        \\}
        \\@@LOCKING@@
        \\dependencies {
        \\@@DEPENDENCIES@@}
        \\
    , &.{
        .{ "@@ID@@", id.application_id },
        .{ "@@TARGET@@", b.fmt("{d}", .{id.target_sdk}) },
        .{ "@@TOOLS@@", options.build_tools_version },
        .{ "@@MIN@@", b.fmt("{d}", .{id.min_sdk}) },
        .{ "@@CODE@@", b.fmt("{d}", .{id.version_code}) },
        .{ "@@NAME@@", kotlin(b, id.version_name) },
        .{ "@@STORED@@", no_compress.items },
        .{ "@@ABIS@@", abi_filters.items },
        .{ "@@SHRINK@@", if (maven.shrink) "true" else "false" },
        // The dev profile's `gk-ctl --adb` reads the discovery file with `run-as`, which needs a debuggable build.
        .{ "@@DEBUGGABLE@@", if (options.profile == .dev) "\n            isDebuggable = true" else "" },
        .{ "@@RULES@@", rules.items },
        .{ "@@SOURCES@@", sources.items },
        .{ "@@DEPENDENCIES@@", dependencies.items },
        .{ "@@PLUGINS@@", plugins },
        .{ "@@CRASHLYTICS@@", crashlytics },
        .{ "@@LOCKING@@", locking },
    });
}

fn render(b: *Build, template: []const u8, pairs: []const [2][]const u8) []const u8 {
    var text = template;
    for (pairs) |pair| text = std.mem.replaceOwned(u8, b.allocator, text, pair[0], pair[1]) catch @panic("out of memory");
    return text;
}

/// Escapes text for a Kotlin string literal.
fn kotlin(b: *Build, raw: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |byte| {
        switch (byte) {
            '"', '\\', '$' => out.appendSlice(b.allocator, &.{ '\\', byte }) catch @panic("out of memory"),
            '\n' => out.appendSlice(b.allocator, "\\n") catch @panic("out of memory"),
            '\r' => out.appendSlice(b.allocator, "\\r") catch @panic("out of memory"),
            '\t' => out.appendSlice(b.allocator, "\\t") catch @panic("out of memory"),
            else => out.append(b.allocator, byte) catch @panic("out of memory"),
        }
    }
    return out.items;
}

fn fromRoot(b: *Build, relative: []const u8) []const u8 {
    return b.root.joinString(b.allocator, relative) catch @panic("out of memory");
}
