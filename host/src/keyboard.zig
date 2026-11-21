const builtin = @import("builtin");

/// Bottom inset of the on-screen keyboard in drawable pixels, 0 when hidden or off Android.
/// SDL reports only shown or hidden, so the generated `MainActivity` publishes the height in a static
/// field. Call from the SDL callback thread.
pub fn bottom() i32 {
    if (!builtin.abi.isAndroid()) return 0;
    return Android.bottom();
}

const Android = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    // The activity class is process-lifetime, so the global ref and field id are cached once.
    var class: ndk.jclass = null;
    var field: ndk.jfieldID = null;
    var unavailable = false;

    fn bottom() i32 {
        if (unavailable) return 0;
        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return 0));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        if (field == null and !lookup(env, jni)) {
            unavailable = true;
            return 0;
        }
        return jni.GetStaticIntField.?(env, class, field);
    }

    fn lookup(env: *ndk.JNIEnv, jni: *const ndk.struct_JNINativeInterface) bool {
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return false);
        defer jni.DeleteLocalRef.?(env, activity);
        const local = jni.GetObjectClass.?(env, activity) orelse return false;
        defer jni.DeleteLocalRef.?(env, local);
        field = jni.GetStaticFieldID.?(env, local, "gkKeyboardBottom", "I");
        if (field == null) return false;
        class = jni.NewGlobalRef.?(env, local);
        return class != null;
    }
};
