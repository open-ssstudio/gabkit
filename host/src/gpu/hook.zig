//! The shared kit of the renderer's extension hooks (docs/3d.md "Environment module hooks", docs/host.md "Post-processing hooks"): what
//! `hooks3d` (scene effects) and `hookpost` (post effects) both build on. A hook is a per-frame list of `{ owner, settings, tag, vtable }`
//! records a game or module hands the renderer; the renderer calls the vtable at pass granularity, never per draw. An empty list costs nothing.
//!
//! The pieces: `typeTag` (the settings type check), `PayloadWriter`/`payloadAs` (the record `accept` leaves for `draw`), `EnsureParams`
//! (the pipeline sets' target formats by format slot, which `ensure` builds its pipelines for), `sortedIndices` (the stage then order then
//! position ordering a hook's effects run in) and `vtableOf` (a comptime check of a module's declarations that builds its vtable).
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const dev = @import("device.zig");

/// A tag for a settings type, for `VTable.tag` and the effect record's `tag`.
pub fn typeTag(comptime T: type) usize {
    return @truncate(std.hash.Wyhash.hash(0, @typeName(T)));
}

/// The renderer's format slots (`EnsureParams.formats` and `format_slot` of a pass): the RGBA8 set, the swapchain's, the HDR world's.
pub const slot_rgba8: usize = 0;
pub const slot_swapchain: usize = 1;
pub const slot_hdr: usize = 2;
pub const slot_count: usize = 3;

/// What `ensure` is given: the target formats the renderer has built its pipelines for, by format slot (`SDL_GPU_TEXTUREFORMAT_INVALID`:
/// not built). Keep an effect's pipelines per format slot and rebuild a slot whose format changed (the swapchain's can).
pub const EnsureParams = struct {
    device: dev.Device,
    formats: [slot_count]sdl.SDL_GPUTextureFormat,
};

pub const EnsureFn = *const fn (owner: *anyopaque, p: *const EnsureParams) anyerror!void;

/// An effect's per-frame record `accept` writes and `draw` reads back: the renderer keeps the bytes for the frame (16-byte aligned, a multiple of 16).
pub const PayloadWriter = struct {
    list: *std.ArrayListAligned(u8, .@"16"),
    a: std.mem.Allocator,
    /// Where `declarePasses` writes (the renderer sets it; null: ignored).
    passes: ?*u32 = null,

    /// An effect that records more than one render pass in `draw` says how many (the default is 1), so the frame's pass counts add up.
    pub fn declarePasses(w: PayloadWriter, n: u32) void {
        if (w.passes) |p| p.* = @max(n, 1);
    }

    /// Appends `value` (any type of alignment up to 16).
    pub fn put(w: PayloadWriter, value: anytype) !void {
        const T = @TypeOf(value);
        comptime std.debug.assert(@alignOf(T) <= 16);
        const padded = std.mem.alignForward(usize, @sizeOf(T), 16);
        try w.list.ensureUnusedCapacity(w.a, padded);
        const at = w.list.items.len;
        w.list.items.len += padded;
        @memset(w.list.items[at..][0..padded], 0);
        @memcpy(w.list.items[at..][0..@sizeOf(T)], std.mem.asBytes(&value));
    }
};

/// The first record of `bytes` as a `T` (what one `PayloadWriter.put` of a `T` wrote).
pub fn payloadAs(comptime T: type, bytes: []align(16) const u8) *const T {
    std.debug.assert(bytes.len >= @sizeOf(T));
    return @ptrCast(@alignCast(bytes.ptr));
}

/// `v` clamped to `lo` to `hi`, or `fallback` when it is NaN or infinite: how an effect's `accept` sanitizes a setting before it reaches a shader.
pub fn clampFinite(v: f32, lo: f32, hi: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, lo, hi) else fallback;
}

/// Fills `out` (as long as `items`) with the indices of `items` sorted by stage, then `order`, then position: a stable insertion sort (a
/// frame has a handful of effects). An item has a `stage` (an enum) and an `order` (`i16`).
pub fn sortedIndices(items: anytype, out: []u32) void {
    std.debug.assert(out.len == items.len);
    for (out, 0..) |*slot, i| slot.* = @intCast(i);
    if (out.len < 2) return;
    for (1..out.len) |i| {
        const held = out[i];
        var j = i;
        while (j > 0 and before(items[held], items[out[j - 1]])) : (j -= 1) out[j] = out[j - 1];
        out[j] = held;
    }
}

/// `a` runs strictly before `b`: an earlier stage, or the same stage and a lower `order`. Equal ones keep their list position.
pub fn before(a: anytype, b: anytype) bool {
    const sa = @intFromEnum(a.stage);
    const sb = @intFromEnum(b.stage);
    return sa < sb or (sa == sb and a.order < b.order);
}

/// The adapter types of a module's `accept`, `ensure` and `draw`: a vtable takes the owner as `*anyopaque` and the settings as
/// `*const anyopaque`; the module's own functions take `*M` and `*const M.Settings`.
fn Adapted(comptime M: type, comptime T: type) type {
    if (T == *anyopaque) return *M;
    if (T == *const anyopaque) return *const M.Settings;
    return T;
}

fn adapt(comptime M: type, v: anytype) Adapted(M, @TypeOf(v)) {
    const T = @TypeOf(v);
    if (T == *anyopaque or T == *const anyopaque) return @ptrCast(@alignCast(v));
    return v;
}

fn thunk(comptime M: type, comptime Fn: type, comptime f: anytype) *const Fn {
    const info = @typeInfo(Fn).@"fn";
    const P = info.param_types;
    const R = info.return_type.?;
    const given = @typeInfo(@TypeOf(f)).@"fn";
    if (given.param_types.len != P.len) @compileError(@typeName(M) ++ ": the hook function takes " ++ std.fmt.comptimePrint("{d}", .{P.len}) ++ " parameters, the declaration " ++ std.fmt.comptimePrint("{d}", .{given.param_types.len}));
    inline for (P, given.param_types) |want, have| {
        if (Adapted(M, want.?) != have.?)
            @compileError(@typeName(M) ++ ": a parameter is " ++ @typeName(have.?) ++ ", the hook wants " ++ @typeName(Adapted(M, want.?)));
    }
    // An error union with the hook's payload is accepted whatever its error set (`!bool` for `anyerror!bool`: it coerces).
    const same_return = given.return_type.? == R or (@typeInfo(R) == .error_union and @typeInfo(given.return_type.?) == .error_union and
        @typeInfo(R).error_union.payload == @typeInfo(given.return_type.?).error_union.payload);
    if (!same_return) @compileError(@typeName(M) ++ ": the return type is " ++ @typeName(given.return_type.?) ++ ", the hook wants " ++ @typeName(R));
    return switch (P.len) {
        2 => &struct {
            fn call(a: P[0].?, b: P[1].?) R {
                return f(adapt(M, a), adapt(M, b));
            }
        }.call,
        3 => &struct {
            fn call(a: P[0].?, b: P[1].?, c: P[2].?) R {
                return f(adapt(M, a), adapt(M, b), adapt(M, c));
            }
        }.call,
        4 => &struct {
            fn call(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?) R {
                return f(adapt(M, a), adapt(M, b), adapt(M, c), adapt(M, d));
            }
        }.call,
        else => @compileError("a hook function takes two to four parameters"),
    };
}

/// The vtable of module type `M` for the hook vtable type `V` (`hookpost.VTable`, `hooks3d.VTable`), built from `M`'s declarations and
/// checked at compile time: `M` declares `pub const Settings` (what `SceneEffect.settings` / `PostEffect.settings` points to) and one
/// `pub fn` per function field of `V`, named like it, taking `*M` where `V` takes the owner (`*anyopaque`) and `*const Settings` where it
/// takes the settings (`*const anyopaque`), every other parameter and the return type as `V` says. An optional field of `V` may be left out. A
/// `bool` field of `V` is a flag: the module's `pub const <name>: bool`, false when it declares none.
/// `V.tag` is `typeTag(M.Settings)`. The result is static data; share it by every effect of the module.
pub fn vtableOf(comptime V: type, comptime M: type) *const V {
    if (!@hasDecl(M, "Settings")) @compileError(@typeName(M) ++ " declares no `pub const Settings`");
    const info = @typeInfo(V).@"struct";
    const table = comptime blk: {
        var t: V = undefined;
        for (info.field_names, info.field_types) |name, T| {
            if (std.mem.eql(u8, name, "tag")) {
                t.tag = typeTag(M.Settings);
                continue;
            }
            if (T == bool) {
                @field(t, name) = if (@hasDecl(M, name)) @field(M, name) else false;
                continue;
            }
            const optional = @typeInfo(T) == .optional;
            const Ptr = if (optional) @typeInfo(T).optional.child else T;
            if (!@hasDecl(M, name)) {
                if (!optional) @compileError(@typeName(M) ++ " declares no `pub fn " ++ name ++ "`");
                @field(t, name) = null;
                continue;
            }
            @field(t, name) = thunk(M, @typeInfo(Ptr).pointer.child, @field(M, name));
        }
        break :blk t;
    };
    return &table;
}

test "sorted by stage, then order, then position" {
    const Stage = enum(u8) { a, b, c };
    const Item = struct { stage: Stage, order: i16 };
    const items = [_]Item{
        .{ .stage = .b, .order = 0 },
        .{ .stage = .a, .order = 5 },
        .{ .stage = .b, .order = -1 },
        .{ .stage = .a, .order = 5 },
        .{ .stage = .c, .order = -100 },
        .{ .stage = .b, .order = 0 },
    };
    var out: [items.len]u32 = undefined;
    sortedIndices(items[0..], &out);
    try std.testing.expectEqualSlices(u32, &.{ 1, 3, 2, 0, 5, 4 }, &out);
    var buf: [1]u32 = undefined;
    var n: usize = 0;
    n = 0;
    sortedIndices(items[0..n], buf[0..n]);
    sortedIndices(items[0..1], buf[0..1]);
    try std.testing.expectEqual(@as(u32, 0), buf[0]);
}

test "vtableOf adapts the owner and the settings, and checks the declarations" {
    const V = struct {
        tag: usize,
        run: *const fn (owner: *anyopaque, settings: *const anyopaque, n: u32) anyerror!bool,
        extra: ?*const fn (owner: *anyopaque) void = null,
    };
    const M = struct {
        calls: u32 = 0,
        pub const Settings = struct { k: u32 };
        pub fn run(m: *@This(), s: *const Settings, n: u32) anyerror!bool {
            m.calls += n + s.k;
            return true;
        }
    };
    const vt = vtableOf(V, M);
    try std.testing.expectEqual(typeTag(M.Settings), vt.tag);
    try std.testing.expect(vt.extra == null);
    var m: M = .{};
    const s: M.Settings = .{ .k = 2 };
    try std.testing.expect(try vt.run(&m, &s, 3));
    try std.testing.expectEqual(@as(u32, 5), m.calls);
    try std.testing.expect(vtableOf(V, M) == vt);
}
