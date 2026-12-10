//! The player's accessibility settings the host reads: for now, reduced motion (docs/host.md "Reduced motion").
//!
//! Android: `Settings.Global.ANIMATOR_DURATION_SCALE` is 0 (Settings, Accessibility, Remove animations; also set by the
//! developer option). iOS: `UIAccessibilityIsReduceMotionEnabled`. Desktop has no
//! system value, so the game sets it. The system is read by `refresh`: the host calls it at start and when the app resumes,
//! never per frame. `setReducedMotion` overrides it on every platform (a settings toggle, a test, desktop). Frame thread only.
//!
//! A run under agent control (a script, a recording, a seed, a fixed step or a live `gk-ctl` connection) pins the override
//! to off, so shots, replays and device checks look the same on a phone with Remove animations on; the `reduced_motion`
//! command (`gk-ctl call reduced_motion on`, or a script's `.call` step) turns it on to test reduced motion.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");

var system_value = false;
var override: ?bool = null;

/// Whether movement should stand down: the override when set, else the system setting as of the last `refresh`.
/// The engine's ui plugin passes it to every attached `Screen.setReducedMotion`; call it for screens the plugin does not own.
pub fn reducedMotion() bool {
    return override orelse system_value;
}

/// A game's own choice, such as a settings toggle: true or false wins over the system, null goes back to the system.
pub fn setReducedMotion(choice: ?bool) void {
    override = choice;
}

/// Reads the platform setting again. The host does this at start and on resume; it costs a few JNI calls on Android.
pub fn refresh() void {
    system_value = readSystem();
}

/// The setting as the platform last gave it, whatever the override. False on desktop.
pub fn systemReducedMotion() bool {
    return system_value;
}

/// The argument of the `reduced_motion` agent command: `on`, `off` or `system` (no override), alone or as `value=on`.
pub fn parseChoice(args: []const u8) error{InvalidArgument}!?bool {
    var text = std.mem.trim(u8, args, " \t\r\n");
    if (std.mem.startsWith(u8, text, "value=")) text = text["value=".len..];
    if (std.mem.eql(u8, text, "on")) return true;
    if (std.mem.eql(u8, text, "off")) return false;
    if (std.mem.eql(u8, text, "system")) return null;
    return error.InvalidArgument;
}

fn readSystem() bool {
    if (builtin.abi.isAndroid()) return Android.reduceMotion();
    if (builtin.os.tag == .ios) return Ios.reduceMotion();
    return false;
}

const Ios = struct {
    extern fn gk_ios_reduce_motion() c_int;

    fn reduceMotion() bool {
        return gk_ios_reduce_motion() != 0;
    }
};

const Android = struct {
    const ndk = @import("asset_ndk");

    /// `Settings.Global.getFloat(activity.getContentResolver(), "animator_duration_scale", 1f) == 0`. Local references
    /// only; any failure (no activity yet, a missing method, an exception) counts as motion allowed.
    fn reduceMotion() bool {
        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return false));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        // Another caller's pending exception is not ours to call into JNI over or clear.
        if (jni.ExceptionCheck.?(env) != 0) return false;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return false);
        defer jni.DeleteLocalRef.?(env, activity);
        const activity_class = jni.GetObjectClass.?(env, activity) orelse return false;
        defer jni.DeleteLocalRef.?(env, activity_class);
        const get_resolver = jni.GetMethodID.?(env, activity_class, "getContentResolver", "()Landroid/content/ContentResolver;") orelse return false;
        const resolver = jni.CallObjectMethodA.?(env, activity, get_resolver, null) orelse return false;
        defer jni.DeleteLocalRef.?(env, resolver);
        const global = jni.FindClass.?(env, "android/provider/Settings$Global") orelse return false;
        defer jni.DeleteLocalRef.?(env, global);
        const get_float = jni.GetStaticMethodID.?(env, global, "getFloat", "(Landroid/content/ContentResolver;Ljava/lang/String;F)F") orelse return false;
        const name = jni.NewStringUTF.?(env, "animator_duration_scale") orelse return false;
        defer jni.DeleteLocalRef.?(env, name);
        const args = [_]ndk.jvalue{ .{ .l = resolver }, .{ .l = name }, .{ .f = 1 } };
        const scale = jni.CallStaticFloatMethodA.?(env, global, get_float, &args);
        if (jni.ExceptionCheck.?(env) != 0) return false;
        return scale == 0;
    }
};

test "the override wins over the system value and null gives the system back" {
    system_value = true;
    defer {
        system_value = false;
        override = null;
    }
    try std.testing.expect(reducedMotion());
    setReducedMotion(false);
    try std.testing.expect(!reducedMotion());
    setReducedMotion(true);
    try std.testing.expect(reducedMotion());
    setReducedMotion(null);
    try std.testing.expect(reducedMotion());
    system_value = false;
    try std.testing.expect(!reducedMotion());
}

test "the reduced_motion command argument" {
    try std.testing.expectEqual(@as(?bool, true), try parseChoice("on"));
    try std.testing.expectEqual(@as(?bool, false), try parseChoice(" value=off\n"));
    try std.testing.expectEqual(@as(?bool, null), try parseChoice("system"));
    try std.testing.expectError(error.InvalidArgument, parseChoice("maybe"));
}

test "refresh on desktop reads no system value" {
    refresh();
    try std.testing.expect(!systemReducedMotion());
}
