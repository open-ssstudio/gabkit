//! Android thermal reads for `power.zig`: `PowerManager.getCurrentThermalStatus()` (API 29, the minimum) and
//! `getThermalHeadroom(forecast)` (API 30), over raw JNI like keyboard.zig. Binder calls: the sampler thread only,
//! never the frame thread. Elsewhere both functions return null and nothing Android is compiled.
const builtin = @import("builtin");

pub const supported = builtin.abi.isAndroid();

/// The platform thermal status (`PowerManager.THERMAL_STATUS_*`, 0 none to 6 shutdown); null when it cannot be read.
pub fn thermalStatus() ?i32 {
    if (!supported) return null;
    return Impl.thermalStatus();
}

/// The raw `getThermalHeadroom` value, NaN included (the platform answers NaN when it cannot estimate); null when the
/// method does not exist on this device (API 29), which is remembered.
pub fn headroom(forecast_s: u8) ?f32 {
    if (!supported) return null;
    return Impl.headroom(forecast_s);
}

/// Drops the cached service reference and the permanent-failure memory, once the sampler thread has stopped: a relaunch
/// in the same process must not keep an old object alive or inherit a failure.
pub fn release() void {
    if (supported) Impl.release();
}

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;
    const Context = struct { env: Env, jni: Table };

    // Sampler thread only (`release` after it is joined), so no synchronisation. A missing method or service is permanent: it is remembered so the
    // sampler does not repeat the lookup and the pending-exception clear every second.
    var service: ndk.jobject = null;
    var service_missing = false;
    var status_id: ndk.jmethodID = null;
    var status_missing = false;
    var headroom_id: ndk.jmethodID = null;
    var headroom_missing = false;

    fn context() ?Context {
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const jni: Table = env.*;
        // This thread is the sampler's alone, so a pending exception is a failed call of ours: clear it, or every later
        // call would be refused.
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

    /// The `PowerManager` as a global ref. No activity yet is transient; a service the system does not give is permanent.
    fn powerService(c: Context) ndk.jobject {
        if (service != null) return service;
        if (service_missing) return null;
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer deleteLocal(c, activity);
        // The application context, not the Activity: a process-lifetime reference to the Activity would pin it across a
        // relaunch.
        const activity_class = c.jni.GetObjectClass.?(c.env, activity) orelse return null;
        defer deleteLocal(c, activity_class);
        const get_app = c.jni.GetMethodID.?(c.env, activity_class, "getApplicationContext", "()Landroid/content/Context;");
        if (clear(c) or get_app == null) {
            service_missing = true;
            return null;
        }
        const app = c.jni.CallObjectMethodA.?(c.env, activity, get_app, null);
        if (clear(c) or app == null) return null;
        defer deleteLocal(c, app);
        const class = c.jni.GetObjectClass.?(c.env, app) orelse return null;
        defer deleteLocal(c, class);
        const get = c.jni.GetMethodID.?(c.env, class, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;");
        if (clear(c) or get == null) {
            service_missing = true;
            return null;
        }
        const name = c.jni.NewStringUTF.?(c.env, "power") orelse {
            _ = clear(c);
            return null;
        };
        defer deleteLocal(c, name);
        const args = [_]ndk.jvalue{.{ .l = name }};
        const local = c.jni.CallObjectMethodA.?(c.env, app, get, &args);
        if (clear(c) or local == null) {
            service_missing = true;
            return null;
        }
        defer deleteLocal(c, local);
        service = c.jni.NewGlobalRef.?(c.env, local) orelse return null;
        return service;
    }

    /// Null when the method does not exist.
    fn methodId(c: Context, object: ndk.jobject, name: [*:0]const u8, sig: [*:0]const u8) ndk.jmethodID {
        const class = c.jni.GetObjectClass.?(c.env, object) orelse return null;
        defer deleteLocal(c, class);
        const id = c.jni.GetMethodID.?(c.env, class, name, sig);
        if (clear(c)) return null;
        return id;
    }

    fn thermalStatus() ?i32 {
        if (status_missing) return null;
        const c = context() orelse return null;
        defer _ = clear(c);
        const object = powerService(c) orelse return null;
        if (status_id == null) {
            status_id = methodId(c, object, "getCurrentThermalStatus", "()I");
            if (status_id == null) {
                status_missing = true;
                return null;
            }
        }
        const value = c.jni.CallIntMethodA.?(c.env, object, status_id, null);
        return if (clear(c)) null else value;
    }

    fn headroom(forecast_s: u8) ?f32 {
        if (headroom_missing) return null;
        const c = context() orelse return null;
        defer _ = clear(c);
        const object = powerService(c) orelse return null;
        if (headroom_id == null) {
            headroom_id = methodId(c, object, "getThermalHeadroom", "(I)F");
            if (headroom_id == null) {
                headroom_missing = true;
                return null;
            }
        }
        const args = [_]ndk.jvalue{.{ .i = forecast_s }};
        const value = c.jni.CallFloatMethodA.?(c.env, object, headroom_id, &args);
        return if (clear(c)) null else value;
    }

    fn release() void {
        if (service != null) {
            if (context()) |c| c.jni.DeleteGlobalRef.?(c.env, service);
        }
        service = null;
        service_missing = false;
        status_missing = false;
        headroom_missing = false;
    }
};
