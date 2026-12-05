//! The iOS app bundle: `addIosApp` (in build.zig) builds a game and the host for iOS, writes its `Info.plist`, stages the
//! assets and signs the result into a `.app` directory. It runs on a Mac, because Zig needs Apple's SDK to link UIKit and Metal.
const std = @import("std");
const sdl_ios = @import("sdl_ios.zig");
const android_apk = @import("android_apk.zig");

pub const Destination = enum {
    /// The iOS Simulator on an Apple silicon Mac. It runs an ad hoc signed bundle and needs no account.
    simulator,
    /// An iPhone or iPad (arm64).
    device,
};

pub const Orientation = enum { portrait, landscape, both };

/// Who signs the bundle.
pub const Signing = union(enum) {
    /// Not signed. Fine for a first look at the bundle, but a phone refuses to install it.
    none,
    /// Ad hoc (`codesign --sign -`). This is all the simulator needs.
    adhoc,
    /// A signing identity from the keychain, as `codesign --sign` takes it (a name or a SHA-1 hash).
    /// A device also needs the provisioning profile that lists this app id and the phone.
    identity: struct {
        name: []const u8,
        /// An `.mobileprovision` file, copied into the bundle as `embedded.mobileprovision`.
        profile: std.Build.LazyPath,
        /// The entitlements plist. It must match the profile (`application-identifier`, `get-task-allow`).
        entitlements: std.Build.LazyPath,
    },
};

/// The modules `Options.create_game` gets: the host built for the iOS target.
pub const Modules = struct {
    gk_host: *std.Build.Module,
    gk_ui: *std.Build.Module,
};

pub const Options = struct {
    /// Executable and bundle name. No spaces or slashes.
    name: []const u8,
    /// The name under the icon. Defaults to `name`.
    display_name: ?[]const u8 = null,
    /// `CFBundleIdentifier`, for example `com.example.game`.
    bundle_id: []const u8,
    /// `CFBundleShortVersionString`.
    version: []const u8 = "1.0",
    /// `CFBundleVersion`.
    build_number: []const u8 = "1",
    /// The lowest iOS the game runs on.
    minimum_os: std.SemanticVersion = .{ .major = 15, .minor = 0, .patch = 0 },
    destination: Destination = .simulator,
    optimize: std.builtin.OptimizeMode = .ReleaseSafe,
    orientation: Orientation = .both,
    /// A directory copied to `assets/` in the bundle, so `host.app.Config.asset_root` is `"assets"`.
    assets: ?std.Build.LazyPath = null,
    /// Defaults to `.adhoc` for the simulator and `.none` for a device.
    signing: ?Signing = null,
    /// The host package's options, as for `AndroidApkOptions.host`. Only options the game set reach the host dependency.
    host: android_apk.HostOptions = .{},
    /// Builds the game's root module for the iOS target. `addIosApp` adds the `gk_host` import to it itself.
    create_game: *const fn (b: *std.Build, dep: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, modules: Modules) *std.Build.Module,
};

pub const App = struct {
    /// The linked executable. Null when the app cannot be built on this machine (`bundle` and `install` then fail).
    exe: ?*std.Build.Step.Compile,
    /// The `.app` directory.
    bundle: std.Build.LazyPath,
    /// Copies the `.app` to `zig-out/ios/<name>.app`.
    install: *std.Build.Step,
};

/// Why an app cannot be built here, or null. A build.zig that wires an iOS app still configures on Linux or on a Mac without Xcode.
pub fn unavailable(b: *std.Build, options: Options) ?[]const u8 {
    if (b.graph.host.result.os.tag != .macos) return "iOS apps build only on a Mac: Zig needs Apple's SDK to link UIKit and Metal";
    if (sdl_ios.sdkPath(b, target(b, options)) == null) return "No iOS SDK found: install Xcode (`xcrun --sdk iphoneos --show-sdk-path` must work)";
    return null;
}

/// An app that cannot be built: its bundle and install step fail with `message` when a step that uses them runs.
pub fn failed(b: *std.Build, message: []const u8) App {
    const files = b.addWriteFiles();
    const fail = b.addFail(message);
    files.step.dependOn(&fail.step);
    return .{ .exe = null, .bundle = files.add("unavailable.app", ""), .install = &fail.step };
}

/// The target an iOS app builds for: arm64 on a device or in the simulator.
pub fn target(b: *std.Build, options: Options) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .ios,
        .abi = if (options.destination == .simulator) .simulator else null,
        .os_version_min = .{ .semver = options.minimum_os },
    });
}

/// `host` is `gk_host` configured with `target(...)` and `game` a module that exports the SDL callbacks
/// (`host.app.Callbacks(Game).exportMobile()`), as for `addMobileApp`.
pub fn link(b: *std.Build, host: *std.Build.Module, game: *std.Build.Module, options: Options) App {
    const resolved = host.resolved_target.?;
    std.debug.assert(resolved.result.os.tag == .ios);
    std.debug.assert((resolved.result.abi == .simulator) == (options.destination == .simulator));
    const host_build = host.owner;
    const sdk = sdl_ios.sdkPath(b, resolved).?;
    const root = b.createModule(.{
        .target = resolved,
        .optimize = host.optimize,
        .omit_frame_pointer = false,
        .strip = host.optimize.? != .debug,
        .link_libc = true,
        .imports = &.{.{ .name = "game", .module = game }},
        // `_start` stops Zig from adding its own entry point: SDL's `main` (main_callbacks.c) starts UIApplicationMain.
        .root_source_file = b.addWriteFiles().add("ios_entry.zig",
            \\const game = @import("game");
            \\const std = @import("std");
            \\pub const panic = if (@hasDecl(game, "panic")) game.panic else std.debug.FullPanic(std.debug.defaultPanic);
            \\pub const _start = {};
            \\comptime { _ = game; }
        ),
    });
    sdl_ios.addSdkPaths(root, sdk);
    game.addImport("gk_host", host);
    game.omit_frame_pointer = false;
    root.addIncludePath((host_build.lazyDependency("sdl_release", .{}) orelse unreachable).path("include"));
    root.addCSourceFile(.{ .file = host_build.path("src/main_callbacks.c") });
    const exe = b.addExecutable(.{ .name = options.name, .root_module = root });
    // Zig's libc++ and libc++abi are built for iOS here and need the SDK's libc headers.
    exe.setLibCFile(sdl_ios.libcFile(b, sdk));

    const signing: Signing = options.signing orelse switch (options.destination) {
        .simulator => .adhoc,
        .device => .none,
    };
    const plist = b.addWriteFiles().add("Info.plist", infoPlist(b, options));
    const assemble = b.addSystemCommand(&.{ "/bin/sh", "-c", assemble_script, "assemble" });
    // Works around a Zig linker issue (to report upstream): it leaves `__TEXT` unaligned, which a phone's kernel refuses at
    // launch. The simulator does not care. tools/macho-pad-text.zig pads it; the signature comes after.
    const pad = b.addRunArtifact(b.addExecutable(.{ .name = "macho-pad-text", .root_module = b.createModule(.{
        .root_source_file = host_build.path("tools/macho-pad-text.zig"),
        .target = b.graph.host,
    }) }));
    pad.addFileArg(exe.getEmittedBin());
    assemble.addFileArg(pad.addOutputFileArg(options.name));
    assemble.addFileArg(plist);
    const app_dir = b.fmt("{s}.app", .{options.name});
    const bundle = assemble.addOutputDirectoryArg(app_dir);
    assemble.addArg(options.name);
    if (options.assets) |assets| {
        // A Run directory argument hashes its path: stage the tree, so an edited asset changes the bundle.
        const stage = b.addWriteFiles();
        _ = stage.addCopyDirectory(assets, "assets", .{});
        assemble.addDirectoryArg(stage.getDirectory());
    } else assemble.addArg("");
    switch (signing) {
        .none => assemble.addArgs(&.{ "none", "", "", "" }),
        .adhoc => assemble.addArgs(&.{ "adhoc", "", "", "" }),
        .identity => |id| {
            assemble.addArgs(&.{ "identity", id.name });
            assemble.addFileArg(id.profile);
            assemble.addFileArg(id.entitlements);
        },
    }
    const install = b.addInstallDirectory(.{ .source_dir = bundle, .install_dir = .prefix, .install_subdir = b.fmt("ios/{s}", .{app_dir}) });
    return .{ .exe = exe, .bundle = bundle, .install = &install.step };
}

/// Arguments: executable, Info.plist, output .app, name, staged directory holding `assets` or "", mode, identity, profile, entitlements.
const assemble_script =
    \\set -e
    \\exe="$1" plist="$2" out="$3" name="$4" staged="$5" mode="$6" identity="$7" profile="$8" ent="$9"
    \\rm -rf "$out"; mkdir -p "$out"
    \\cp "$exe" "$out/$name"
    \\cp "$plist" "$out/Info.plist"
    \\[ -z "$staged" ] || cp -R "$staged/assets" "$out/assets"
    \\sign() { log=$(codesign --force "$@" 2>&1) || { echo "$log" >&2; exit 1; }; }
    \\case "$mode" in
    \\  adhoc) sign --sign - "$out" ;;
    \\  identity) cp "$profile" "$out/embedded.mobileprovision"; sign --sign "$identity" --entitlements "$ent" "$out" ;;
    \\esac
    \\exit 0
;

fn xml(b: *std.Build, text: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '&' => out.appendSlice(b.allocator, "&amp;") catch @panic("out of memory"),
        '<' => out.appendSlice(b.allocator, "&lt;") catch @panic("out of memory"),
        '>' => out.appendSlice(b.allocator, "&gt;") catch @panic("out of memory"),
        '"' => out.appendSlice(b.allocator, "&quot;") catch @panic("out of memory"),
        else => out.append(b.allocator, c) catch @panic("out of memory"),
    };
    return out.items;
}

fn infoPlist(b: *std.Build, options: Options) []const u8 {
    const orientations = switch (options.orientation) {
        .portrait => "<string>UIInterfaceOrientationPortrait</string>",
        .landscape => "<string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string>",
        .both => "<string>UIInterfaceOrientationPortrait</string><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string>",
    };
    const platform = if (options.destination == .simulator) "iPhoneSimulator" else "iPhoneOS";
    return b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\<key>CFBundleDevelopmentRegion</key><string>en</string>
        \\<key>CFBundleExecutable</key><string>{[name]s}</string>
        \\<key>CFBundleIdentifier</key><string>{[id]s}</string>
        \\<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        \\<key>CFBundleName</key><string>{[name]s}</string>
        \\<key>CFBundleDisplayName</key><string>{[display]s}</string>
        \\<key>CFBundlePackageType</key><string>APPL</string>
        \\<key>CFBundleShortVersionString</key><string>{[version]s}</string>
        \\<key>CFBundleVersion</key><string>{[build]s}</string>
        \\<key>CFBundleSupportedPlatforms</key><array><string>{[platform]s}</string></array>
        \\<key>MinimumOSVersion</key><string>{[min]d}.{[min_minor]d}</string>
        \\<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
        \\<key>UIRequiredDeviceCapabilities</key><array><string>arm64</string><string>metal</string></array>
        \\<key>UILaunchScreen</key><dict/>
        \\<key>UIRequiresFullScreen</key><true/>
        \\<key>UIApplicationSupportsIndirectInputEvents</key><true/>
        \\<key>UIStatusBarHidden</key><true/>
        \\<key>UIViewControllerBasedStatusBarAppearance</key><false/>
        \\<key>UISupportedInterfaceOrientations</key><array>{[orient]s}</array>
        \\<key>UISupportedInterfaceOrientations~ipad</key><array>{[orient]s}</array>
        \\</dict>
        \\</plist>
        \\
    , .{
        .name = xml(b, options.name),
        .display = xml(b, options.display_name orelse options.name),
        .id = xml(b, options.bundle_id),
        .version = xml(b, options.version),
        .build = xml(b, options.build_number),
        .platform = platform,
        .min = options.minimum_os.major,
        .min_minor = options.minimum_os.minor,
        .orient = orientations,
    });
}
