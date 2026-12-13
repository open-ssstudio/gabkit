const builtin = @import("builtin");
const sdl = @import("sdl");

/// Bottom inset of the on-screen keyboard in drawable pixels, 0 when hidden, on desktop, or on Android 10
/// and older, where the system pans the window instead. SDL reports only shown or hidden, so the generated
/// `MainActivity` publishes the height in a static field on Android, and `ios_bridge.m` keeps the part of UIKit's keyboard
/// frame that covers the window on iOS (a floating keyboard that does not reach the bottom counts as 0). Call from the SDL
/// callback thread.
pub fn bottom() i32 {
    if (builtin.abi.isAndroid()) return Android.bottom();
    if (builtin.os.tag == .ios) return Ios.bottom();
    return 0;
}

const Ios = struct {
    extern fn gk_ios_keyboard_points() f32;

    fn bottom() i32 {
        const points = gk_ios_keyboard_points();
        if (points <= 0) return 0;
        const window = appWindow() orelse return 0;
        // SDL sizes an iOS window in points; the drawable has `density` pixels to each.
        return @intFromFloat(@round(points * sdl.SDL_GetWindowPixelDensity(window)));
    }

    /// The window the player types into: the one with keyboard focus, else the first one (a host opens a single window).
    fn appWindow() ?*sdl.SDL_Window {
        if (sdl.SDL_GetKeyboardFocus()) |window| return window;
        var count: c_int = 0;
        const windows = sdl.SDL_GetWindows(&count) orelse return null;
        defer sdl.SDL_free(@ptrCast(windows));
        return if (count > 0) windows[0] else null;
    }
};

const Android = struct {
    const ndk = @import("asset_ndk");

    // The activity class is process-lifetime, so the global ref and field id are cached once.
    var class: ndk.jclass = null;
    var field: ndk.jfieldID = null;
    var unavailable = false;

    fn bottom() i32 {
        if (unavailable) return 0;
        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return 0));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        // Another caller's pending exception is not ours to call into JNI over or clear.
        if (jni.ExceptionCheck.?(env) != 0) return 0;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        if (field == null) {
            // No activity yet is transient; a missing field is permanent.
            const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return 0);
            defer jni.DeleteLocalRef.?(env, activity);
            if (!lookup(env, jni, activity)) {
                unavailable = true;
                return 0;
            }
        }
        return jni.GetStaticIntField.?(env, class, field);
    }

    fn lookup(env: *ndk.JNIEnv, jni: *const ndk.struct_JNINativeInterface, activity: ndk.jobject) bool {
        const local = jni.GetObjectClass.?(env, activity) orelse return false;
        defer jni.DeleteLocalRef.?(env, local);
        const id = jni.GetStaticFieldID.?(env, local, "gkKeyboardBottom", "I") orelse return false;
        const global = jni.NewGlobalRef.?(env, local) orelse return false;
        class = global;
        field = id;
        return true;
    }
};
