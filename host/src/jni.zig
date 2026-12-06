//! Calls into the GabKit Java glue (host/android/glue) from the SDL thread. Android only: import it under
//! `builtin.abi.isAndroid()`. The methods are the `Method` table in glue_methods.zig, checked against the dex by
//! scripts/android-glue-check.py, and each call's arguments are checked against the method's descriptor at compile
//! time. All glue methods are public static: no object state crosses JNI, and results come back through the glue's
//! queues (`poll`), never through native callbacks, so no Java thread ever enters Zig.
//!
//! Local references are released before returning, so a call is safe once per frame.

const std = @import("std");
const ndk = @import("asset_ndk");
const sdl = @import("sdl");
const methods = @import("glue_methods.zig");

pub const Method = methods.Method;

pub const Error = error{
    /// No JNI environment or activity yet (called off the SDL thread or before the activity exists).
    Unavailable,
    ClassNotFound,
    MethodNotFound,
    /// Java threw; the exception was logged and cleared.
    CallFailed,
    OutOfMemory,
    /// `callBytes`: the record is longer than the caller's buffer (it is dropped).
    BufferTooSmall,
};

/// A Java `byte[]` argument.
pub const Bytes = struct { data: []const u8 };

fn zstr(comptime s: []const u8) [:0]const u8 {
    return std.fmt.comptimePrint("{s}", .{s});
}

const Env = *ndk.JNIEnv;
const Table = *const ndk.struct_JNINativeInterface;

fn Cache(comptime m: Method) type {
    return struct {
        var class: ndk.jclass = null;
        var id: ndk.jmethodID = null;
        /// A class or method that is not in the dex stays missing: remembered so a frame loop does not repeat the
        /// lookup, the exception describe and the log spam every frame.
        var failure: ?Error = null;
        comptime {
            _ = m;
        }
    };
}

const Context = struct {
    env: Env,
    jni: Table,

    fn current() Error!Context {
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return error.Unavailable));
        const jni: Table = env.*;
        // Another caller's pending exception is not ours to call over or clear.
        if (jni.ExceptionCheck.?(env) != 0) return error.Unavailable;
        return .{ .env = env, .jni = jni };
    }

    fn clearException(self: Context) bool {
        if (self.jni.ExceptionCheck.?(self.env) == 0) return false;
        self.jni.ExceptionDescribe.?(self.env);
        self.jni.ExceptionClear.?(self.env);
        return true;
    }

    fn newString(self: Context, utf8: []const u8) Error!ndk.jstring {
        const utf16 = std.unicode.utf8ToUtf16LeAlloc(std.heap.c_allocator, utf8) catch return error.OutOfMemory;
        defer std.heap.c_allocator.free(utf16);
        return self.jni.NewString.?(self.env, utf16.ptr, @intCast(utf16.len)) orelse error.OutOfMemory;
    }

    fn deleteLocal(self: Context, ref: ndk.jobject) void {
        if (ref != null) self.jni.DeleteLocalRef.?(self.env, ref);
    }

    /// Finds an app class. `FindClass` from a thread SDL attached resolves through the system loader and can miss
    /// app classes, so the activity's class loader is the fallback.
    fn findClass(self: Context, comptime name: [:0]const u8) Error!ndk.jclass {
        if (self.jni.FindClass.?(self.env, name.ptr)) |found| return found;
        _ = self.clearException();
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return error.Unavailable);
        defer self.deleteLocal(activity);
        const activity_class = self.jni.GetObjectClass.?(self.env, activity) orelse return error.Unavailable;
        defer self.deleteLocal(activity_class);
        const class_class = self.jni.GetObjectClass.?(self.env, activity_class) orelse return error.Unavailable;
        defer self.deleteLocal(class_class);
        const get_loader = self.jni.GetMethodID.?(self.env, class_class, "getClassLoader", "()Ljava/lang/ClassLoader;") orelse {
            _ = self.clearException();
            return error.Unavailable;
        };
        const loader = self.jni.CallObjectMethodA.?(self.env, activity_class, get_loader, null) orelse {
            _ = self.clearException();
            return error.Unavailable;
        };
        defer self.deleteLocal(loader);
        const loader_class = self.jni.GetObjectClass.?(self.env, loader) orelse return error.Unavailable;
        defer self.deleteLocal(loader_class);
        const load = self.jni.GetMethodID.?(self.env, loader_class, "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;") orelse {
            _ = self.clearException();
            return error.Unavailable;
        };
        const dotted = comptime blk: {
            var buf: [name.len]u8 = undefined;
            for (name, 0..) |c, i| buf[i] = if (c == '/') '.' else c;
            break :blk buf;
        };
        const java_name = try self.newString(&dotted);
        defer self.deleteLocal(java_name);
        const args = [_]ndk.jvalue{.{ .l = java_name }};
        const class = self.jni.CallObjectMethodA.?(self.env, loader, load, &args) orelse {
            _ = self.clearException();
            return error.ClassNotFound;
        };
        return @ptrCast(class);
    }

    /// The class (global ref, cached) and static method id of `m`.
    fn resolve(self: Context, comptime m: Method) Error!struct { class: ndk.jclass, id: ndk.jmethodID } {
        const cache = Cache(m);
        if (cache.failure) |e| return e;
        if (cache.id == null) {
            const local = self.findClass(zstr(m.class)) catch |e| {
                if (e == error.ClassNotFound) cache.failure = e;
                return e;
            };
            defer self.deleteLocal(local);
            const id = self.jni.GetStaticMethodID.?(self.env, local, zstr(m.name).ptr, zstr(m.sig).ptr) orelse {
                _ = self.clearException();
                cache.failure = error.MethodNotFound;
                return error.MethodNotFound;
            };
            cache.class = self.jni.NewGlobalRef.?(self.env, local) orelse return error.OutOfMemory;
            cache.id = id;
        }
        return .{ .class = cache.class, .id = cache.id };
    }
};

const ParamKind = enum { string, int, long, boolean, bytes };

fn params(comptime sig: []const u8) []const ParamKind {
    comptime {
        var out: []const ParamKind = &.{};
        var i: usize = 1; // after '('
        while (sig[i] != ')') {
            switch (sig[i]) {
                'L' => {
                    const end = std.mem.indexOfScalarPos(u8, sig, i, ';').?;
                    if (!std.mem.eql(u8, sig[i .. end + 1], "Ljava/lang/String;")) @compileError("glue: only String object parameters are supported");
                    out = out ++ &[_]ParamKind{.string};
                    i = end + 1;
                },
                'I' => {
                    out = out ++ &[_]ParamKind{.int};
                    i += 1;
                },
                'J' => {
                    out = out ++ &[_]ParamKind{.long};
                    i += 1;
                },
                'Z' => {
                    out = out ++ &[_]ParamKind{.boolean};
                    i += 1;
                },
                '[' => {
                    if (sig[i + 1] != 'B') @compileError("glue: only byte[] array parameters are supported");
                    out = out ++ &[_]ParamKind{.bytes};
                    i += 2;
                },
                else => @compileError("glue: unsupported parameter type in " ++ sig),
            }
        }
        return out;
    }
}

fn returns(comptime sig: []const u8) []const u8 {
    return sig[std.mem.indexOfScalar(u8, sig, ')').? + 1 ..];
}

/// Locals that `build` created and `release` must delete.
fn build(comptime m: Method, ctx: Context, args: anytype, out: []ndk.jvalue, locals: []ndk.jobject) Error!void {
    const kinds = comptime params(m.sig);
    if (args.len != kinds.len) @compileError("glue: wrong argument count for " ++ m.name);
    inline for (kinds, 0..) |kind, i| {
        switch (kind) {
            .string => {
                const s = try ctx.newString(args[i]);
                locals[i] = s;
                out[i] = .{ .l = s };
            },
            .int => out[i] = .{ .i = @as(i32, args[i]) },
            .long => out[i] = .{ .j = @as(i64, args[i]) },
            .boolean => out[i] = .{ .z = @intFromBool(@as(bool, args[i])) },
            .bytes => {
                const bytes: Bytes = args[i];
                const array = ctx.jni.NewByteArray.?(ctx.env, @intCast(bytes.data.len)) orelse return error.OutOfMemory;
                locals[i] = array;
                ctx.jni.SetByteArrayRegion.?(ctx.env, array, 0, @intCast(bytes.data.len), @ptrCast(bytes.data.ptr));
                out[i] = .{ .l = array };
            },
        }
    }
}

const max_args = 5;

fn invoke(comptime m: Method, args: anytype, comptime Result: type, out: []u8) Error!Result {
    const ctx = try Context.current();
    const target = try ctx.resolve(m);
    var values: [max_args]ndk.jvalue = undefined;
    var locals: [max_args]ndk.jobject = @splat(null);
    defer for (locals) |l| ctx.deleteLocal(l);
    try build(m, ctx, args, &values, &locals);
    switch (Result) {
        void => {
            ctx.jni.CallStaticVoidMethodA.?(ctx.env, target.class, target.id, &values);
            if (ctx.clearException()) return error.CallFailed;
        },
        bool => {
            const r = ctx.jni.CallStaticBooleanMethodA.?(ctx.env, target.class, target.id, &values);
            if (ctx.clearException()) return error.CallFailed;
            return r != 0;
        },
        ?[]u8 => {
            const array: ndk.jbyteArray = @ptrCast(ctx.jni.CallStaticObjectMethodA.?(ctx.env, target.class, target.id, &values));
            if (ctx.clearException()) return error.CallFailed;
            if (array == null) return null;
            defer ctx.deleteLocal(array);
            const len: usize = @intCast(ctx.jni.GetArrayLength.?(ctx.env, array));
            if (len > out.len) return error.BufferTooSmall;
            ctx.jni.GetByteArrayRegion.?(ctx.env, array, 0, @intCast(len), @ptrCast(out.ptr));
            return out[0..len];
        },
        else => comptime unreachable,
    }
}

/// Looks `m` up now, on the SDL thread, so a later call from another thread (the freeze watchdog's, which SDL attaches)
/// only reads the cache.
pub fn warm(comptime m: Method) Error!void {
    const ctx = try Context.current();
    _ = try ctx.resolve(m);
}

pub fn callVoid(comptime m: Method, args: anytype) Error!void {
    comptime std.debug.assert(std.mem.eql(u8, returns(m.sig), "V"));
    return invoke(m, args, void, &.{});
}

pub fn callBool(comptime m: Method, args: anytype) Error!bool {
    comptime std.debug.assert(std.mem.eql(u8, returns(m.sig), "Z"));
    return invoke(m, args, bool, &.{});
}

/// Calls a method returning `byte[]` and copies the array into `out`; null when Java returned null.
pub fn callBytes(comptime m: Method, args: anytype, out: []u8) Error!?[]u8 {
    comptime std.debug.assert(std.mem.eql(u8, returns(m.sig), "[B"));
    return invoke(m, args, ?[]u8, out);
}
