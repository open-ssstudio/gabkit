//! The Android side of host.firebase: the `GkFirebase` glue (host/android/glue/firebase) for analytics records,
//! consent and non-fatals, and Crashlytics' native API for keys, logs and the panic forward.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const sdl = @import("sdl");
const jni = @import("jni.zig");
const methods = @import("glue_methods.zig");
const crash = @import("crash.zig");
const TestCrash = @import("firebase.zig").TestCrash;

const log = std.log.scoped(.gk_firebase);

pub fn send(batch: []const u8) void {
    jni.callVoid(methods.firebase.send, .{jni.Bytes{ .data = batch }}) catch |e| logOnce(e);
}

var logged_failure = false;
fn logOnce(e: jni.Error) void {
    if (logged_failure) return;
    logged_failure = true;
    log.warn("GkFirebase call failed: {t}", .{e});
}

pub fn nowMs() u64 {
    return sdl.SDL_GetTicks();
}

/// Crashlytics' native API, the functions behind Firebase's `crashlytics.h`: looked up once in libcrashlytics.so. A
/// missing library or symbol makes every call a no-op (logged once).
const Native = struct {
    const Ctx = ?*anyopaque;
    var ready: bool = false;
    var tried: bool = false;
    var ctx: Ctx = null;
    var set_fn: *const fn (Ctx, [*:0]const u8, [*:0]const u8) callconv(.c) void = undefined;
    var log_fn: *const fn (Ctx, [*:0]const u8) callconv(.c) void = undefined;
    var user_fn: *const fn (Ctx, [*:0]const u8) callconv(.c) void = undefined;

    fn load() bool {
        if (tried) return ready;
        tried = true;
        const lib = std.c.dlopen("libcrashlytics.so", .{ .LAZY = true }) orelse {
            log.warn("libcrashlytics.so not found: Crashlytics keys are off", .{});
            return false;
        };
        const init_ptr = std.c.dlsym(lib, "external_api_initialize");
        const set_ptr = std.c.dlsym(lib, "external_api_set");
        const log_ptr = std.c.dlsym(lib, "external_api_log");
        const user_ptr = std.c.dlsym(lib, "external_api_set_user_id");
        if (init_ptr == null or set_ptr == null or log_ptr == null or user_ptr == null) {
            log.warn("libcrashlytics.so lacks the external_api symbols: Crashlytics keys are off", .{});
            return false;
        }
        const initialize: *const fn () callconv(.c) Ctx = @ptrCast(@alignCast(init_ptr.?));
        ctx = initialize() orelse {
            log.warn("Crashlytics native initialize failed: keys are off", .{});
            return false;
        };
        set_fn = @ptrCast(@alignCast(set_ptr.?));
        log_fn = @ptrCast(@alignCast(log_ptr.?));
        user_fn = @ptrCast(@alignCast(user_ptr.?));
        ready = true;
        return true;
    }
};

/// NUL-terminated copies for the native API. One buffer for the game thread, one for the crash forward, which can run
/// on any thread while the game thread is inside a call.
var game_buf: [2048]u8 = undefined;
var crash_buf: [2048]u8 = undefined;

fn z(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

/// Two NUL-terminated strings in one buffer: the key (short) and the value cut to 1 KB.
fn pair(buf: []u8, key: []const u8, value: []const u8) struct { [*:0]const u8, [*:0]const u8 } {
    const k = z(buf[0..128], key);
    const v = z(buf[128..][0..1025], value);
    return .{ k, v };
}

pub fn setKey(key: []const u8, value: []const u8) void {
    if (!Native.load()) return;
    const kv = pair(&game_buf, key, value);
    Native.set_fn(Native.ctx, kv[0], kv[1]);
}

pub fn setUserId(id: []const u8) void {
    if (!Native.load()) return;
    Native.user_fn(Native.ctx, z(&game_buf, id));
}

pub fn start(app_version: []const u8) void {
    // The gk_channel user property, set on the Java worker.
    jni.callVoid(methods.firebase.start, .{jni.Bytes{ .data = host_options.firebase_channel }}) catch |e| logOnce(e);
    if (!Native.load()) return;
    setKey("gk_build_id", crash.buildId());
    setKey("gk_version", host_options.gabkit_version);
    setKey("gk_app_version", app_version);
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
    if (ticks == last_ticks) return;
    last_ticks = ticks;
    var tmp: [24]u8 = undefined;
    setKey("gk_tick", std.fmt.bufPrint(&tmp, "{d}", .{ticks}) catch unreachable);
}

pub fn recordError(name: []const u8, message: []const u8) void {
    var buf: [1200]u8 = undefined;
    const n = @min(name.len, 100);
    @memcpy(buf[0..n], name[0..n]);
    buf[n] = 0x1f;
    const m = @min(message.len, buf.len - n - 1);
    @memcpy(buf[n + 1 ..][0..m], message[0..m]);
    jni.callVoid(methods.firebase.record_error, .{jni.Bytes{ .data = buf[0 .. n + 1 + m] }}) catch |e| logOnce(e);
}

pub fn testCrash(kind: TestCrash) void {
    jni.callVoid(methods.firebase.test_crash, .{@as(i32, @intFromEnum(kind))}) catch |e| logOnce(e);
}

/// `crash.forward`: the panic message as `gk_panic`, then one Crashlytics log per ring line. No JNI and no allocation,
/// so it runs on whatever thread panicked. Crashlytics writes keys and logs on its own worker, so the forward then
/// waits up to 200 ms for them to reach the disk before the abort.
pub fn forwardCrash(_: []const u8, message: []const u8, lines: []const []const u8) void {
    if (!Native.ready) return;
    const kv = pair(&crash_buf, "gk_panic", message);
    Native.set_fn(Native.ctx, kv[0], kv[1]);
    for (lines) |line| Native.log_fn(Native.ctx, z(&crash_buf, line));
    sdl.SDL_Delay(200);
}
