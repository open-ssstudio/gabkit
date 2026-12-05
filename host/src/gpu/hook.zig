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
const hostlog = @import("../log.zig");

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

/// What a hook function that builds or records GPU work (`ensure`, `resize`, a format `notify`, an external layer's `reserve`, `prepare`,
/// `draw`) may fail with: the names the device and pipeline helpers raise, and the two a module uses for its own refusals. A module whose
/// helpers raise other names narrows them with `narrow` at its vtable function, so the renderer sees one closed vocabulary.
pub const Error = error{
    OutOfMemory,
    DeviceLost,
    GpuUnavailable,
    GpuProperties,
    GpuCommand,
    GpuSubmit,
    GpuWait,
    BufferCreation,
    TextureCreation,
    SamplerCreation,
    ShaderCreation,
    PipelineCreation,
    TransferCreation,
    TransferMap,
    /// The effect cannot run on this drawer or device (wrong drawer, headless, a missing device feature, called at the wrong time).
    EffectUnavailable,
    /// The effect's own GPU work or state failed in a way the names above do not cover.
    EffectFailed,
};

/// What `accept` may fail with: its only fallible step is `PayloadWriter.put`, which grows the frame's record.
pub const AcceptError = error{OutOfMemory};

fn inError(comptime name: []const u8) bool {
    inline for (@typeInfo(Error).error_set.error_names.?) |n| {
        if (comptime std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// Logs `error.<name> reported as EffectFailed` the first time it is asked for that error, and says whether it did. Each name has its own flag
/// (the struct is a type per name), and the swap makes the claim race-free: hooks may be narrowed from more than one thread.
fn logNarrowedOnce(comptime err: anyerror) bool {
    // Keyed by the error value, which is one per name; a type per name, because a comptime slice parameter would not be.
    const Once = struct {
        const name: [:0]const u8 = if (hostlog.harden) std.fmt.comptimePrint("E{d}", .{@intFromError(err)}) else @errorName(err);
        var logged: std.atomic.Value(bool) = .init(false);
    };
    if (Once.logged.swap(true, .monotonic)) return false;
    hostlog.line(.warn, "GabKit hook: error.%s reported as EffectFailed", .{Once.name.ptr});
    return true;
}

/// `err` as a hook `Error`: a name `Error` has stays itself; any other becomes `EffectFailed`, and each such name is logged the first time so the
/// detail is not lost. Takes a value of any error set but `anyerror`.
pub fn narrow(err: anytype) Error {
    const E = @TypeOf(err);
    const names = comptime @typeInfo(E).error_set.error_names orelse @compileError("narrow needs a known error set, not anyerror");
    inline for (names) |n| {
        if (err == @field(E, n)) {
            if (comptime inError(n)) return @field(Error, n);
            _ = logNarrowedOnce(@field(E, n));
            return error.EffectFailed;
        }
    }
    unreachable;
}

pub const EnsureFn = *const fn (owner: *anyopaque, p: *const EnsureParams) Error!void;

/// What a `FormatListener` is told when the renderer's format slots change (`Drawer.addFormatListener`).
///
/// `formats[slot]` is the colour format the drawer renders that slot's passes in now, `previous[slot]` what the listener last heard for it
/// (`SDL_GPUTextureFormat_INVALID` before: the first build is a change from INVALID), and bit `slot` of `changed` is set where they differ.
/// The slots (`slot_rgba8`, `slot_swapchain`, `slot_hdr`, the same indices as `EnsureParams.formats` and a pass's `format_slot`):
/// - `slot_rgba8`: RGBA8 from the start on a GPU drawer (offscreen targets); INVALID on a headless one, which never notifies. Never changes.
/// - `slot_swapchain`: INVALID until a frame presents (or `warm` is given) a window whose swapchain format is not RGBA8 (an RGBA8 swapchain draws
///   in the RGBA8 slot and leaves this one INVALID), then that format; it changes when the swapchain's format does and never returns to INVALID.
/// - `slot_hdr`: RGBA16F while the world pass renders in it, so while post is on, its config asks for HDR and the GPU granted it; INVALID otherwise
///   (before `enablePost`, post off or its `.off` tier, `hdr = false`, the RGBA8 fallback). It goes back to INVALID when HDR is switched off and
///   to RGBA16F when it is switched on again (the pipelines the drawer built stay; a listener may keep or release its own). The format is
///   always RGBA16F: a resize never changes it.
/// Unlike `EnsureParams.formats`, whose HDR slot is set as soon as the drawer has built its RGBA16F pipelines and stays set: `ensure` is told what
/// the drawer has built (pipelines are never torn down, so the slot is sticky and a module's cache keyed by it stays valid), while a listener is told what
/// the world pass renders in now.
///
/// **Two mechanisms, one rule.** A module that uses both `ensure` and a listener treats the listener as a pre-warm hint only: `ensure` stays the source of
/// truth. When a slot goes INVALID the module keeps its pipelines for it (the slot may come back, and `ensure` still names the sticky format), or, if it
/// releases them, updates the record its `ensure` compares against so the next `ensure` rebuilds them.
pub const FormatChange = struct {
    device: dev.Device,
    formats: [slot_count]sdl.SDL_GPUTextureFormat,
    previous: [slot_count]sdl.SDL_GPUTextureFormat,
    /// Bit `1 << slot` per slot whose format differs from `previous` (`slotChanged`).
    changed: u8,

    pub fn slotChanged(c: FormatChange, slot: usize) bool {
        return c.changed & (@as(u8, 1) << @intCast(slot)) != 0;
    }

    /// The slot has a format now (the notification is a build, or a rebuild for another format, not a release).
    pub fn slotBuilt(c: FormatChange, slot: usize) bool {
        return c.slotChanged(slot) and c.formats[slot] != sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
    }
};

/// A notification target: `notify` is called at a frame boundary (creation allowed, the same rules as a hook's `ensure`) when a format slot
/// changed since the listener last heard. It is optional and additive: a module's `ensure` polling of `EnsureParams.formats` stays the source of
/// truth, and nothing depends on a listener to be correct; it only moves the pipeline creation out of the first frame that needs it.
/// A `notify` that returns an error is logged once per owner and format set; the listener's `previous` stays what it was, so the next change reports
/// the slots of the failed one again (`changed` includes them). A `notify` may remove itself or another listener (not called again); adding is refused.
pub const FormatNotifyFn = *const fn (owner: *anyopaque, p: *const FormatChange) Error!void;

pub const FormatListener = struct {
    owner: *anyopaque,
    notify: FormatNotifyFn,
};

/// Bit mask of the slots whose format differs between `a` and `b` (bit `slot`).
pub fn changedMask(a: [slot_count]sdl.SDL_GPUTextureFormat, b: [slot_count]sdl.SDL_GPUTextureFormat) u8 {
    var mask: u8 = 0;
    for (a, b, 0..) |x, y, slot| {
        if (x != y) mask |= @as(u8, 1) << @intCast(slot);
    }
    return mask;
}

/// An effect's per-frame record `accept` writes and `draw` reads back: the renderer keeps the bytes for the frame (16-byte aligned, a multiple of 16).
pub const PayloadWriter = struct {
    list: *std.ArrayListAligned(u8, .@"16"),
    a: std.mem.Allocator,
    /// Where `declarePasses` writes (the renderer sets it; null: ignored).
    passes: ?*u32 = null,
    /// A scene effect's storage for the frame: bytes appended here are uploaded to one GPU storage buffer the effect reads in its draw
    /// (`PassParams.effect_storage`), at the offset it appended them at. Keep every append a multiple of 16 bytes. Null where a hook has none.
    storage: ?*std.ArrayListAligned(u8, .@"16") = null,

    /// An effect that records more than one render pass in `draw` says how many (the default is 1), so the frame's pass counts add up.
    pub fn declarePasses(w: PayloadWriter, n: u32) void {
        if (w.passes) |p| p.* = @max(n, 1);
    }

    /// Appends `value` (any type of alignment up to 16).
    pub fn put(w: PayloadWriter, value: anytype) AcceptError!void {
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
/// frame has a handful of effects). An item has a `stage` (an enum; optional) and an `order` (`i16`).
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
    // An item without a `stage` (a frame effect) is ordered by `order` alone.
    const sa = if (@hasField(@TypeOf(a), "stage")) @intFromEnum(a.stage) else 0;
    const sb = if (@hasField(@TypeOf(b), "stage")) @intFromEnum(b.stage) else 0;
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
    // An error union with the hook's payload is accepted whatever its error set: the thunk's own set coerces a narrower one and a wider one is a compile error.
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

test "narrow keeps a hook name, folds another to EffectFailed and logs each name once" {
    try std.testing.expectEqual(error.OutOfMemory, narrow(@as(error{OutOfMemory}, error.OutOfMemory)));
    const Foreign = error{ NarrowTestA, NarrowTestB };
    try std.testing.expectEqual(error.EffectFailed, narrow(@as(Foreign, error.NarrowTestA)));
    try std.testing.expectEqual(error.EffectFailed, narrow(@as(Foreign, error.NarrowTestB)));
    // Both names were claimed by the calls above; a name logs on its first claim only, and one name's claim does not use up the other's.
    try std.testing.expect(!logNarrowedOnce(error.NarrowTestA));
    try std.testing.expect(!logNarrowedOnce(error.NarrowTestB));
    try std.testing.expect(logNarrowedOnce(error.NarrowTestC));
    try std.testing.expect(!logNarrowedOnce(error.NarrowTestC));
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
        run: *const fn (owner: *anyopaque, settings: *const anyopaque, n: u32) Error!bool,
        extra: ?*const fn (owner: *anyopaque) void = null,
    };
    const M = struct {
        calls: u32 = 0,
        pub const Settings = struct { k: u32 };
        pub fn run(m: *@This(), s: *const Settings, n: u32) Error!bool {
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
