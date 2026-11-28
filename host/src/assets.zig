const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const profiler = @import("profile_timeline.zig");

pub const Error = error{ InvalidPath, NotFound, TooLarge, Io };
// In Zig 0.17.1, Threaded's blocking openFile, length, readPositionalAll and close
// (including openFile's stat and path handling) use per-call state and thread-local
// cancellation on desktop. They do not use the instance's async/concurrent scheduler.
comptime {
    if (builtin.zig_version.order(.{ .major = 0, .minor = 17, .patch = 1 }) != .eq or builtin.zig_version.build != null)
        @compileError("host.assets requires Zig 0.17.1: re-audit these ops on upgrade");
}
const io = std.Io.Threaded.global_single_threaded.io();
const android = builtin.abi.isAndroid();
var directory: ?std.Io.Dir = null;

/// Initialize on the app thread before loading assets. Desktop roots may be absolute.
/// An Android root is a relative directory inside the APK's assets.
/// Publish initialization to reader threads and finish all reads before deinit.
pub fn init(root: []const u8) Error!void {
    if (android) return Apk.init(root);
    if (directory != null) return error.Io;
    if (std.mem.indexOfScalar(u8, root, 0) != null) return error.InvalidPath;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (std.fs.path.isAbsolute(root)) root else blk: {
        const base = sdl.SDL_GetBasePath() orelse return error.Io;
        break :blk std.fmt.bufPrint(&buf, "{s}{s}", .{ std.mem.span(base), root }) catch return error.TooLarge;
    };
    directory = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| return mapOpenError(err);
}

pub fn deinit() void {
    if (android) return Apk.deinit();
    if (directory) |dir| dir.close(io);
    directory = null;
}

pub fn read(a: std.mem.Allocator, rel_path: []const u8) (Error || std.mem.Allocator.Error)![]u8 {
    const zone = profiler.zone("host.assets.read");
    defer zone.end();
    const source = try open(rel_path);
    defer source.close();
    const bytes = try a.alloc(u8, try source.length());
    errdefer a.free(bytes);
    try source.readExact(bytes);
    return bytes;
}

pub fn readInto(rel_path: []const u8, buf: []u8) Error!usize {
    const source = try open(rel_path);
    defer source.close();
    const len = try source.length();
    if (len > buf.len) return error.TooLarge;
    try source.readExact(buf[0..len]);
    return len;
}

pub fn size(rel_path: []const u8) Error!usize {
    const source = try open(rel_path);
    defer source.close();
    return source.length();
}

pub fn exists(rel_path: []const u8) bool {
    _ = size(rel_path) catch return false;
    return true;
}

fn validate(path: []const u8) Error!void {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfAny(u8, path, "\\:\x00") != null) return error.InvalidPath;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.InvalidPath;
    }
}

fn mapOpenError(err: anyerror) Error {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => error.NotFound,
        error.NameTooLong => error.TooLarge,
        else => error.Io,
    };
}

const Source = if (android) Apk.Asset else Desktop;

fn open(rel_path: []const u8) Error!Source {
    try validate(rel_path);
    if (android) return Apk.open(rel_path);
    const dir = directory orelse return error.Io;
    return .{ .file = dir.openFile(io, rel_path, .{
        .allow_directory = false,
        .resolve_beneath = true,
    }) catch |err| return mapOpenError(err) };
}

const Desktop = struct {
    file: std.Io.File,

    fn close(source: Desktop) void {
        source.file.close(io);
    }

    fn length(source: Desktop) Error!usize {
        const len = source.file.length(io) catch return error.Io;
        return std.math.cast(usize, len) orelse error.TooLarge;
    }

    fn readExact(source: Desktop, bytes: []u8) Error!void {
        const n = source.file.readPositionalAll(io, bytes, 0) catch return error.Io;
        if (n != bytes.len) return error.Io;
        var extra: [1]u8 = undefined;
        if ((source.file.readPositionalAll(io, &extra, n) catch return error.Io) != 0) return error.TooLarge;
    }
};

const Apk = struct {
    const ndk = @import("asset_ndk");
    var manager: ?*ndk.AAssetManager = null;
    var java_manager: ndk.jobject = null;
    var prefix: [std.fs.max_path_bytes]u8 = undefined;
    var prefix_len: usize = 0;

    fn init(root: []const u8) Error!void {
        if (manager != null) return error.Io;
        if (root.len != 0) try validate(root);
        if (root.len >= prefix.len) return error.TooLarge;
        const env: *ndk.JNIEnv = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return error.Io));
        const jni: *const ndk.struct_JNINativeInterface = env.*;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return error.Io);
        defer jni.DeleteLocalRef.?(env, activity);
        const class = jni.GetObjectClass.?(env, activity) orelse return error.Io;
        defer jni.DeleteLocalRef.?(env, class);
        const method = jni.GetMethodID.?(env, class, "getAssets", "()Landroid/content/res/AssetManager;") orelse return error.Io;
        const local = jni.CallObjectMethodA.?(env, activity, method, null) orelse return error.Io;
        defer jni.DeleteLocalRef.?(env, local);
        const global = jni.NewGlobalRef.?(env, local) orelse return error.Io;
        errdefer jni.DeleteGlobalRef.?(env, global);
        manager = ndk.AAssetManager_fromJava(env, global) orelse return error.Io;
        java_manager = global;
        @memcpy(prefix[0..root.len], root);
        prefix_len = root.len;
    }

    fn deinit() void {
        if (java_manager) |ref| {
            if (sdl.SDL_GetAndroidJNIEnv()) |raw| {
                const env: *ndk.JNIEnv = @ptrCast(@alignCast(raw));
                env.*.*.DeleteGlobalRef.?(env, ref);
            }
        }
        java_manager = null;
        manager = null;
        prefix_len = 0;
    }

    fn open(path: []const u8) Error!Asset {
        const assets = manager orelse return error.Io;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}{s}{s}", .{
            prefix[0..prefix_len], if (prefix_len == 0) "" else "/", path,
        }, 0) catch return error.TooLarge;
        // The manager can be shared across threads. Each call owns its AAsset.
        return .{ .asset = ndk.AAssetManager_open(assets, name.ptr, ndk.AASSET_MODE_STREAMING) orelse return error.NotFound };
    }

    const Asset = struct {
        asset: *ndk.AAsset,

        fn close(source: Asset) void {
            ndk.AAsset_close(source.asset);
        }

        fn length(source: Asset) Error!usize {
            const len = ndk.AAsset_getLength64(source.asset);
            if (len < 0) return error.Io;
            return std.math.cast(usize, len) orelse error.TooLarge;
        }

        fn readExact(source: Asset, bytes: []u8) Error!void {
            var offset: usize = 0;
            while (offset < bytes.len) {
                const n = ndk.AAsset_read(source.asset, bytes[offset..].ptr, @min(bytes.len - offset, 1 << 30));
                if (n <= 0) return error.Io;
                offset += @intCast(n);
            }
        }
    };
};
