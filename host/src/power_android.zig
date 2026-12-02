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

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;
    const Context = struct { env: Env, jni: Table };

    // Sampler thread only, so no synchronisation. A missing method or service is permanent: it is remembered so the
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
        // Another caller's pending exception is not ours to call over or clear.
        if (jni.ExceptionCheck.?(env) != 0) return null;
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
        const class = c.jni.GetObjectClass.?(c.env, activity) orelse return null;
        defer deleteLocal(c, class);
        const get = c.jni.GetMethodID.?(c.env, class, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;") orelse {
            _ = clear(c);
            service_missing = true;
            return null;
        };
        const name = c.jni.NewStringUTF.?(c.env, "power") orelse {
            _ = clear(c);
            return null;
        };
        defer deleteLocal(c, name);
        const args = [_]ndk.jvalue{.{ .l = name }};
        const local = c.jni.CallObjectMethodA.?(c.env, activity, get, &args);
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
        const object = powerService(c) orelse return null;
        if (status_id == null) {
            status_id = methodId(c, object, "getCurrentThermalStatus", "()I");
            if (status_id == null) {
                status_missing = true;
                return null;
            }
        }
        const value = c.jni.CallIntMethodA.?(c.env, object, status_id, null);
        if (clear(c)) return null;
        return value;
    }

    fn headroom(forecast_s: u8) ?f32 {
        if (headroom_missing) return null;
        const c = context() orelse return null;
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
        if (clear(c)) return null;
        return value;
    }
};
