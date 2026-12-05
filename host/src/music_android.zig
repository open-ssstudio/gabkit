//! `AudioManager.isMusicActive()` over raw JNI, for `music.zig`. A binder call: the caller rate limits it. Android only.
const builtin = @import("builtin");

/// Whether this build can ask Android about music.
pub const supported = builtin.abi.isAndroid();

/// Null when the service or the method cannot be reached right now.
pub fn isMusicActive() ?bool {
    if (!supported) return null;
    return Impl.isMusicActive();
}

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    fn isMusicActive() ?bool {
        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        // Another caller's pending exception is not ours to call over or clear.
        if (jni.ExceptionCheck.?(env) != 0) return null;
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer jni.DeleteLocalRef.?(env, activity);
        const activity_class = jni.GetObjectClass.?(env, activity) orelse return null;
        defer jni.DeleteLocalRef.?(env, activity_class);
        const get = jni.GetMethodID.?(env, activity_class, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;") orelse
            return fail(env, jni);
        const name = jni.NewStringUTF.?(env, "audio") orelse return fail(env, jni);
        defer jni.DeleteLocalRef.?(env, name);
        const args = [_]ndk.jvalue{.{ .l = name }};
        const manager = jni.CallObjectMethodA.?(env, activity, get, &args);
        if (jni.ExceptionCheck.?(env) != 0) return fail(env, jni);
        if (manager == null) return null;
        defer jni.DeleteLocalRef.?(env, manager);
        const manager_class = jni.GetObjectClass.?(env, manager) orelse return null;
        defer jni.DeleteLocalRef.?(env, manager_class);
        const active = jni.GetMethodID.?(env, manager_class, "isMusicActive", "()Z") orelse return fail(env, jni);
        const value = jni.CallBooleanMethodA.?(env, manager, active, null);
        if (jni.ExceptionCheck.?(env) != 0) return fail(env, jni);
        return value != 0;
    }

    fn fail(env: *ndk.JNIEnv, jni: *const ndk.struct_JNINativeInterface) ?bool {
        jni.ExceptionClear.?(env);
        return null;
    }
};
