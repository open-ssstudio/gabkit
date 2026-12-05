//! The Android side of host.firebase: the `GkFirebase` glue (host/android/glue/firebase) for analytics records,
//! consent and non-fatals, and Crashlytics' native API for keys, logs and the crash forward.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const sdl = @import("sdl");
const gk = @import("gk_analytics");
const jni = @import("jni.zig");
const methods = @import("glue_methods.zig");
const crash = @import("crash.zig");
const firebase = @import("firebase.zig");
const watchdog = @import("watchdog.zig");
const hostlog = @import("log.zig");

const log = hostlog.scoped(.gk_firebase);

pub fn send(batch: []const u8) void {
    jni.callVoid(methods.firebase.send, .{jni.Bytes{ .data = batch }}) catch |e| logOnce(e);
}

var logged_failure = false;
fn logOnce(e: jni.Error) void {
    if (logged_failure) return;
    logged_failure = true;
    log.warn("GkFirebase call failed: {s}", .{hostlog.errorText(e)});
}

pub fn nowMs() u64 {
    return sdl.SDL_GetTicks();
}

/// Crashlytics' native API, the functions behind Firebase's `crashlytics.h`, looked up in libcrashlytics.so. Each call
/// attaches the thread to the JVM and calls into Java. The context is null until the library's JNI_OnLoad ran, so the
/// lookup is retried (`firebase.NativeInit`); until then every call is a no-op.
const Native = struct {
    const Ctx = ?*anyopaque;
    var init: firebase.NativeInit = .{};
    var ctx: Ctx = null;
    var initialize_fn: *const fn () callconv(.c) Ctx = undefined;
    var set_fn: *const fn (Ctx, [*:0]const u8, [*:0]const u8) callconv(.c) void = undefined;
    var log_fn: *const fn (Ctx, [*:0]const u8) callconv(.c) void = undefined;
    var user_fn: *const fn (Ctx, [*:0]const u8) callconv(.c) void = undefined;

    const Lib = struct {
        pub fn open(_: Lib) bool {
            const lib = std.c.dlopen("libcrashlytics.so", .{ .LAZY = true }) orelse {
                log.warn("libcrashlytics.so not found: Crashlytics keys and logs are off", .{});
                return false;
            };
            const init_ptr = std.c.dlsym(lib, "external_api_initialize");
            const set_ptr = std.c.dlsym(lib, "external_api_set");
            const log_ptr = std.c.dlsym(lib, "external_api_log");
            const user_ptr = std.c.dlsym(lib, "external_api_set_user_id");
            if (init_ptr == null or set_ptr == null or log_ptr == null or user_ptr == null) {
                log.warn("libcrashlytics.so lacks the external_api symbols: Crashlytics keys and logs are off", .{});
                return false;
            }
            initialize_fn = @ptrCast(@alignCast(init_ptr.?));
            set_fn = @ptrCast(@alignCast(set_ptr.?));
            log_fn = @ptrCast(@alignCast(log_ptr.?));
            user_fn = @ptrCast(@alignCast(user_ptr.?));
            return true;
        }
        pub fn initialize(_: Lib) bool {
            ctx = initialize_fn();
            return ctx != null;
        }
    };

    /// One attempt; on the one that succeeds, the keys set before it are written.
    fn poll() void {
        if (init.poll(Lib{})) applyPending();
        if (init.state == .gave_up and !warned_gave_up) {
            warned_gave_up = true;
            log.warn("Crashlytics native API still not initialized after {d} tries: keys and logs are off", .{firebase.NativeInit.max_tries});
        }
    }
    var warned_gave_up = false;
};

/// NUL-terminated copies for the native API. One buffer for the game thread, one for the crash forward, which can run
/// on any thread while the game thread is inside a call.
var game_buf: [2048]u8 = undefined;
var crash_buf: [2048]u8 = undefined;

/// A NUL-terminated copy that JNI's NewStringUTF accepts (whole characters, no 4-byte sequences).
fn z(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = gk.limits.jniText(buf[0 .. buf.len - 1], s).len;
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

/// Two NUL-terminated strings in one buffer: the key (short) and the value cut to 1 KB.
fn pair(buf: []u8, key: []const u8, value: []const u8) struct { [*:0]const u8, [*:0]const u8 } {
    const k = z(buf[0..128], key);
    const v = z(buf[128..][0..1025], value);
    return .{ k, v };
}

/// `Config.app_version`, kept for the start keys, which are set once the native API is ready.
var app_version_key: []const u8 = "";

/// A game key: through the native API once it is ready, before that through the Java SDK (`GkFirebase.setKey`), so
/// a key set early (`gk_scene` on the first screen) is not lost.
pub fn setKey(key: []const u8, value: []const u8) void {
    if (!Native.init.ready()) return javaPair(methods.firebase.set_key, key, value);
    const kv = pair(&game_buf, key, value);
    Native.set_fn(Native.ctx, kv[0], kv[1]);
}

pub fn setUserId(id: []const u8) void {
    if (!Native.init.ready()) return javaPair(methods.firebase.set_user_id, id, "");
    Native.user_fn(Native.ctx, z(&game_buf, id));
}

/// `first U+001F second` (each cut on a UTF-8 boundary) to a `GkFirebase` method taking one record.
fn javaPair(comptime method: methods.Method, first: []const u8, second: []const u8) void {
    var buf: [1200]u8 = undefined;
    const n = utf8Prefix(first, 128).len;
    @memcpy(buf[0..n], first[0..n]);
    buf[n] = 0x1f;
    const m = utf8Prefix(second, 1024).len;
    @memcpy(buf[n + 1 ..][0..m], second[0..m]);
    jni.callVoid(method, .{jni.Bytes{ .data = buf[0 .. n + 1 + m] }}) catch |e| logOnce(e);
}

pub fn start(app_version: []const u8) void {
    // The gk_channel user property, set on the Java worker (again each time Analytics collection turns on).
    jni.callVoid(methods.firebase.start, .{jni.Bytes{ .data = host_options.firebase_channel }}) catch |e| logOnce(e);
    app_version_key = app_version;
    // An analytics-only build never looks for libcrashlytics.so.
    if (firebase.crashlytics_enabled) {
        Native.poll();
        // The freeze forward calls these from the watchdog thread; jni's method cache is filled only here.
        jni.warm(methods.firebase.record_freeze) catch |e| logOnce(e);
        jni.warm(methods.firebase.freeze_ended) catch |e| logOnce(e);
    }
}

fn applyPending() void {
    setKey("gk_build_id", crash.buildId());
    setKey("gk_version", host_options.gabkit_version);
    setKey("gk_app_version", app_version_key);
    setKey("gk_abi", switch (builtin.cpu.arch) {
        .aarch64 => "arm64-v8a",
        .x86_64 => "x86_64",
        else => @tagName(builtin.cpu.arch),
    });
}

var keys_at: ?u64 = null;
var last_ticks: u64 = std.math.maxInt(u64);

pub fn updateKeys(ticks: u64, now_ms: u64, force: bool) void {
    if (!force) if (keys_at) |at| if (now_ms -% at < 5 * std.time.ms_per_s) return;
    keys_at = now_ms;
    if (!Native.init.ready()) Native.poll();
    if (!Native.init.ready() or ticks == last_ticks) return;
    last_ticks = ticks;
    var tmp: [24]u8 = undefined;
    setKey("gk_tick", std.fmt.bufPrint(&tmp, "{d}", .{ticks}) catch unreachable);
}

/// At most `max` bytes of `s`, never ending inside a UTF-8 sequence.
fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

/// `name U+001F message` to `GkFirebase.recordError`, which records the non-fatal on its worker.
fn javaRecordError(name: []const u8, message: []const u8) void {
    javaPair(methods.firebase.record_error, name, message);
}

/// `firebase.recordErrorWith`'s calls on the game thread.
pub const api = struct {
    pub fn ready() bool {
        return Native.init.ready();
    }
    pub fn setKey(key: []const u8, value: []const u8) void {
        const kv = pair(&game_buf, key, value);
        Native.set_fn(Native.ctx, kv[0], kv[1]);
    }
    pub fn log(line: []const u8) void {
        Native.log_fn(Native.ctx, z(&game_buf, line));
    }
    pub fn recordError(name: []const u8, message: []const u8) void {
        javaRecordError(name, message);
    }
    pub fn wait(ms: u32) void {
        sdl.SDL_Delay(ms);
    }
};

/// The same calls for the crash forward, which can run on any thread: its own buffer.
const crash_api = struct {
    pub fn ready() bool {
        return Native.init.ready();
    }
    pub fn setKey(key: []const u8, value: []const u8) void {
        const kv = pair(&crash_buf, key, value);
        Native.set_fn(Native.ctx, kv[0], kv[1]);
    }
    pub fn log(line: []const u8) void {
        Native.log_fn(Native.ctx, z(&crash_buf, line));
    }
    pub fn recordError(name: []const u8, message: []const u8) void {
        javaRecordError(name, message);
    }
    pub fn wait(ms: u32) void {
        sdl.SDL_Delay(ms);
    }
};

/// The same calls for the freeze forward, on the watchdog thread: its own buffers.
var freeze_buf: [2048]u8 = undefined;
var freeze_record: [3072]u8 = undefined;
const freeze_api = struct {
    pub fn ready() bool {
        return Native.init.ready();
    }
    pub fn log(line: []const u8) void {
        Native.log_fn(Native.ctx, z(&freeze_buf, line));
    }
    /// `message U+001F frame U+001F frame...` to `GkFirebase.recordFreeze`.
    pub fn recordFreeze(message: []const u8, frames: []const u8) void {
        const m = utf8Prefix(message, 512);
        @memcpy(freeze_record[0..m.len], m);
        freeze_record[m.len] = 0x1f;
        const f = frames[0..@min(frames.len, freeze_record.len - m.len - 1)];
        @memcpy(freeze_record[m.len + 1 ..][0..f.len], f);
        jni.callVoid(methods.firebase.record_freeze, .{jni.Bytes{ .data = freeze_record[0 .. m.len + 1 + f.len] }}) catch |e|
            log_freeze.warn("GkFirebase.recordFreeze failed: {s}", .{hostlog.errorText(e)});
    }
    pub fn freezeEnded(stalled_ms: u64) void {
        jni.callVoid(methods.firebase.freeze_ended, .{@as(i32, @intCast(@min(stalled_ms, std.math.maxInt(i32))))}) catch |e|
            log_freeze.warn("GkFirebase.freezeEnded failed: {s}", .{hostlog.errorText(e)});
    }
};
const log_freeze = hostlog.scoped(.gk_watchdog);

/// `watchdog.forward`, on the watchdog thread.
pub fn forwardFreeze(event: watchdog.Event) void {
    // Attaches this thread through SDL (kept for the thread's life, detached when it ends) before Crashlytics' native
    // calls, so they always find it attached.
    _ = sdl.SDL_GetAndroidJNIEnv();
    var ring: crash.Ring = .{};
    firebase.recordFreezeWith(freeze_api, event, if (event == .freeze) ring.take() else &.{});
}

pub fn testCrash(kind: firebase.TestCrash) void {
    jni.callVoid(methods.firebase.test_crash, .{@as(i32, @intFromEnum(kind))}) catch |e| logOnce(e);
}

/// `crash.forward`: never in a signal handler (crash.zig), so the native API and JNI are allowed.
pub fn forwardCrash(kind: []const u8, message: []const u8, lines: []const []const u8) void {
    firebase.forwardWith(crash_api, kind, message, lines);
}
