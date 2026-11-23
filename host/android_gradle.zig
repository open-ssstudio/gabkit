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
};

/// Returns the first problem with the Maven options, or null.
pub fn validate(b: *Build, maven: apk.Maven) ?[]const u8 {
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
    libs: [2]Path,
    ndk: Android,
) App {
    const id = options.identity;
    const maven = options.maven;
    const jarsigner = b.findProgram(.{ .names = &.{"jarsigner"} }) orelse
        return .{ .apk = apk.failed(b, "Android bundle signing requires jarsigner on PATH") };
    const stripped = apk.stripLibs(b, ndk, options, libs);

    // Gradle builds unsigned: AGP would store digests of the signing passwords in its execution history.
    const build = tool(b, dep, sdk, options, project(b, dep, sdl, sdk, options, stripped.libs, true), stripped.report);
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
    if (maven.shrink) {
        build.addArg("--mapping");
        const mapping = build.addOutputFileArg("mapping.txt");
        const install = b.addInstallFile(mapping, b.pathJoin(&.{ options.symbols_dir, "mapping.txt" }));
        install.step.dependOn(&stripped.report.step);
        after = &install.step;
    }
    const key_step: ?*Build.Step = if (id.signing == .debug) &apk.debugKeyStep(b, dep, sdk).step else null;
    const signed_apk = apk.signApk(b, dep, sdk, id, unsigned_apk, after);
    const signed_aab = signBundle(b, sdk, jarsigner, id, unsigned_aab, after, key_step);

    var update_step: ?*Build.Step = null;
    if (maven.lock_dir) |dir| {
        // Regenerate from scratch: the existing lock files are left out of the project.
        const update = tool(b, dep, sdk, options, project(b, dep, sdl, sdk, options, stripped.libs, false), stripped.report);
        update.addArgs(&.{ "--update-locks", fromRoot(b, dir) });
        update.has_side_effects = true;
        update_step = &update.step;
    }
    return .{ .apk = signed_apk, .aab = signed_aab, .update_locks = update_step };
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
    run.step.dependOn(&report.step);
    return run;
}

/// The Gradle project: wrapper, generated build files, sources, resources, libraries and assets.
fn project(b: *Build, dep: *Build.Dependency, sdl: *Build.Dependency, sdk: apk.Sdk, options: Options, libs: [2]Path, with_locks: bool) Path {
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

    _ = files.add("app/src/main/AndroidManifest.xml", apk.manifest(b, id, true));
    for (maven.manifests, 0..) |fragment, index| _ = files.addCopyFile(fragment, b.fmt("fragments/{d:0>3}.xml", .{index}));

    const resources = apk.resourceFiles(b, id).getDirectory().path(b, "res");
    _ = files.addCopyDirectory(resources, "app/src/main/res", .{});
    // Each game directory stays apart so AGP merges it with the generated resources or reports a duplicate.
    for (maven.resources, 0..) |dir, index| _ = files.addCopyDirectory(dir, b.fmt("app/res-game-{d}", .{index}), .{});

    const package_dir = std.mem.replaceOwned(u8, b.allocator, id.application_id, ".", "/") catch @panic("out of memory");
    _ = files.addCopyFile(apk.activitySource(b, id), b.fmt("app/src/main/java/{s}/MainActivity.java", .{package_dir}));
    for (apk.sdl_java_classes) |name| {
        _ = files.addCopyFile(
            sdl.path(b.fmt("android-project/app/src/main/java/org/libsdl/app/{s}.java", .{name})),
            b.fmt("app/src/main/java/org/libsdl/app/{s}.java", .{name}),
        );
    }
    for (maven.java_sources, 0..) |dir, index| _ = files.addCopyDirectory(dir, b.fmt("app/java-game-{d}", .{index}), .{});

    for ([_][]const u8{ "arm64-v8a", "x86_64" }, libs) |abi, lib| {
        _ = files.addCopyFile(lib, b.fmt("app/src/main/jniLibs/{s}/libmain.so", .{abi}));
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
    return render(b,
        \\plugins {
        \\    alias(libs.plugins.android.application)
        \\}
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
        \\            abiFilters += listOf("arm64-v8a", "x86_64")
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
        \\            isShrinkResources = @@SHRINK@@
        \\            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-gabkit.pro"@@RULES@@)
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
        \\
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
        .{ "@@SHRINK@@", if (maven.shrink) "true" else "false" },
        .{ "@@RULES@@", rules.items },
        .{ "@@SOURCES@@", sources.items },
        .{ "@@DEPENDENCIES@@", dependencies.items },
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
