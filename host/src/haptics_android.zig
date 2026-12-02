//! Android vibration for `haptics.zig`, over raw JNI like power_android.zig: `VibratorManager.getDefaultVibrator()` on API 31
//! and newer, else `getSystemService("vibrator")`, then `VibrationEffect.createPredefined` or `createOneShot` and
//! `Vibrator.vibrate(VibrationEffect)` (API 26; the minimum is 29). Binder calls: the `gk-haptics` worker only, never
//! the frame thread. Elsewhere `perform` is never called and nothing Android is compiled.
const builtin = @import("builtin");
const haptics = @import("haptics.zig");

pub const supported = builtin.abi.isAndroid();

/// One request, on the worker thread. Every JNI exception is cleared (a `SecurityException` without `VIBRATE` is
/// `.denied`); a missing vibrator or permission is remembered, so later calls return at once.
pub fn perform(_: ?*anyopaque, request: haptics.Request) haptics.Result {
    if (!supported) return .failed;
    return Impl.perform(request);
}

/// Drops the cached references once the worker has stopped: a relaunch in the same process must not keep an old
/// object alive or inherit a permanent failure.
pub fn release() void {
    if (supported) Impl.release();
}

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;
    const Context = struct { env: Env, jni: Table };

    // The worker thread alone touches these (`release` after it is joined), so there is no synchronisation.
    var app: ndk.jobject = null;
    var vibrator: ndk.jobject = null;
    var effect_class: ndk.jclass = null;
    var vibrate_id: ndk.jmethodID = null;
    var cancel_id: ndk.jmethodID = null;
    var predefined_id: ndk.jmethodID = null;
    var one_shot_id: ndk.jmethodID = null;
    var has_amplitude = false;
    /// A permanent verdict: the device has no vibrator, or the permission is not granted.
    var verdict: ?haptics.Result = null;

    // `VibrationEffect.EFFECT_*`.
    fn predefined(effect: haptics.Effect) i32 {
        return switch (effect) {
            .click => 0,
            .double_click => 1,
            .tick => 2,
            .heavy_click => 5,
        };
    }

    const default_amplitude: i32 = -1;

    fn context() ?Context {
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const jni: Table = env.*;
        // This thread is ours alone, so a pending exception is a failed call of ours: clear it, or every later call
        // would be refused.
        if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        return .{ .env = env, .jni = jni };
    }

    fn clear(c: Context) bool {
        if (c.jni.ExceptionCheck.?(c.env) == 0) return false;
        c.jni.ExceptionClear.?(c.env);
        return true;
    }

    fn deleteLocal(c: Context, ref: ndk.jobject) void {
        if (ref != null) c.jni.DeleteLocalRef.?(c.env, ref);
    }

    /// Clears a pending exception and says whether it was a `SecurityException`; null when none was pending.
    fn failure(c: Context) ?haptics.Result {
        if (c.jni.ExceptionCheck.?(c.env) == 0) return null;
        const thrown = c.jni.ExceptionOccurred.?(c.env);
        c.jni.ExceptionClear.?(c.env);
        defer deleteLocal(c, thrown);
        const security = c.jni.FindClass.?(c.env, "java/lang/SecurityException");
        if (clear(c) or security == null) return .failed;
        defer deleteLocal(c, security);
        return if (thrown != null and c.jni.IsInstanceOf.?(c.env, thrown, security) != 0) .denied else .failed;
    }

    fn globalClass(c: Context, name: [*:0]const u8) ndk.jclass {
        const local = c.jni.FindClass.?(c.env, name);
        if (clear(c) or local == null) return null;
        defer deleteLocal(c, local);
        return @ptrCast(c.jni.NewGlobalRef.?(c.env, local));
    }

    /// The application context as a global ref (not the Activity: a process-lifetime reference would pin it across a
    /// relaunch). Null while there is no activity yet, which is transient.
    fn appContext(c: Context) ndk.jobject {
        if (app != null) return app;
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer deleteLocal(c, activity);
        const class = c.jni.GetObjectClass.?(c.env, activity) orelse return null;
        defer deleteLocal(c, class);
        const get = c.jni.GetMethodID.?(c.env, class, "getApplicationContext", "()Landroid/content/Context;");
        if (clear(c) or get == null) return null;
        const local = c.jni.CallObjectMethodA.?(c.env, activity, get, null);
        if (clear(c) or local == null) return null;
        defer deleteLocal(c, local);
        app = c.jni.NewGlobalRef.?(c.env, local);
        return app;
    }

    fn methodId(c: Context, object: ndk.jobject, name: [*:0]const u8, sig: [*:0]const u8) ndk.jmethodID {
        const class = c.jni.GetObjectClass.?(c.env, object) orelse return null;
        defer deleteLocal(c, class);
        const id = c.jni.GetMethodID.?(c.env, class, name, sig);
        return if (clear(c)) null else id;
    }

    /// A local ref to `context.getSystemService(name)`: null when the system gives none, `error.Jni` when the call itself failed.
    fn systemService(c: Context, context_object: ndk.jobject, name: [*:0]const u8) error{Jni}!ndk.jobject {
        const get = methodId(c, context_object, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;") orelse return error.Jni;
        const text = c.jni.NewStringUTF.?(c.env, name) orelse {
            _ = clear(c);
            return error.Jni;
        };
        defer deleteLocal(c, text);
        const args = [_]ndk.jvalue{.{ .l = text }};
        const service = c.jni.CallObjectMethodA.?(c.env, context_object, get, &args);
        if (clear(c)) return error.Jni;
        return service;
    }

    /// `error.Jni` when the check itself failed, which is transient and not a verdict on the permission.
    fn permissionGranted(c: Context, context_object: ndk.jobject) error{Jni}!bool {
        const check = methodId(c, context_object, "checkSelfPermission", "(Ljava/lang/String;)I") orelse return error.Jni;
        const name = c.jni.NewStringUTF.?(c.env, "android.permission.VIBRATE") orelse {
            _ = clear(c);
            return error.Jni;
        };
        defer deleteLocal(c, name);
        const args = [_]ndk.jvalue{.{ .l = name }};
        const granted = c.jni.CallIntMethodA.?(c.env, context_object, check, &args);
        if (clear(c)) return error.Jni;
        return granted == 0;
    }

    /// Finds the vibrator and the factory methods once. Null: ready. A permanent verdict is remembered; a transient
    /// problem (no activity yet) is `.failed` and retried by the next request.
    fn ensure(c: Context) ?haptics.Result {
        if (verdict) |v| return v;
        if (vibrator != null) return null;
        const context_object = appContext(c) orelse return .failed;
        if (!(permissionGranted(c, context_object) catch return .failed)) {
            verdict = .denied;
            return verdict;
        }
        var service: ndk.jobject = null;
        if (sdl.SDL_GetAndroidSDKVersion() >= 31) {
            const manager = systemService(c, context_object, "vibrator_manager") catch null;
            if (manager != null) {
                defer deleteLocal(c, manager);
                const get = methodId(c, manager, "getDefaultVibrator", "()Landroid/os/Vibrator;");
                if (get != null) {
                    service = c.jni.CallObjectMethodA.?(c.env, manager, get, null);
                    if (clear(c)) service = null;
                }
            }
        }
        if (service == null) service = systemService(c, context_object, "vibrator") catch return .failed;
        if (service == null) {
            verdict = .no_vibrator;
            return verdict;
        }
        defer deleteLocal(c, service);
        const has = methodId(c, service, "hasVibrator", "()Z") orelse return .failed;
        const has_value = c.jni.CallBooleanMethodA.?(c.env, service, has, null) != 0;
        if (clear(c)) return .failed;
        if (!has_value) {
            verdict = .no_vibrator;
            return verdict;
        }
        const amplitude = methodId(c, service, "hasAmplitudeControl", "()Z");
        has_amplitude = if (amplitude) |id| c.jni.CallBooleanMethodA.?(c.env, service, id, null) != 0 else false;
        _ = clear(c);
        const class = globalClass(c, "android/os/VibrationEffect") orelse return .failed;
        const create = c.jni.GetStaticMethodID.?(c.env, class, "createPredefined", "(I)Landroid/os/VibrationEffect;");
        const shot = c.jni.GetStaticMethodID.?(c.env, class, "createOneShot", "(JI)Landroid/os/VibrationEffect;");
        const vibrate = methodId(c, service, "vibrate", "(Landroid/os/VibrationEffect;)V");
        const cancel = methodId(c, service, "cancel", "()V");
        if (clear(c) or create == null or shot == null or vibrate == null or cancel == null) {
            c.jni.DeleteGlobalRef.?(c.env, class);
            return .failed;
        }
        effect_class = class;
        predefined_id = create;
        one_shot_id = shot;
        vibrate_id = vibrate;
        cancel_id = cancel;
        vibrator = c.jni.NewGlobalRef.?(c.env, service);
        return if (vibrator == null) .failed else null;
    }

    fn perform(request: haptics.Request) haptics.Result {
        // Nothing was ever played, so there is nothing to cancel: no lookups, no verdict, no warning.
        if (request == .cancel and vibrator == null) return .ok;
        const c = context() orelse return .failed;
        defer _ = clear(c);
        if (ensure(c)) |bad| return bad;
        if (request == .cancel) {
            c.jni.CallVoidMethodA.?(c.env, vibrator, cancel_id, null);
            return failure(c) orelse .ok;
        }
        const wave = switch (request) {
            .effect => |e| blk: {
                const args = [_]ndk.jvalue{.{ .i = predefined(e) }};
                break :blk c.jni.CallStaticObjectMethodA.?(c.env, effect_class, predefined_id, &args);
            },
            .one_shot => |o| blk: {
                const amplitude: i32 = if (has_amplitude and o.amplitude != 0) o.amplitude else default_amplitude;
                const args = [_]ndk.jvalue{ .{ .j = o.ms }, .{ .i = amplitude } };
                break :blk c.jni.CallStaticObjectMethodA.?(c.env, effect_class, one_shot_id, &args);
            },
            .cancel => unreachable,
        };
        if (failure(c)) |bad| return remember(bad);
        if (wave == null) return .failed;
        defer deleteLocal(c, wave);
        const args = [_]ndk.jvalue{.{ .l = wave }};
        c.jni.CallVoidMethodA.?(c.env, vibrator, vibrate_id, &args);
        return if (failure(c)) |bad| remember(bad) else .ok;
    }

    /// A `SecurityException` means the permission is gone for good.
    fn remember(result: haptics.Result) haptics.Result {
        if (result == .denied) verdict = .denied;
        return result;
    }

    fn release() void {
        if (context()) |c| {
            if (vibrator != null) c.jni.DeleteGlobalRef.?(c.env, vibrator);
            if (effect_class != null) c.jni.DeleteGlobalRef.?(c.env, effect_class);
            if (app != null) c.jni.DeleteGlobalRef.?(c.env, app);
        }
        app = null;
        vibrator = null;
        effect_class = null;
        verdict = null;
        has_amplitude = false;
    }
};
