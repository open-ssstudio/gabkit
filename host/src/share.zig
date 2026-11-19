const std = @import("std");
const builtin = @import("builtin");

/// Queue the system share sheet from a running host. Both strings must be UTF-8.
/// Success means Android accepted the request onto its UI thread's queue.
pub fn text(title: []const u8, body: []const u8) error{ Unsupported, ShareUnavailable }!void {
    if (!builtin.abi.isAndroid()) return error.Unsupported;
    return Android.text(title, body);
}

const Android = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    // Bound UTF-16 payloads and their copies in the chooser's Binder transaction.
    const max_bytes = 64 * 1024;

    fn text(title: []const u8, body: []const u8) error{ShareUnavailable}!void {
        if (title.len > max_bytes or body.len > max_bytes - title.len) return error.ShareUnavailable;

        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return error.ShareUnavailable));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        if (jni.ExceptionCheck.?(env) != 0) return error.ShareUnavailable;

        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return error.ShareUnavailable);
        defer jni.DeleteLocalRef.?(env, activity);
        const class = jni.GetObjectClass.?(env, activity) orelse return error.ShareUnavailable;
        defer jni.DeleteLocalRef.?(env, class);
        const method = jni.GetMethodID.?(env, class, "gkShareText", "(Ljava/lang/String;Ljava/lang/String;)Z") orelse
            return error.ShareUnavailable;
        const java_title = try newString(env, title);
        defer jni.DeleteLocalRef.?(env, java_title);
        const java_body = try newString(env, body);
        defer jni.DeleteLocalRef.?(env, java_body);
        const args = [_]ndk.jvalue{ .{ .l = java_title }, .{ .l = java_body } };
        const queued = jni.CallBooleanMethodA.?(env, activity, method, &args);
        if (jni.ExceptionCheck.?(env) != 0 or queued == 0) return error.ShareUnavailable;
    }

    fn newString(env: *ndk.JNIEnv, utf8: []const u8) error{ShareUnavailable}!ndk.jstring {
        const allocator = std.heap.c_allocator;
        const utf16 = std.unicode.utf8ToUtf16LeAlloc(allocator, utf8) catch return error.ShareUnavailable;
        defer allocator.free(utf16);
        return env.*.*.NewString.?(env, utf16.ptr, @intCast(utf16.len)) orelse error.ShareUnavailable;
    }
};

test "share is unsupported off Android" {
    if (!builtin.abi.isAndroid()) try std.testing.expectError(error.Unsupported, text("Title", "Body"));
}
