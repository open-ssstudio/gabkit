//! SDL3 for iOS, built from the release tarball like the Android one (`sdl_android.zig`).
//! The castholm package this host uses on desktop has no iOS target. Only the pieces a GPU
//! game needs are compiled: the UIKit video driver with its Metal view, SDL_GPU's Metal driver,
//! Core Audio, the main-callback loop on a `CADisplayLink`, and the Apple joystick and sensor
//! backends. OpenGL ES, SDL_Render, Vulkan, HIDAPI and the camera are compiled out.
//! The Objective-C needs Apple's headers, so this runs only when the build itself runs on a Mac.
const std = @import("std");

/// The SDL subsystems the iOS build compiles out (`SDL_<NAME>_DISABLED`).
pub const disabled_subsystems = [_][]const u8{ "CAMERA", "HIDAPI", "RENDER" };

const disabled_defines = blk: {
    var text: []const u8 = "";
    for (disabled_subsystems) |name| text = text ++ "#define SDL_" ++ name ++ "_DISABLED 1\n";
    break :blk text;
};

const frameworks = [_][]const u8{
    "Foundation",  "UIKit",       "QuartzCore",   "CoreGraphics", "Metal",      "CoreVideo",
    "AudioToolbox", "AVFAudio",   "AVFoundation", "CoreAudio",    "CoreMotion", "GameController",
    "CoreHaptics", "CoreFoundation", "UniformTypeIdentifiers", "UserNotifications",
};

/// The SDK paths found so far, one per destination (`xcrun` runs once for each): iPhoneOS, then iPhoneSimulator.
var sdk_cache: [2]?[]const u8 = .{ null, null };
var sdk_probed: [2]bool = .{ false, false };

/// Apple's SDK for this target (iPhoneOS or iPhoneSimulator), found with `xcrun`, or null without Xcode. Zig finds it by
/// itself only for macOS.
pub fn sdkPath(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (b.graph.host.result.os.tag != .macos) return null;
    const slot: usize = if (target.result.abi == .simulator) 1 else 0;
    if (!sdk_probed[slot]) {
        sdk_probed[slot] = true;
        // The answer depends on the machine's Xcode, which the build cache cannot see.
        b.graph.poisonCache();
        sdk_cache[slot] = std.zig.system.darwin.getSdk(b.graph.arena, b.graph.io, &target.result);
    }
    return sdk_cache[slot];
}

/// A libc description for Zig's libc++ and for C and C++ sources of an iOS target: the SDK's headers.
pub fn libcFile(b: *std.Build, sdk: []const u8) std.Build.LazyPath {
    return b.addWriteFiles().add("ios.libc", b.fmt(
        "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include\ncrt_dir={0s}/usr/lib\n" ++
            "msvc_lib_dir=\nkernel32_lib_dir=\ngcc_dir=\ndarwin_sdk_dir={0s}\n",
        .{sdk},
    ));
}

/// Makes the SDK's headers, frameworks and libraries (libobjc) visible to `module`.
pub fn addSdkPaths(module: *std.Build.Module, sdk: []const u8) void {
    const b = module.owner;
    module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "include" }) });
    module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System", "Library", "Frameworks" }) });
    // UIKit's headers import UIUtilities from here (SDK 27); `-isysroot` would add it.
    module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System", "Library", "SubFrameworks" }) });
    module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "lib" }) });
}

pub fn addSdl(b: *std.Build, release: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    const config = b.addWriteFiles();
    _ = config.add("SDL_build_config.h", disabled_defines ++
        \\#include "build_config/SDL_build_config_ios.h"
        \\#undef SDL_VIDEO_OPENGL_ES
        \\#undef SDL_VIDEO_OPENGL_ES2
        \\#undef SDL_VIDEO_RENDER_OGL_ES2
        \\#undef SDL_VIDEO_RENDER_METAL
        \\#undef SDL_VIDEO_RENDER_GPU
        \\#undef SDL_VIDEO_VULKAN
        \\#undef SDL_GPU_VULKAN
        \\#undef SDL_CAMERA_DRIVER_COREMEDIA
        \\#undef SDL_CAMERA_DRIVER_DUMMY
    );
    mod.addIncludePath(config.getDirectory());
    mod.addIncludePath(release.path("include"));
    mod.addIncludePath(release.path("src"));
    addSdkPaths(mod, sdkPath(b, target).?);
    mod.addCMacro("SDL_STATIC_LIB", "1");
    mod.addCSourceFiles(.{ .root = release.path("src"), .files = c_sources, .flags = &.{"-fno-strict-aliasing"} });
    mod.addCSourceFiles(.{ .root = release.path("src"), .files = objc_sources, .flags = &.{ "-fno-strict-aliasing", "-fobjc-arc" } });
    addMetalDriver(b, mod, release, target.result.abi == .simulator);
    for (frameworks) |name| mod.linkFramework(name, .{});
    return b.addLibrary(.{ .name = "SDL3", .root_module = mod, .linkage = .static });
}

/// SHA-256 of SDL 3.4.20's `gpu/metal/SDL_gpu_metal.m`, the file the simulator edit below was written against.
const metal_driver_sha256 = "c41934c720d813fec6c89c061ea8daafef1e1f9c36f65481563f8a7f36cb6ed8";
const metal_family_check = "hasHardwareSupport = [device supportsFamily:MTLGPUFamilyApple3];";

/// SDL_GPU's Metal driver. In the simulator the check for an Apple3 GPU family is dropped: the simulator's Metal device ("Apple
/// iOS simulator GPU") reports no family at all, yet draws what the driver asks of it. A phone keeps the check. Like the Vulkan
/// patch (`third_party/sdl-vulkan/patch.zig`), the pinned source stays untouched, its hash is checked, and the edit must match once.
fn addMetalDriver(b: *std.Build, mod: *std.Build.Module, release: *std.Build.Dependency, simulator: bool) void {
    const rel = "src/gpu/metal/SDL_gpu_metal.m";
    const flags: []const []const u8 = &.{ "-fno-strict-aliasing", "-fobjc-arc" };
    if (!simulator) return mod.addCSourceFile(.{ .file = release.path(rel), .flags = flags });
    b.dependOnFileMetadata(release.path(rel));
    const io = b.graph.io;
    const dir = release.builder.root.openDir(io, ".", .{}) catch @panic("iOS SDL: cannot open the pinned SDL directory");
    defer dir.close(io);
    const text = dir.readFileAlloc(io, rel, b.allocator, .limited(4 << 20)) catch @panic("iOS SDL: cannot read SDL_gpu_metal.m");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &hex, metal_driver_sha256))
        std.debug.panic("iOS SDL: SDL_gpu_metal.m changed (sha256 {s}); re-review the simulator edit in host/sdl_ios.zig", .{&hex});
    if (std.mem.count(u8, text, metal_family_check) != 1) @panic("iOS SDL: the Apple3 family check is not in SDL_gpu_metal.m exactly once");
    const patched = std.mem.replaceOwned(u8, b.allocator, text, metal_family_check, "hasHardwareSupport = true; // gabkit: simulator") catch @panic("out of memory");
    mod.addCSourceFile(.{ .file = b.addWriteFiles().add("SDL_gpu_metal.m", patched), .flags = flags });
    mod.addIncludePath(release.path("src/gpu/metal"));
}

const c_sources: []const []const u8 = &.{
    "SDL.c",
    "SDL_assert.c",
    "SDL_error.c",
    "SDL_guid.c",
    "SDL_hashtable.c",
    "SDL_hints.c",
    "SDL_list.c",
    "SDL_log.c",
    "SDL_properties.c",
    "SDL_utils.c",
    "atomic/SDL_atomic.c",
    "atomic/SDL_spinlock.c",
    "audio/SDL_audio.c",
    "audio/SDL_audiocvt.c",
    "audio/SDL_audiodev.c",
    "audio/SDL_audioqueue.c",
    "audio/SDL_audioresample.c",
    "audio/SDL_audiotypecvt.c",
    "audio/SDL_mixer.c",
    "audio/SDL_wave.c",
    "audio/dummy/SDL_dummyaudio.c",
    "camera/SDL_camera.c",
    "core/SDL_core_unsupported.c",
    "cpuinfo/SDL_cpuinfo.c",
    "dynapi/SDL_dynapi.c",
    "events/SDL_categories.c",
    "events/SDL_clipboardevents.c",
    "events/SDL_displayevents.c",
    "events/SDL_dropevents.c",
    "events/SDL_events.c",
    "events/SDL_eventwatch.c",
    "events/SDL_keyboard.c",
    "events/SDL_keymap.c",
    "events/SDL_keysym_to_keycode.c",
    "events/SDL_keysym_to_scancode.c",
    "events/SDL_mouse.c",
    "events/SDL_pen.c",
    "events/SDL_quit.c",
    "events/SDL_scancode_tables.c",
    "events/SDL_touch.c",
    "events/SDL_windowevents.c",
    "events/imKStoUCS.c",
    "filesystem/SDL_filesystem.c",
    "filesystem/posix/SDL_sysfsops.c",
    "gpu/SDL_gpu.c",
    "haptic/SDL_haptic.c",
    "haptic/dummy/SDL_syshaptic.c",
    "hidapi/SDL_hidapi.c",
    "io/SDL_asyncio.c",
    "io/SDL_iostream.c",
    "io/generic/SDL_asyncio_generic.c",
    "joystick/SDL_gamepad.c",
    "joystick/SDL_joystick.c",
    "joystick/SDL_steam_virtual_gamepad.c",
    "joystick/controller_type.c",
    "joystick/virtual/SDL_virtualjoystick.c",
    "render/SDL_render.c",
    "render/SDL_render_unsupported.c",
    "render/SDL_yuv_sw.c",
    "locale/SDL_locale.c",
    "main/SDL_main_callbacks.c",
    "main/SDL_runapp.c",
    "misc/SDL_libusb.c",
    "misc/SDL_url.c",
    "power/SDL_power.c",
    "sensor/SDL_sensor.c",
    "stdlib/SDL_crc16.c",
    "stdlib/SDL_crc32.c",
    "stdlib/SDL_getenv.c",
    "stdlib/SDL_iconv.c",
    "stdlib/SDL_malloc.c",
    "stdlib/SDL_memcpy.c",
    "stdlib/SDL_memmove.c",
    "stdlib/SDL_memset.c",
    "stdlib/SDL_mslibc.c",
    "stdlib/SDL_murmur3.c",
    "stdlib/SDL_qsort.c",
    "stdlib/SDL_random.c",
    "stdlib/SDL_stdlib.c",
    "stdlib/SDL_string.c",
    "stdlib/SDL_strtokr.c",
    "storage/SDL_storage.c",
    "storage/generic/SDL_genericstorage.c",
    "thread/SDL_thread.c",
    "thread/pthread/SDL_systhread.c",
    "thread/pthread/SDL_sysmutex.c",
    "thread/pthread/SDL_syscond.c",
    "thread/pthread/SDL_sysrwlock.c",
    "thread/pthread/SDL_systls.c",
    "thread/pthread/SDL_syssem.c",
    "time/SDL_time.c",
    "time/unix/SDL_systime.c",
    "timer/SDL_timer.c",
    "timer/unix/SDL_systimer.c",
    "video/SDL_RLEaccel.c",
    "video/SDL_blit.c",
    "video/SDL_blit_0.c",
    "video/SDL_blit_1.c",
    "video/SDL_blit_A.c",
    "video/SDL_blit_N.c",
    "video/SDL_blit_auto.c",
    "video/SDL_blit_copy.c",
    "video/SDL_blit_slow.c",
    "video/SDL_bmp.c",
    "video/SDL_clipboard.c",
    "video/SDL_egl.c",
    "video/SDL_fillrect.c",
    "video/SDL_pixels.c",
    "video/SDL_rect.c",
    "video/SDL_rotate.c",
    "video/SDL_stb.c",
    "video/SDL_stretch.c",
    "video/SDL_surface.c",
    "video/SDL_video.c",
    "video/SDL_video_unsupported.c",
    "video/SDL_vulkan_utils.c",
    "video/SDL_yuv.c",
    "video/dummy/SDL_nullevents.c",
    "video/dummy/SDL_nullframebuffer.c",
    "video/dummy/SDL_nullvideo.c",
    "video/yuv2rgb/yuv_rgb_lsx.c",
    "video/yuv2rgb/yuv_rgb_sse.c",
    "video/yuv2rgb/yuv_rgb_std.c",
    "libm/e_atan2.c",
    "libm/e_exp.c",
    "libm/e_fmod.c",
    "libm/e_log.c",
    "libm/e_log10.c",
    "libm/e_pow.c",
    "libm/e_rem_pio2.c",
    "libm/e_sqrt.c",
    "libm/k_cos.c",
    "libm/k_rem_pio2.c",
    "libm/k_sin.c",
    "libm/k_tan.c",
    "libm/s_atan.c",
    "libm/s_copysign.c",
    "libm/s_cos.c",
    "libm/s_fabs.c",
    "libm/s_floor.c",
    "libm/s_isinf.c",
    "libm/s_isinff.c",
    "libm/s_isnan.c",
    "libm/s_isnanf.c",
    "libm/s_modf.c",
    "libm/s_scalbn.c",
    "libm/s_sin.c",
    "libm/s_tan.c",
    "loadso/dlopen/SDL_sysloadso.c",
    "dialog/SDL_dialog.c",
    "dialog/SDL_dialog_utils.c",
    "dialog/dummy/SDL_dummydialog.c",
    "process/SDL_process.c",
    "process/dummy/SDL_dummyprocess.c",
    "tray/SDL_tray_utils.c",
    "tray/dummy/SDL_tray.c",
};

const objc_sources: []const []const u8 = &.{
    "audio/coreaudio/SDL_coreaudio.m",
    "filesystem/cocoa/SDL_sysfilesystem.m",
    "joystick/apple/SDL_mfijoystick.m",
    "locale/macos/SDL_syslocale.m",
    "main/ios/SDL_sysmain_callbacks.m",
    "misc/ios/SDL_sysurl.m",
    "power/uikit/SDL_syspower.m",
    "sensor/coremotion/SDL_coremotionsensor.m",
    "video/uikit/SDL_uikitappdelegate.m",
    "video/uikit/SDL_uikitclipboard.m",
    "video/uikit/SDL_uikitevents.m",
    "video/uikit/SDL_uikitmessagebox.m",
    "video/uikit/SDL_uikitmetalview.m",
    "video/uikit/SDL_uikitmodes.m",
    "video/uikit/SDL_uikitopengles.m",
    "video/uikit/SDL_uikitopenglview.m",
    "video/uikit/SDL_uikitpen.m",
    "video/uikit/SDL_uikitvideo.m",
    "video/uikit/SDL_uikitview.m",
    "video/uikit/SDL_uikitviewcontroller.m",
    "video/uikit/SDL_uikitvulkan.m",
    "video/uikit/SDL_uikitwindow.m",
};
