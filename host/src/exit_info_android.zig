//! The newest `ApplicationExitInfo` of this app's main process since the last launch (API 30 and newer), over raw JNI like
//! power_android.zig: `ActivityManager.getHistoricalProcessExitReasons(null, 0, 8)`, then per record `getProcessName`, `getTimestamp`,
//! `getReason`, `getStatus`, `getImportance` and `getDescription`. One binder call at start, on the main thread, before the first frame.
//! The timestamp of the last exit reported is kept in a small file in the app's internal storage, so a launch reports an exit once.
//! The trace stream (`getTraceInputStream`) is never read: it can hold more than GabKit may keep. Elsewhere nothing Android is compiled.
const std = @import("std");
const builtin = @import("builtin");
const exit_info = @import("exit_info.zig");

/// Whether this build can read exit records: true on Android, false everywhere else.
pub const supported = builtin.abi.isAndroid();

/// The newest main-process exit recorded after the one reported last time, or null on an older device, when there is none, or on a failed call.
/// The timestamp is remembered when it is returned.
pub fn newest() ?exit_info.Exit {
    if (!supported) return null;
    return Impl.newest();
}

const Impl = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    extern "c" fn android_get_device_api_level() c_int;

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
            const class = j.jni.GetObjectClass.?(j.env, target) orelse {
                _ = j.threw();
                return null;
            };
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

        /// The text of a `String` copied into `buf` (cut when it does not fit); null when it is null or the read failed.
        fn text(j: J, string: ndk.jobject, buf: []u8) ?[]const u8 {
            if (string == null) return null;
            const chars = j.jni.GetStringUTFChars.?(j.env, string, null) orelse {
                _ = j.threw();
                return null;
            };
            defer j.jni.ReleaseStringUTFChars.?(j.env, string, chars);
            const s = std.mem.span(chars);
            const n = @min(s.len, buf.len);
            @memcpy(buf[0..n], s[0..n]);
            return buf[0..n];
        }
    };

    fn seenPath(buf: []u8) ?[:0]const u8 {
        const dir = sdl.SDL_GetAndroidInternalStoragePath() orelse return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/gk_exit_seen", .{std.mem.span(dir)}, 0) catch null;
    }

    fn loadSeen() i64 {
        var buf: [512]u8 = undefined;
        const path = seenPath(&buf) orelse return 0;
        var size: usize = 0;
        const data = sdl.SDL_LoadFile(path.ptr, &size) orelse return 0;
        defer sdl.SDL_free(data);
        if (size != @sizeOf(i64)) return 0;
        return std.mem.readInt(i64, @as([*]const u8, @ptrCast(data))[0..8], .little);
    }

    fn saveSeen(at: i64) void {
        var buf: [512]u8 = undefined;
        const path = seenPath(&buf) orelse return;
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(i64, &bytes, at, .little);
        _ = sdl.SDL_SaveFile(path.ptr, &bytes, bytes.len);
    }

    fn newest() ?exit_info.Exit {
        if (android_get_device_api_level() < 30) return null;
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const j: J = .{ .env = env, .jni = env.* };
        _ = j.threw();
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
        defer j.drop(activity);
        var package_buf: [192]u8 = undefined;
        const package = blk: {
            const string = j.obj(activity, "getPackageName", "()Ljava/lang/String;", null);
            defer j.drop(string);
            break :blk j.text(string, &package_buf) orelse return null;
        };
        const name = j.jni.NewStringUTF.?(env, "activity") orelse {
            _ = j.threw();
            return null;
        };
        defer j.drop(name);
        const service = j.obj(activity, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", &[_]ndk.jvalue{.{ .l = name }});
        if (service == null) return null;
        defer j.drop(service);
        // A null package is this app, pid 0 any process, the newest first; eight cover the helper processes that can end between two launches.
        const args = [_]ndk.jvalue{ .{ .l = null }, .{ .i = 0 }, .{ .i = 8 } };
        const list = j.obj(service, "getHistoricalProcessExitReasons", "(Ljava/lang/String;II)Ljava/util/List;", &args);
        if (list == null) return null;
        defer j.drop(list);
        const seen = loadSeen();
        const count = j.int(list, "size") orelse return null;
        var i: i32 = 0;
        while (i < count) : (i += 1) {
            const item = j.obj(list, "get", "(I)Ljava/lang/Object;", &[_]ndk.jvalue{.{ .i = i }});
            if (item == null) return null;
            defer j.drop(item);
            var process_buf: [192]u8 = undefined;
            const process = blk: {
                const string = j.obj(item, "getProcessName", "()Ljava/lang/String;", null);
                defer j.drop(string);
                break :blk j.text(string, &process_buf) orelse continue;
            };
            if (!std.mem.eql(u8, process, package)) continue;
            const id = j.method(item, "getTimestamp", "()J") orelse return null;
            const at = j.jni.CallLongMethodA.?(env, item, id, null);
            if (j.threw()) return null;
            // Newest first: this one and every later one were already reported.
            if (at <= seen) return null;
            var out: exit_info.Exit = .{ .reason = j.int(item, "getReason") orelse return null, .status = j.int(item, "getStatus") orelse 0, .importance = j.int(item, "getImportance") orelse 0, .timestamp_ms = at };
            const string = j.obj(item, "getDescription", "()Ljava/lang/String;", null);
            defer j.drop(string);
            var description_buf: [exit_info.Exit.description_max]u8 = undefined;
            if (j.text(string, &description_buf)) |description| out.setDescription(description);
            saveSeen(at);
            return out;
        }
        return null;
    }
};
