const std = @import("std");
const vulkan_patch = @import("third_party/sdl-vulkan/patch.zig");

sysroot: []const u8,
triple: []const u8,
lib_dir: []const u8,

const Android = @This();

pub fn init(b: *std.Build, target: std.Build.ResolvedTarget) Android {
    const ndk = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse
        b.fmt("{s}/Android/Sdk/ndk/27.1.12297006", .{b.graph.environ_map.get("HOME") orelse "."});
    const ndk_host = switch (b.graph.host.result.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => @panic("Unsupported Android NDK host"),
    };
    const arch = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64",
        .x86_64 => "x86_64",
        else => @panic("The host supports Android arm64-v8a and x86_64"),
    };
    const sysroot = b.fmt("{s}/toolchains/llvm/prebuilt/{s}/sysroot", .{ ndk, ndk_host });
    const triple = b.fmt("{s}-linux-android", .{arch});
    return .{
        .sysroot = sysroot,
        .triple = triple,
        .lib_dir = b.fmt("{s}/usr/lib/{s}/{d}", .{ sysroot, triple, target.result.os.version_range.linux.android }),
    };
}

fn headers(ndk: Android, b: *std.Build) [2]std.Build.LazyPath {
    return .{
        .{ .cwd_relative = b.fmt("{s}/usr/include/{s}", .{ ndk.sysroot, ndk.triple }) },
        .{ .cwd_relative = b.fmt("{s}/usr/include", .{ndk.sysroot}) },
    };
}

pub fn tool(ndk: Android, b: *std.Build, name: []const u8) []const u8 {
    const suffix = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
    return b.fmt("{s}/bin/{s}{s}", .{ std.fs.path.dirname(ndk.sysroot).?, name, suffix });
}

pub fn addTranslateHeaders(ndk: Android, translate: *std.Build.Step.TranslateC) void {
    translate.defineCMacro("_FORTIFY_SOURCE", "0");
    for (ndk.headers(translate.step.owner)) |dir| translate.addSystemIncludePath(dir);
}

pub fn addHeaders(ndk: Android, module: *std.Build.Module) void {
    for (ndk.headers(module.owner)) |dir| module.addSystemIncludePath(dir);
}

pub fn addLinkPaths(ndk: Android, module: *std.Build.Module) void {
    module.addLibraryPath(.{ .cwd_relative = ndk.lib_dir });
    module.addLibraryPath(.{ .cwd_relative = module.owner.fmt("{s}/usr/lib/{s}", .{ ndk.sysroot, ndk.triple }) });
}

pub fn libcFile(ndk: Android, b: *std.Build) std.Build.LazyPath {
    return b.addWriteFiles().add("android.libc", b.fmt(
        "include_dir={0s}/usr/include\nsys_include_dir={0s}/usr/include/{1s}\ncrt_dir={2s}\n" ++
            "cc_dir={2s}\nmsvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
        .{ ndk.sysroot, ndk.triple, ndk.lib_dir },
    ));
}

/// The SDL subsystems the Android build compiles out (`SDL_<NAME>_DISABLED`). `SDL_Init` fails for any of them that has an
/// init flag, so the host strips those flags from `Config.init_flags` (`app.platformInitFlags` derives its mask from this list).
/// Joystick and haptic are built (SDL's Android backends over `SDLControllerManager`); HIDAPI stays off, so there is no Bluetooth
/// permission and pads come through Android's own input device mapping.
pub const disabled_subsystems = [_][]const u8{ "CAMERA", "HIDAPI", "RENDER", "SENSOR" };

const disabled_defines = blk: {
    var text: []const u8 = "";
    for (disabled_subsystems) |name| text = text ++ "#define SDL_" ++ name ++ "_DISABLED 1\n";
    break :blk text;
};

pub fn addSdl(ndk: Android, b: *std.Build, release: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    const config = b.addWriteFiles();
    _ = config.add("SDL_build_config.h", disabled_defines ++
        \\#include "build_config/SDL_build_config_android.h"
        \\#undef SDL_VIDEO_OPENGL_ES
        \\#undef SDL_VIDEO_OPENGL_ES2
        \\#undef SDL_VIDEO_OPENGL_EGL
        \\#undef SDL_VIDEO_RENDER_OGL_ES2
        \\#undef SDL_VIDEO_RENDER_VULKAN
        \\#undef SDL_VIDEO_RENDER_GPU
        \\#undef SDL_JOYSTICK_HIDAPI
        \\#undef SDL_JOYSTICK_VIRTUAL
        \\#define HAVE_O_CLOEXEC 1
        \\#define HAVE_GETAUXVAL 1
        \\#define HAVE_PTHREAD_CONDATTR_SETCLOCK 1
        \\#define HAVE_PTHREAD_SETNAME_NP 1
        \\#define HAVE_SEM_TIMEDWAIT 1
    );
    mod.addIncludePath(config.getDirectory());
    mod.addIncludePath(release.path("include"));
    mod.addIncludePath(release.path("src"));
    mod.addSystemIncludePath(release.path("src/video/khronos"));
    ndk.addHeaders(mod);
    ndk.addLinkPaths(mod);
    mod.addCMacro("SDL_STATIC_LIB", "1");
    mod.addCSourceFiles(.{ .root = release.path("src"), .files = sources, .flags = &.{"-fno-strict-aliasing"} });
    vulkan_patch.apply(b, mod, release);
    // SDLActivity registers the JNI stubs even when the HIDAPI backend is disabled.
    mod.addCSourceFile(.{ .file = release.path("src/hidapi/android/hid.cpp"), .flags = &.{ "-DSDL_HIDAPI_DISABLED=1", "-fno-exceptions", "-fno-rtti" } });
    for ([_][]const u8{ "android", "log", "dl", "m", "OpenSLES" }) |name| mod.linkSystemLibrary(name, .{ .use_pkg_config = .no });
    const lib = b.addLibrary(.{ .name = "SDL3", .root_module = mod, .linkage = .static });
    lib.setLibCFile(ndk.libcFile(b));
    return lib;
}

const sources: []const []const u8 = &.{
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
    "gpu/SDL_gpu.c",
    "haptic/SDL_haptic.c",
    "haptic/android/SDL_syshaptic.c",
    "hidapi/SDL_hidapi.c",
    "io/SDL_asyncio.c",
    "io/SDL_iostream.c",
    "io/generic/SDL_asyncio_generic.c",
    "joystick/SDL_gamepad.c",
    "joystick/SDL_joystick.c",
    "joystick/SDL_steam_virtual_gamepad.c",
    "joystick/controller_type.c",
    "joystick/android/SDL_sysjoystick.c",
    "sensor/dummy/SDL_dummysensor.c",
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
    "thread/SDL_thread.c",
    "time/SDL_time.c",
    "timer/SDL_timer.c",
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
    "core/android/SDL_android.c",
    "misc/android/SDL_sysurl.c",
    "audio/openslES/SDL_openslES.c",
    "audio/aaudio/SDL_aaudio.c",
    "filesystem/android/SDL_sysfilesystem.c",
    "filesystem/posix/SDL_sysfsops.c",
    "power/android/SDL_syspower.c",
    "locale/android/SDL_syslocale.c",
    "time/unix/SDL_systime.c",
    "timer/unix/SDL_systimer.c",
    "video/android/SDL_androidclipboard.c",
    "video/android/SDL_androidevents.c",
    "video/android/SDL_androidgl.c",
    "video/android/SDL_androidkeyboard.c",
    "video/android/SDL_androidmessagebox.c",
    "video/android/SDL_androidmouse.c",
    "video/android/SDL_androidpen.c",
    "video/android/SDL_androidtouch.c",
    "video/android/SDL_androidvideo.c",
    "video/android/SDL_androidvulkan.c",
    "video/android/SDL_androidwindow.c",
    "thread/pthread/SDL_systhread.c",
    "thread/pthread/SDL_sysmutex.c",
    "thread/pthread/SDL_syscond.c",
    "thread/pthread/SDL_sysrwlock.c",
    "thread/pthread/SDL_systls.c",
    "thread/pthread/SDL_syssem.c",
    "dialog/SDL_dialog.c",
    "dialog/SDL_dialog_utils.c",
    "dialog/android/SDL_androiddialog.c",
    "dialog/unix/SDL_zenitymessagebox.c",
    "process/SDL_process.c",
    "tray/SDL_tray_utils.c",
    "gpu/vulkan/SDL_gpu_vulkan.c",
    "storage/generic/SDL_genericstorage.c",
    "process/dummy/SDL_dummyprocess.c",
    "tray/dummy/SDL_tray.c",
    "main/generic/SDL_sysmain_callbacks.c",
};
