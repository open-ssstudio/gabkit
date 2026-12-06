//! The newest `ApplicationExitInfo` of this app (API 30 and newer), over raw JNI like power_android.zig:
//! `ActivityManager.getHistoricalProcessExitReasons(null, 0, 1)`, then `getReason`, `getStatus`, `getImportance`,
//! `getTimestamp` and `getDescription`. One binder call at start, on the main thread, before the first frame. The trace
//! stream (`getTraceInputStream`) is never read: it can hold more than GabKit may keep. Elsewhere nothing Android is compiled.
const std = @import("std");
const builtin = @import("builtin");
const exit_info = @import("exit_info.zig");

pub const supported = builtin.abi.isAndroid();

/// The newest exit, or null on an older device, a first run, or a failed call.
pub fn newest() ?exit_info.Exit {
    if (!supported) return null;
    return Impl.newest();
}

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;
    const J = struct {
        env: Env,
        jni: Table,

        /// True when a call threw: the exception is cleared, so one failed call never poisons the next.
        fn threw(j: J) bool {
            if (j.jni.ExceptionCheck.?(j.env) == 0) return false;
            j.jni.ExceptionClear.?(j.env);
            return true;
        }

        fn drop(j: J, ref: ndk.jobject) void {
            if (ref != null) j.jni.DeleteLocalRef.?(j.env, ref);
        }

        fn method(j: J, target: ndk.jobject, name: [*:0]const u8, sig: [*:0]const u8) ndk.jmethodID {
            const class = j.jni.GetObjectClass.?(j.env, target) orelse return null;
            defer j.drop(class);
            const id = j.jni.GetMethodID.?(j.env, class, name, sig);
            return if (j.threw()) null else id;
        }

        fn obj(j: J, from: ndk.jobject, name: [*:0]const u8, sig: [*:0]const u8, args: ?[*]const ndk.jvalue) ndk.jobject {
            const id = j.method(from, name, sig) orelse return null;
            const result = j.jni.CallObjectMethodA.?(j.env, from, id, args);
            return if (j.threw()) null else result;
        }

        fn int(j: J, from: ndk.jobject, name: [*:0]const u8) ?i32 {
            const id = j.method(from, name, "()I") orelse return null;
            const result = j.jni.CallIntMethodA.?(j.env, from, id, null);
            return if (j.threw()) null else result;
        }
    };

    fn newest() ?exit_info.Exit {
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const j: J = .{ .env = env, .jni = env.* };
        _ = j.threw();
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer j.drop(activity);
        const name = j.jni.NewStringUTF.?(env, "activity") orelse return null;
        defer j.drop(name);
        const service = j.obj(activity, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", &[_]ndk.jvalue{.{ .l = name }});
        if (service == null) return null;
        defer j.drop(service);
        // A null package is this app, pid 0 any process, and the newest comes first.
        const args = [_]ndk.jvalue{ .{ .l = null }, .{ .i = 0 }, .{ .i = 1 } };
        const list = j.obj(service, "getHistoricalProcessExitReasons", "(Ljava/lang/String;II)Ljava/util/List;", &args);
        if (list == null) return null;
        defer j.drop(list);
        if ((j.int(list, "size") orelse 0) < 1) return null;
        const first = j.obj(list, "get", "(I)Ljava/lang/Object;", &[_]ndk.jvalue{.{ .i = 0 }});
        if (first == null) return null;
        defer j.drop(first);
        var out: exit_info.Exit = .{ .reason = j.int(first, "getReason") orelse return null, .status = j.int(first, "getStatus") orelse 0, .importance = j.int(first, "getImportance") orelse 0, .timestamp_ms = 0 };
        if (j.method(first, "getTimestamp", "()J")) |id| {
            const at = j.jni.CallLongMethodA.?(env, first, id, null);
            if (!j.threw()) out.timestamp_ms = at;
        }
        const text = j.obj(first, "getDescription", "()Ljava/lang/String;", null);
        if (text != null) {
            defer j.drop(text);
            if (j.jni.GetStringUTFChars.?(env, text, null)) |chars| {
                defer j.jni.ReleaseStringUTFChars.?(env, text, chars);
                out.setDescription(std.mem.span(chars));
            }
        }
        return out;
    }
};
