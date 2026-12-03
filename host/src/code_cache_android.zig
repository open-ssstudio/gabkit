//! The app's code cache directory (`Context.getCodeCacheDir()`) for the Vulkan pipeline cache (docs/host.md "Pipeline
//! cache"): not backed up, and cleared by the system when the app is updated. Raw JNI on the SDL thread like power_android.zig;
//! no Java glue. Elsewhere `path` returns null and nothing Android is compiled.
const builtin = @import("builtin");

pub const supported = builtin.abi.isAndroid();

/// The absolute path of the code cache directory copied into `buf`; null when it cannot be read (no activity yet, a Java
/// exception, a path longer than `buf`). SDL thread.
pub fn path(buf: []u8) ?[]const u8 {
    if (!supported) return null;
    return Impl.path(buf);
}

const Impl = struct {
    const std = @import("std");
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;
    const Context = struct { env: Env, jni: Table };

    fn clear(c: Context) bool {
        if (c.jni.ExceptionCheck.?(c.env) == 0) return false;
        c.jni.ExceptionClear.?(c.env);
        return true;
    }

    fn deleteLocal(c: Context, ref: ndk.jobject) void {
        if (ref != null) c.jni.DeleteLocalRef.?(c.env, ref);
    }

    fn path(buf: []u8) ?[]const u8 {
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const c: Context = .{ .env = env, .jni = env.* };
        // Another caller's pending exception is not ours to call over or clear.
        if (c.jni.ExceptionCheck.?(env) != 0) return null;
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer deleteLocal(c, activity);
        const activity_class = c.jni.GetObjectClass.?(env, activity) orelse return null;
        defer deleteLocal(c, activity_class);
        const get_dir = c.jni.GetMethodID.?(env, activity_class, "getCodeCacheDir", "()Ljava/io/File;");
        if (clear(c) or get_dir == null) return null;
        const file = c.jni.CallObjectMethodA.?(env, activity, get_dir, null);
        if (clear(c) or file == null) return null;
        defer deleteLocal(c, file);
        const file_class = c.jni.GetObjectClass.?(env, file) orelse return null;
        defer deleteLocal(c, file_class);
        const get_path = c.jni.GetMethodID.?(env, file_class, "getAbsolutePath", "()Ljava/lang/String;");
        if (clear(c) or get_path == null) return null;
        const jstr = c.jni.CallObjectMethodA.?(env, file, get_path, null);
        if (clear(c) or jstr == null) return null;
        defer deleteLocal(c, jstr);
        const chars = c.jni.GetStringUTFChars.?(env, jstr, null) orelse {
            _ = clear(c); // an OutOfMemoryError is pending
            return null;
        };
        defer c.jni.ReleaseStringUTFChars.?(env, jstr, chars);
        const text = std.mem.span(chars);
        if (text.len == 0 or text.len > buf.len) return null;
        @memcpy(buf[0..text.len], text);
        return buf[0..text.len];
    }
};
