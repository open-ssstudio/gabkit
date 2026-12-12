//! `Motions`: a LitMotion-style motion bank. Struct-based motions started from code, stepped by caller-supplied dts,
//! with no closures, no clock and no allocation after `init`.
//!
//! - **Values:** f32, vec2, vec3, vec4, RGBA colour (per channel), i32 (rounded), a rotation (`Quat`, normalised) and
//!   any extern struct of one to four f32, each as up to four f32 lanes; f64 and i64 in double precision.
//! - **Shapes:** `tween` (`from` to `to`), `punch` (a decaying oscillation around `from`), `ring` (the motion standard's
//!   damped ring around `from`) and `shake` (seeded noise around `from` that decays linearly). For punch, ring and shake
//!   `to` is the strength vector, not a target.
//! - **Timing:** a `delay` (before the first loop or before every loop), a `duration`, an `Ease` or a custom `Curve`,
//!   `loops` (a count or infinite) with a `LoopType` (restart, yoyo, incremental, flip) and a `Clock` per motion (game
//!   time or real time): `step(dt_game, dt_real)`. A root motion or sequence can be paused, sought, sped up or played
//!   backwards.
//! - **Handles:** `Handle` is index plus generation, so a stale handle is safe everywhere. A motion that finishes keeps
//!   its slot, and its final value readable, until the next `step` (or until the capacity is needed), then the handle
//!   goes stale.
//! - **Events:** completed, loop and cancelled go to a fixed FIFO that the caller polls. Each carries the caller's
//!   `user` token. A full buffer drops the new event and counts it in `events_dropped`. A motion can also name callbacks
//!   (`Options.on_complete`, `on_loop`, `on_cancel`), which run at the end of `step`, never in the middle of it.
//! - **Sequences:** a sequence is a motion whose content is a timeline of other motions and sequences. `append`
//!   starts an item after everything so far, `join` runs it in parallel with the previous item, `insert` places it at a
//!   time. One handle controls the whole timeline; the items' handles are for reading their values.
//! - **Capacity:** fixed at `init` and shared by motions and sequences; `CapacityExceeded` is an explicit error. Sequences
//!   and the motions that are not plain tweens also take a slot from a smaller general pool (`Config.general_capacity`).
//!
//! Determinism: the same sequence of calls and dts produces the same values. Shake noise is a pure function of the
//! seed and the sample index (GabKit `Rng`), so it does not depend on the step size. A shake seed of 0 takes the next
//! value from the bank's own `Rng`, seeded at `init`.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const motion = @import("root.zig");
const curve_mod = @import("curve.zig");
const Rng = @import("gk_rng").Rng;
const dmath = @import("gk_numeric").dmath;

pub const Ease = motion.Ease;
pub const Curve = curve_mod.Curve;

const none = std.math.maxInt(u32);
/// `General.callback` of a slot without callbacks.
const no_callbacks = std.math.maxInt(u8);

pub const Handle = extern struct {
    index: u32,
    generation: u32,

    pub const invalid: Handle = .{ .index = none, .generation = 0 };
};

/// The value type a motion animates. `kindOf` gives it for a Zig type.
pub const Kind = enum(u8) {
    f32,
    vec2,
    vec3,
    vec4,
    color,
    int,
    /// A rotation (`Quat`): the four lanes run on the shorter way round and `get(Quat, h)` normalises them, as
    /// LitMotion's `Quaternion.LerpUnclamped` does. Tweens only.
    quat,
    /// Double precision: `from + (to - from) * progress` in f64 (`get(f64, h)`), where the progress (the eased time) is an
    /// f32, as in LitMotion. `Reading.lanes[0]` holds the value rounded to f32.
    f64,
    /// A 64-bit integer, run like `f64` and rounded (`get(i64, h)`): exact up to 2^53.
    i64,
};
/// What a motion does over its time: a `tween` from one value to another, a `punch` that springs back to its origin, a
/// `shake` around it, or a `ring`, the UI motion standard's decaying sine (`Spec.ring`).
pub const Shape = enum(u8) { tween, punch, shake, ring };
pub const Clock = enum(u8) {
    /// Scaled game time (`dt_game`).
    game,
    /// Unscaled real time (`dt_real`), for UI that must keep moving while the game is paused or slowed.
    real,
};
pub const LoopType = enum(u8) {
    /// Every loop runs `from` to `to` again.
    restart,
    /// Odd loops run backwards, so the motion ping-pongs: they show `ease(1 - t)`.
    yoyo,
    /// Every loop continues from where the last ended: loop `k` runs `from + k*(to-from)` to `to + k*(to-from)`.
    /// Tweens only.
    incremental,
    /// Odd loops show `1 - ease(t)`: the same way back as `yoyo` for a symmetric ease, the ease mirrored for any other
    /// (an `out_back` overshoots past `from` on the way back). Tweens only.
    flip,
};
pub const Loops = union(enum) {
    count: u32,
    infinite,

    pub const once: Loops = .{ .count = 1 };
};

pub const Rgba = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,
};

/// A rotation as a unit quaternion, for `Spec.tween` (kind `quat`). Convert to and from the game's own type.
pub const Quat = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,
};

/// A function the bank calls with an event of a motion (see `Options.on_complete`).
pub const Callback = struct {
    /// Called with `context` and the event, at the end of `step` (see `Options.on_complete` for when).
    function: *const fn (context: ?*anyopaque, event: Event) void,
    /// Passed back as the first argument.
    context: ?*anyopaque = null,
};

pub const Options = struct {
    /// Seconds of one loop. Zero completes on the first step after the delay.
    duration: f32 = 0.3,
    /// Seconds before the first loop (before every loop with `delay_every_loop`). The motion shows `from` and writes
    /// nothing bound to it until the first delay ends.
    delay: f32 = 0,
    /// Wait `delay` before every loop, not only the first (LitMotion's `DelayType.EveryLoop`). While it waits the motion
    /// shows the start of the coming loop.
    delay_every_loop: bool = false,
    ease: Ease = .linear,
    /// Replaces `ease` when set. The caller keeps the keys alive while the motion runs.
    curve: ?Curve = null,
    loops: Loops = .once,
    loop_type: LoopType = .restart,
    clock: Clock = .game,
    /// Returned in every event of this motion.
    user: u64 = 0,
    /// Report a `loop` event each time a loop ends (at most one per step).
    loop_events: bool = false,
    /// Punch: oscillations per loop. Ring: oscillations per second. Shake: noise samples per second.
    frequency: f32 = 10,
    /// Extra exponential decay of a punch or shake over a loop, on top of the linear fade (0 = none).
    damping: f32 = 0,
    /// Ring: seconds for the swing to shrink to about a third (`e^(-t / decay)`). Must be above zero for a ring.
    decay: f32 = 0.12,
    /// Shake noise seed; 0 draws one from the bank's `Rng` when the motion starts.
    seed: u64 = 0,
    /// Called at the end of the `step` in which the motion completed. After a `complete` or a `seek` to the end between
    /// steps, it is called at the start of the next `step`, before anything advances, while the motion still reads its
    /// end value. Callbacks run after every motion has advanced, in the order of their events; they may start, cancel,
    /// complete, seek and read motions, but must not call `step` or `deinit` of the bank (a debug assert checks). A
    /// motion with any callback takes an entry of `Config.callback_capacity` and a general slot.
    on_complete: ?Callback = null,
    /// Called for every `loop` event; setting it also queues the polled `loop` events (`loop_events`).
    on_loop: ?Callback = null,
    /// Called at the start of the next `step` after the motion was cancelled between steps, in the same pass of callbacks
    /// that cancelled it, or at the end of the `step` in which an endless sequence with nothing to repeat cancelled
    /// itself. The handle is already stale.
    on_cancel: ?Callback = null,
    /// A name for the dev tools, like LitMotion's `WithDebugName`: `Motions.inspect`, the dev tools' Motions window and
    /// `gk-ctl get motions` show it. Only a bank with `Config.debug_names` keeps it (Debug builds by default); it is copied,
    /// so a name built in a stack buffer is fine, and cut at `debug_name_bytes` on a character boundary. Sequence items
    /// may have one too.
    debug_name: []const u8 = "",

    fn hasCallbacks(o: Options) bool {
        return o.on_complete != null or o.on_loop != null or o.on_cancel != null;
    }
};

pub const Spec = struct {
    kind: Kind = .f32,
    shape: Shape = .tween,
    from: [4]f32 = @splat(0),
    /// The target of a tween; the strength of a punch, ring or shake.
    to: [4]f32 = @splat(0),
    /// `from` and `to` of the `f64` and `i64` kinds, in full precision (`from` and `to` then hold them rounded to f32).
    from64: f64 = 0,
    to64: f64 = 0,
    opt: Options = .{},

    /// `T` is f32, [2]f32, [3]f32, [4]f32, `Rgba`, i32, `Quat`, f64, i64 or an extern struct of one to four f32 fields
    /// (read back with `get` as the same type or as the array of the same length).
    pub fn tween(comptime T: type, from: T, to: T, opt: Options) Spec {
        return make(T, .tween, from, to, opt);
    }

    /// Kicks away from `origin` by up to `strength` and rings back to it: `origin + strength * sin(2 pi f t) * fade(t)`,
    /// where `t` runs 0 to 1 over the loop and `fade` is `1 - t` times the optional `damping`. `Options.ease` and
    /// `curve` do not apply.
    pub fn punch(comptime T: type, origin: T, strength: T, opt: Options) Spec {
        return make(T, .punch, origin, strength, opt);
    }

    /// The motion standard's ring: `origin + strength * sin(2 pi f t) * e^(-t / decay)`, with `t` in seconds,
    /// `Options.frequency` in Hz and `Options.decay` in seconds (resss05's `Ring(size, f, d)`, the `RewardFlight` ring and
    /// `gk_motion.wobble`, bit for bit). Unlike a punch it does not fade to zero by itself: the motion stops at
    /// `duration` and lands on `origin`, so give it a duration of about five decays or more. `Options.ease` and `curve`
    /// do not apply.
    pub fn ring(comptime T: type, origin: T, strength: T, opt: Options) Spec {
        return make(T, .ring, origin, strength, opt);
    }

    /// Random offsets in `[-strength, strength]` per lane around `origin`, redrawn `frequency` times a second and fading
    /// to nothing. `Options.ease` and `curve` do not apply.
    pub fn shake(comptime T: type, origin: T, strength: T, opt: Options) Spec {
        return make(T, .shake, origin, strength, opt);
    }

    fn make(comptime T: type, shape: Shape, from: T, to: T, opt: Options) Spec {
        var s: Spec = .{ .kind = kindOf(T), .shape = shape, .from = lanesOf(T, from), .to = lanesOf(T, to), .opt = opt };
        if (T == f64 or T == i64) {
            s.from64 = wide64(T, from);
            s.to64 = wide64(T, to);
        }
        return s;
    }
};

pub const EventKind = enum(u8) { completed, loop, cancelled };

pub const Event = extern struct {
    kind: EventKind,
    handle: Handle,
    user: u64,
};

pub const Phase = enum(u8) {
    /// Not yet past its start (a delay, or a later place in a sequence): nothing should be written.
    pending,
    running,
    /// The owning motion or sequence has finished; this is the last reading.
    settled,
};

pub const Reading = struct {
    kind: Kind,
    phase: Phase,
    /// Whether the position of the timeline in its current pass is at or past the start of this item (its own delay
    /// included). Unlike `phase`, which stays `running` through later loops, it is false again in a later pass until the
    /// timeline gets to the item (and in a yoyo's reversed pass once it has run back past it). A plain motion is reached
    /// once its delay is over.
    reached: bool,
    /// Seconds from the start of the root timeline at which this item's current pass began: the offset and delay at each
    /// level plus, for every enclosing sequence, its current loop times its pass length (the delay of the root
    /// included). It grows with each loop of an enclosing sequence, so items of one timeline are ordered by it across
    /// loops and nesting levels. A yoyo's reversed pass counts like a forward one. Of the items an owner has bound to one
    /// target, the reached one with the greatest `start` is the one in progress.
    start: f64,
    lanes: [4]f32,
};

pub const Placement = union(enum) {
    /// After everything in the sequence so far.
    append,
    /// At the start of the previously added item.
    join,
    /// At this many seconds into the sequence.
    insert: f32,
};

pub const Error = error{
    /// No free slot: every motion and sequence slot is in use, or, for a sequence or a motion that is not a plain tween,
    /// every slot of the general pool (`Config.general_capacity`).
    CapacityExceeded,
    InvalidArgument,
    /// A stale or wrong kind of handle.
    InvalidHandle,
    /// A sequence takes items only before its first step.
    SequenceStarted,
};

pub const Config = struct {
    /// Slots for motions and sequences together.
    capacity: u32 = 256,
    /// Slots for sequences and for the motions that take the general path: the items of a sequence, punches, rings,
    /// shakes, tweens on a `Curve`, tweens with a duration of zero, `flip` loops, a delay on every loop, the `f64` and
    /// `i64` kinds, motions with callbacks, and a tween that was paused or given a speed. A plain tween (a root tween
    /// without any of those) does not take one. A general slot costs 103 bytes, a plain one about 180. `null` means a
    /// quarter of `capacity`, rounded up. A larger value counts as `capacity`. When this pool is full, starting any of those returns
    /// `error.CapacityExceeded` even if `capacity` has room, so raise it for a bank that runs many sequences.
    general_capacity: ?u32 = null,
    /// Pending events that fit before new ones are dropped.
    event_capacity: u32 = 64,
    /// Motions with callbacks (`Options.on_complete`, `on_loop`, `on_cancel`) that can run at once, at most 255 (a larger
    /// value counts as 255). A start with callbacks when every entry is taken is `error.CapacityExceeded`. A motion with
    /// callbacks takes a general slot too.
    callback_capacity: u32 = 16,
    /// Seeds the bank's `Rng` (shake seeds drawn when `Options.seed` is 0).
    seed: u64 = 1,
    /// Keep each motion's `Options.debug_name`, in a table of its own beside the slots (`debug_name_bytes + 1` bytes per
    /// slot). On by default in Debug builds, which is where the dev tools run; a release build keeps no names and spends
    /// nothing on them, neither bytes per slot nor time in `step`.
    debug_names: bool = builtin.mode == .debug,
};

/// The longest `Options.debug_name` a bank keeps, in bytes.
pub const debug_name_bytes = 31;

/// One slot's `Options.debug_name` (`Config.debug_names`).
const DebugName = struct {
    len: u8 = 0,
    bytes: [debug_name_bytes]u8 = undefined,

    fn set(n: *DebugName, name: []const u8) void {
        var len = @min(name.len, debug_name_bytes);
        // Cut on a character boundary: never in the middle of a UTF-8 sequence.
        if (len < name.len) while (len > 0 and name[len] & 0xc0 == 0x80) : (len -= 1) {};
        @memcpy(n.bytes[0..len], name[0..len]);
        n.len = @intCast(len);
    }

    fn slice(n: *const DebugName) []const u8 {
        return n.bytes[0..n.len];
    }
};

pub fn kindOf(comptime T: type) Kind {
    return switch (T) {
        f32 => .f32,
        [2]f32 => .vec2,
        [3]f32 => .vec3,
        [4]f32 => .vec4,
        Rgba => .color,
        i32 => .int,
        Quat => .quat,
        f64 => .f64,
        i64 => .i64,
        else => switch (floatFields(T)) {
            1 => .f32,
            2 => .vec2,
            3 => .vec3,
            4 => .vec4,
            else => unreachable,
        },
    };
}

/// The number of fields of `T`, an extern struct of one to four f32 (a game's own vector type); a compile error for
/// any other type.
fn floatFields(comptime T: type) usize {
    const bad = "motion value type must be f32, [2]f32, [3]f32, [4]f32, Rgba, i32, Quat, f64, i64 or an extern struct of one to four f32, not " ++ @typeName(T);
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".layout != .@"extern") @compileError(bad);
    const types = info.@"struct".field_types;
    if (types.len < 1 or types.len > 4) @compileError(bad);
    inline for (types) |ft| if (ft != f32) @compileError(bad);
    return types.len;
}

/// `v` of the `f64` or `i64` kind in double precision.
fn wide64(comptime T: type, v: T) f64 {
    return if (T == i64) @floatFromInt(v) else v;
}

pub fn lanesOf(comptime T: type, v: T) [4]f32 {
    return switch (T) {
        f32 => .{ v, 0, 0, 0 },
        [2]f32 => .{ v[0], v[1], 0, 0 },
        [3]f32 => .{ v[0], v[1], v[2], 0 },
        [4]f32 => v,
        Rgba => .{ @floatFromInt(v.r), @floatFromInt(v.g), @floatFromInt(v.b), @floatFromInt(v.a) },
        i32 => .{ @floatFromInt(v), 0, 0, 0 },
        Quat => .{ v.x, v.y, v.z, v.w },
        // Rounded to f32 (and held to its range): `Spec.from64` and `to64` keep the full value.
        f64, i64 => .{ @floatCast(std.math.clamp(wide64(T, v), -std.math.floatMax(f32), std.math.floatMax(f32))), 0, 0, 0 },
        else => blk: {
            _ = comptime floatFields(T);
            var out: [4]f32 = @splat(0);
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, l| out[l] = @field(v, name);
            break :blk out;
        },
    };
}

/// The value of four lanes as `T`. A `Quat` is normalised (identity for four zero lanes). `f64` and `i64` read the
/// lane rounded to f32; `Motions.get` reads them in full precision.
pub fn fromLanes(comptime T: type, l: [4]f32) T {
    return switch (T) {
        f32 => l[0],
        [2]f32 => .{ l[0], l[1] },
        [3]f32 => .{ l[0], l[1], l[2] },
        [4]f32 => l,
        Quat => blk: {
            const len = @sqrt(l[0] * l[0] + l[1] * l[1] + l[2] * l[2] + l[3] * l[3]);
            if (!(len > 0)) break :blk .{};
            break :blk .{ .x = l[0] / len, .y = l[1] / len, .z = l[2] / len, .w = l[3] / len };
        },
        f64 => l[0],
        i64 => @intFromFloat(std.math.clamp(@round(l[0]), -9223372036854775808.0, 9223371487098961920.0)),
        Rgba => blk: {
            // One vector rounding for the four channels: `@round` on single lanes is a library call.
            const v: @Vector(4, f32) = .{ l[0], l[1], l[2], l[3] };
            const ch: @Vector(4, u8) = @intFromFloat(std.math.clamp(@round(v), @as(@Vector(4, f32), @splat(0)), @as(@Vector(4, f32), @splat(255))));
            break :blk .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
        },
        i32 => @intFromFloat(std.math.clamp(@round(l[0]), -2147483648.0, 2147483520.0)),
        else => blk: {
            _ = comptime floatFields(T);
            var out: T = undefined;
            inline for (@typeInfo(T).@"struct".field_names, 0..) |name, n| @field(out, name) = l[n];
            break :blk out;
        },
    };
}

/// An `f64` or `i64` value as `T`: an i64 is rounded and held to its range.
fn fromWide64(comptime T: type, v: f64) T {
    return if (T == i64) @intFromFloat(std.math.clamp(@round(v), -9223372036854775808.0, 9223372036854774784.0)) else v;
}

const State = enum(u2) { free, active, done };

/// How `step` treats a slot. `fast`: a plain root tween (no curve) that `step` evaluates from its own columns alone, and
/// whose lane 0 is the only one that moves (`f32`, `i32`). `fast_wide`: the same with all four lanes (vectors, colours, or
/// a scalar whose spec has extra lanes). `general`: any other root (a sequence, a punch, a shake, a tween on a curve).
/// `item`: a member of a sequence, which its root evaluates. The two fast modes are the two values with the high bit set.
const Mode = enum(u2) { general, item, fast, fast_wide };

inline fn isFast(mode: Mode) bool {
    return @backingInt(mode) >= @backingInt(Mode.fast);
}

/// `LoopType` in two bits, in the same order.
const LoopBits = enum(u2) { restart, yoyo, incremental, flip };

inline fn loopTypeOf(bits: LoopBits) LoopType {
    return @enumFromInt(@as(u8, @backingInt(bits)));
}

const Flags = packed struct(u8) {
    state: State = .free,
    mode: Mode = .general,
    real_clock: bool = false,
    loop_events: bool = false,
    loop_type: LoopBits = .restart,
};

/// The plain tweens that are running, packed: `step` advances them whole vectors at a time, whatever the order of their
/// slots. A slot's own arrays keep the constants (and the value after the tween stops); while a tween runs, its elapsed time,
/// loop index and value live here. The names are those of `Columns`, so `evalFast` serves both.
const Dense = struct {
    slot_of: []u32,
    elapsed: []f64,
    delay: []f32,
    duration: []f32,
    loops: []u32,
    loop_index: []u32,
    flags: []Flags,
    ease: []Ease,
    from: [4][]f32,
    delta: [4][]f32,
    value: [4][]f32,
};

/// Every field of a slot in its own array (a structure of arrays), allocated once in `init`. The first block is the
/// timing and the value of a tween, which a running plain tween keeps in `dn` instead (its slot holds the constants, and
/// the value again once the tween stops). The second block is what events and the packed tweens need. What only
/// sequences and the other general motions use lives in `g`, a smaller pool that a slot reaches through `gen_of`.
/// `delay`, `duration`, `loops`, `ease`, `kind` and the flags are copies of the spec, which is immutable once a slot is
/// armed.
const Columns = struct {
    // ---- timing and value ----
    elapsed: []f64,
    delay: []f32,
    duration: []f32,
    /// Loop count; 0 for endless (a count is never 0).
    loops: []u32,
    loop_index: []u32,
    generation: []u32,
    flags: []Flags,
    kind: []Kind,
    ease: []Ease,
    /// A tween's start, per lane.
    from: [4][]f32,
    /// A tween's `to - from`; a punch or shake's strength (`to`).
    delta: [4][]f32,
    value: [4][]f32,

    // ---- cold ----
    /// Returned in every event.
    user: []u64,
    /// Roots: holders (`hold`) that need the finished value to stay readable.
    holds: []u16,
    /// Position of a running plain tween in `dn`, else `none`.
    dense_of: []u32,
    /// The slot's place in `g`, else `none` (a plain tween has none).
    gen_of: []u32,
    dn: Dense,
    g: General,

    /// Bytes of every array of a plain slot together (`dn` included), and of a general one.
    const slot_bytes = bytesOf(Columns) - general_slot_bytes;
    const general_slot_bytes = bytesOf(General);

    fn bytesOf(comptime S: type) usize {
        var sum: usize = 0;
        for (@typeInfo(S).@"struct".field_types) |ft| switch (@typeInfo(ft)) {
            .array => |a| sum += a.len * @sizeOf(@typeInfo(a.child).pointer.child),
            .pointer => |p| sum += @sizeOf(p.child),
            .@"struct" => sum += bytesOf(ft),
            else => unreachable,
        };
        return sum;
    }

    comptime {
        std.debug.assert(slot_bytes == 175);
        std.debug.assert(general_slot_bytes == 103);
    }

    fn take(comptime S: type, off: *usize, n: usize, base: ?[*]u8, comptime line: bool) S {
        const E = @typeInfo(S).pointer.child;
        off.* = std.mem.alignForward(usize, off.*, if (line) 64 else @alignOf(E));
        // Sizing pass: nothing is read through the dangling, aligned address.
        const p: [*]E = if (base) |b| @ptrCast(@alignCast(b + off.*)) else @ptrFromInt(@alignOf(E));
        off.* += n * @sizeOf(E);
        return p[0..n];
    }

    /// `n` is the number of plain slots, `gn` that of general ones. `line`: every array starts on a cache line.
    fn carveFields(comptime S: type, n: usize, gn: usize, comptime line: bool, off: *usize, base: ?[*]u8) S {
        var out: S = undefined;
        inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, ft| switch (@typeInfo(ft)) {
            .array => |a| for (&@field(out, name)) |*s| {
                s.* = take(a.child, off, n, base, line);
            },
            .@"struct" => @field(out, name) = carveFields(ft, if (ft == General) gn else n, gn, ft == Dense, off, base),
            else => @field(out, name) = take(ft, off, n, base, line),
        };
        return out;
    }

    /// Carves `n` slots, and `gn` general ones, out of `base`; with no base it only measures.
    fn carve(n: usize, gn: usize, base: ?[*]u8) struct { cols: Columns, bytes: usize } {
        var off: usize = 0;
        const cols = carveFields(Columns, n, gn, false, &off, base);
        return .{ .cols = cols, .bytes = off };
    }

    /// Everything of slot `i` back to its idle value, except the generation.
    fn reset(noalias c: *const Columns, i: usize) void {
        c.elapsed[i] = 0;
        c.delay[i] = 0;
        c.duration[i] = 0;
        c.loops[i] = 1;
        c.loop_index[i] = 0;
        c.flags[i] = .{};
        c.kind[i] = .f32;
        c.ease[i] = .linear;
        for (0..4) |l| {
            c.from[l][i] = 0;
            c.delta[l][i] = 0;
            c.value[l][i] = 0;
        }
        c.user[i] = 0;
        c.holds[i] = 0;
        c.dense_of[i] = none;
        c.gen_of[i] = none;
    }

    /// General slot `g` back to its idle value.
    fn resetGeneral(noalias c: *const Columns, g: usize) void {
        const x = &c.g;
        x.seed[g] = 0;
        x.curve[g] = null;
        x.shape[g] = .tween;
        x.is_seq[g] = false;
        x.width[g] = .one;
        x.timing[g] = .{};
        x.speed[g] = 1;
        x.callback[g] = no_callbacks;
        x.frequency[g] = 0;
        x.damping[g] = 0;
        x.parent[g] = none;
        x.first[g] = none;
        x.last[g] = none;
        x.next[g] = none;
        x.offset[g] = 0;
        x.length[g] = 0;
        x.cursor[g] = 0;
        x.start[g] = 0;
        x.started[g] = false;
        x.reached[g] = false;
    }

    // A plain slot has no general slot and reads as a root tween: no parent, no curve, not a sequence.

    fn parentOf(noalias c: *const Columns, i: usize) u32 {
        const g = c.gen_of[i];
        return if (g == none) none else c.g.parent[g];
    }

    fn isSeq(noalias c: *const Columns, i: usize) bool {
        const g = c.gen_of[i];
        return g != none and c.g.is_seq[g];
    }

    fn shapeOf(noalias c: *const Columns, i: usize) Shape {
        const g = c.gen_of[i];
        return if (g == none) .tween else c.g.shape[g];
    }

    fn curveOf(noalias c: *const Columns, i: usize) ?Curve {
        const g = c.gen_of[i];
        return if (g == none) null else c.g.curve[g];
    }

    fn lanes(noalias c: *const Columns, i: usize) [4]f32 {
        return .{ c.value[0][i], c.value[1][i], c.value[2][i], c.value[3][i] };
    }

    fn passLength(noalias c: *const Columns, i: usize) f64 {
        return if (c.isSeq(i)) c.g.length[c.gen_of[i]] else c.duration[i];
    }

    fn everyLoop(noalias c: *const Columns, i: usize) bool {
        const g = c.gen_of[i];
        return g != none and c.g.timing[g].every_loop;
    }

    /// Delay plus all loops, seconds (the delay once per loop with `delay_every_loop`); infinite for infinite loops and
    /// for a sequence with an endless item.
    fn total(noalias c: *const Columns, i: usize) f64 {
        if (c.loops[i] == 0) return std.math.inf(f64);
        const loops: f64 = @floatFromInt(c.loops[i]);
        if (c.everyLoop(i)) return loops * (@as(f64, c.delay[i]) + c.passLength(i));
        return @as(f64, c.delay[i]) + loops * c.passLength(i);
    }

    /// The pass of root or item `i` at its current `elapsed`, from its own timing.
    fn passNow(noalias c: *const Columns, i: usize, elapsed: f64) Pass {
        const len = c.passLength(i);
        if (std.math.isInf(len)) return endlessPass(c.delay[i], elapsed);
        return passOf(c.delay[i], len, c.loops[i], loopTypeOf(c.flags[i].loop_type), c.everyLoop(i), elapsed);
    }
};

/// What only the general path uses, one entry per general slot: sequences, the items of a sequence, punches, shakes,
/// tweens on a curve and zero-length tweens (see `Config.general_capacity`).
const General = struct {
    /// The slots not in use, the lowest index last.
    free: []u32,
    seed: []u64,
    curve: []?Curve,
    shape: []Shape,
    is_seq: []bool,
    width: []Width,
    timing: []Timing,
    /// Roots: the factor on the clock's dt (`setSpeed`); below zero plays backwards.
    speed: []f32,
    /// Roots: the entry of `Motions.callbacks`, `no_callbacks` for none. It stays set while the motion's last callback
    /// waits to run, so a finished slot is not freed under it.
    callback: []u8,
    frequency: []f32,
    /// Punch and shake: `Options.damping`. Ring: `Options.decay`.
    damping: []f32,
    // Sequence tree: the item list of a sequence, and this slot's place in its parent's list (slots of the main arrays).
    parent: []u32,
    first: []u32,
    last: []u32,
    next: []u32,
    /// Start within the parent sequence, seconds.
    offset: []f64,
    /// Sequence: length of one pass, seconds.
    length: []f64,
    /// Sequence: start time of the item added last (where `join` places the next one).
    cursor: []f64,
    /// `Reading.start`, derived on every evaluation.
    start: []f64,
    /// Whether the timeline has reached this slot: its own pass has started, or a loop of an enclosing sequence later
    /// than the first is running. Derived from the position on every evaluation, so it does not depend on step sizes.
    started: []bool,
    /// Whether the position in the current pass is at or past this slot's start (own delay included).
    reached: []bool,
};

/// What a general slot's timing adds to the loops of `passOf`. When none is set (`simple`), `step` and `evalAt` take a
/// path without the pause, speed, every-loop, flip and endless checks, with the same results.
const Timing = packed struct(u8) {
    /// `Options.delay_every_loop`, with a delay above zero.
    every_loop: bool = false,
    /// `LoopType.flip`.
    flip: bool = false,
    /// A sequence with an endless item: one pass that never ends.
    endless: bool = false,
    /// Roots: `pause`d.
    paused: bool = false,
    /// Roots: a `setSpeed` factor other than 1.
    sped: bool = false,
    _: u3 = 0,

    inline fn simple(t: Timing) bool {
        return @as(u8, @bitCast(t)) == 0;
    }
};

/// Which lanes of a general slot move.
const Width = enum(u8) {
    /// Lane 0 only: lanes 1 to 3 are +0 and stay so (`+0 + +0 * x` is `+0`), so evaluating lane 0 alone gives the same bits.
    one,
    /// All four: a vector, colour or rotation kind, or a scalar whose spec has extra lanes.
    four,
    /// The `f64` and `i64` kinds: one value in f64, kept in lanes 2 and 3 (see `put64`).
    f64,
};

/// Where a loop timeline is at a time: the result of `passOf`.
pub const Pass = struct {
    /// Past the first delay.
    started: bool,
    /// Past the end of the last loop (never for endless loops).
    finished: bool,
    /// The loop in progress, from 0 (the last one once finished).
    index: u32,
    /// Progress through the loop, 0..1, already reversed on a yoyo's odd loops.
    t: f64,
    /// `t` in seconds.
    time: f64,
    /// An odd loop of `LoopType.flip`: the value is `1 - ease(t)`.
    flipped: bool = false,
};

/// The loop arithmetic of every motion: where a timeline of `loops` loops of `duration` seconds (0 for endless), after
/// `delay` (before every loop with `delay_every_loop`), is `elapsed` seconds after it started. A pure function of its
/// arguments, shared with code that plays its own timelines, so they loop the same way as a bank motion.
pub inline fn passOf(delay: f32, duration: f64, loops: u32, loop_type: LoopType, delay_every_loop: bool, elapsed: f64) Pass {
    if (delay_every_loop and delay > 0) return passEveryLoop(delay, duration, loops, loop_type, elapsed);
    const local = elapsed - @as(f64, delay);
    if (local < 0) return .{ .started = false, .finished = false, .index = 0, .t = 0, .time = 0 };
    var index: f64 = 0;
    var frac: f64 = 1;
    var finished = false;
    if (!(duration > 0)) {
        // One instantaneous pass.
        finished = true;
        if (loops != 0) index = @floatFromInt(loops - 1);
    } else {
        const x = local / duration;
        index = @floor(x);
        frac = x - index;
        if (loops != 0 and x >= @as(f64, @floatFromInt(loops))) {
            finished = true;
            index = @floatFromInt(loops - 1);
            frac = 1;
        }
    }
    const idx: u32 = @intFromFloat(@min(index, @as(f64, std.math.maxInt(u32))));
    var t = frac;
    const odd = idx & 1 == 1;
    if (loop_type == .yoyo and odd) t = 1 - t;
    return .{ .started = true, .finished = finished, .index = idx, .t = t, .time = t * duration, .flipped = loop_type == .flip and odd };
}

/// `passOf` with a delay before every loop: loop `k` waits from `k * (delay + duration)` and runs after its delay. While a
/// later loop waits, the pass is at its start (`t` 0, which a yoyo's odd loop shows as 1), as in LitMotion.
fn passEveryLoop(delay: f32, duration: f64, loops: u32, loop_type: LoopType, elapsed: f64) Pass {
    const wait: f64 = delay;
    if (elapsed - wait < 0) return .{ .started = false, .finished = false, .index = 0, .t = 0, .time = 0 };
    const period = wait + duration;
    const x = elapsed / period;
    var index = @floor(x);
    var frac: f64 = 1;
    var finished = false;
    if (loops != 0 and x >= @as(f64, @floatFromInt(loops))) {
        finished = true;
        index = @floatFromInt(loops - 1);
    } else {
        const within = elapsed - index * period - wait;
        frac = if (within < 0) 0 else if (duration > 0) @min(within / duration, 1) else 1;
    }
    const idx: u32 = @intFromFloat(@min(index, @as(f64, std.math.maxInt(u32))));
    var t = frac;
    const odd = idx & 1 == 1;
    if (loop_type == .yoyo and odd) t = 1 - t;
    return .{ .started = true, .finished = finished, .index = idx, .t = t, .time = t * duration, .flipped = loop_type == .flip and odd };
}

/// The pass of a sequence that holds an endless item: one pass that never ends, its time the time since the delay.
fn endlessPass(delay: f32, elapsed: f64) Pass {
    const local = elapsed - @as(f64, delay);
    if (local < 0) return .{ .started = false, .finished = false, .index = 0, .t = 0, .time = 0 };
    return .{ .started = true, .finished = false, .index = 0, .t = 0, .time = local };
}

inline fn easeProgress(ease: Ease, t: f32) f32 {
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    // `evaluate(.linear, t)` is `t`; skipping the call keeps the common case short.
    if (ease == .linear) return t;
    return motion.evaluate(ease, t);
}

/// Linear fade to zero at the end of a loop, times the optional exponential damping.
fn envelope(t: f32, damping: f32) f32 {
    const fade = 1 - std.math.clamp(t, 0, 1);
    // `pow(e, x)` from `gk_numeric.dmath`: the platform `exp` is not bit-identical across targets.
    return if (damping > 0) fade * @as(f32, @floatCast(dmath.pow64(std.math.e, -@as(f64, damping) * t))) else fade;
}

/// Evaluates a fast slot at `elapsed` (`fl` is its flags); touches only its own columns, and lanes 1 to 3 only when the
/// slot is wide. `c` is `Columns` or `Dense`. The vector step in `passDense` does the same arithmetic for several slots at once and must give the
/// same bits.
inline fn evalFast(noalias c: anytype, i: usize, fl: Flags, elapsed: f64) Pass {
    // A fast slot never flips nor waits before every loop.
    const p = passOf(c.delay[i], c.duration[i], c.loops[i], if (fl.loop_type == .yoyo) .yoyo else .restart, false, elapsed);
    const wide = fl.mode == .fast_wide;
    if (!p.started) {
        c.value[0][i] = c.from[0][i];
        if (wide) for (1..4) |l| {
            c.value[l][i] = c.from[l][i];
        };
        return p;
    }
    const e = easeProgress(c.ease[i], @floatCast(p.t));
    const k: f32 = if (fl.loop_type == .incremental) @floatFromInt(p.index) else 0;
    c.value[0][i] = c.from[0][i] + c.delta[0][i] * (e + k);
    if (wide) for (1..4) |l| {
        c.value[l][i] = c.from[l][i] + c.delta[l][i] * (e + k);
    };
    return p;
}

/// `g` is the general slot of `i`.
fn evalLeaf(noalias c: *const Columns, i: usize, g: usize, p: Pass) void {
    switch (c.g.width[g]) {
        .one => evalLanes(1, c, i, g, p),
        .four => evalLanes(4, c, i, g, p),
        .f64 => evalWide64(c, i, g, p),
    }
}

/// The weight of a punch at `t` (0 to 1 through the loop).
inline fn punchAt(c: *const Columns, g: usize, t: f32) f32 {
    return dmath.sin(std.math.tau * c.g.frequency[g] * t) * envelope(t, c.g.damping[g]);
}

/// The weight of a ring in pass `p`: `wobble` at `p.time` seconds into the loop, and 0 once the pass is finished, so a
/// ring ends at rest whatever its frequency (as a punch and a shake do by their fade).
inline fn ringAt(c: *const Columns, g: usize, p: Pass) f32 {
    if (p.finished) return 0;
    return motion.wobble(@floatCast(p.time), c.g.frequency[g], c.g.damping[g]);
}

/// The ease progress of a tween in pass `p`, flipped on a flip loop's odd loops, plus the loop index of an incremental one.
inline fn tweenAt(c: *const Columns, i: usize, g: usize, p: Pass) f32 {
    const t: f32 = @floatCast(p.t);
    var e = if (c.g.curve[g]) |cv| @call(.always_inline, Curve.evaluate, .{ cv, t }) else easeProgress(c.ease[i], t);
    if (p.flipped) e = 1 - e;
    const k: f32 = if (c.flags[i].loop_type == .incremental) @floatFromInt(p.index) else 0;
    return e + k;
}

// The f64 of the `f64` and `i64` kinds lives in lanes 2 and 3 of `from`, `delta` and `value`, as two 32-bit halves read
// and written as integers, so no float operation ever sees them. Lane 0 holds the value rounded to f32.

fn put64(lanes: [4][]f32, i: usize, v: f64) void {
    const bits: u64 = @bitCast(v);
    @as([*]u32, @ptrCast(lanes[2].ptr))[i] = @truncate(bits);
    @as([*]u32, @ptrCast(lanes[3].ptr))[i] = @truncate(bits >> 32);
}

fn get64(lanes: [4][]f32, i: usize) f64 {
    const lo: u64 = @as([*]const u32, @ptrCast(lanes[2].ptr))[i];
    const hi: u64 = @as([*]const u32, @ptrCast(lanes[3].ptr))[i];
    return @bitCast(lo | hi << 32);
}

/// `evalLanes` for the `f64` and `i64` kinds: the same weights, applied in f64. Kept out of line, so the common kinds'
/// evaluation stays short.
noinline fn evalWide64(noalias c: *const Columns, i: usize, g: usize, p: Pass) void {
    const from = get64(c.from, i);
    const delta = get64(c.delta, i);
    const v = if (!p.started) from else switch (c.g.shape[g]) {
        .tween => from + delta * @as(f64, tweenAt(c, i, g, p)),
        .punch => from + delta * @as(f64, punchAt(c, g, @floatCast(p.t))),
        .ring => from + delta * @as(f64, ringAt(c, g, p)),
        .shake => blk: {
            const sample: u64 = @intFromFloat(@min(@floor(p.time * @as(f64, c.g.frequency[g])), 1e18));
            var rng = Rng.init(c.g.seed[g] ^ (sample *% 0x9e3779b97f4a7c15));
            const noise = rng.float01() * 2 - 1;
            break :blk from + delta * @as(f64, noise * envelope(@floatCast(p.t), c.g.damping[g]));
        },
    };
    put64(c.value, i, v);
    c.value[0][i] = @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
}

/// `lanes` is 4 or 1; one lane is enough while the other three are +0.
inline fn evalLanes(comptime lanes: usize, noalias c: *const Columns, i: usize, g: usize, p: Pass) void {
    if (!p.started) {
        inline for (0..lanes) |l| c.value[l][i] = c.from[l][i];
        return;
    }
    const t: f32 = @floatCast(p.t);
    switch (c.g.shape[g]) {
        .tween => {
            const ek = tweenAt(c, i, g, p);
            inline for (0..lanes) |l| c.value[l][i] = c.from[l][i] + c.delta[l][i] * ek;
        },
        .punch => {
            const w = punchAt(c, g, t);
            inline for (0..lanes) |l| c.value[l][i] = c.from[l][i] + c.delta[l][i] * w;
        },
        .ring => {
            const w = ringAt(c, g, p);
            inline for (0..lanes) |l| c.value[l][i] = c.from[l][i] + c.delta[l][i] * w;
        },
        .shake => {
            const env = envelope(t, c.g.damping[g]);
            const sample: u64 = @intFromFloat(@min(@floor(p.time * @as(f64, c.g.frequency[g])), 1e18));
            var rng = Rng.init(c.g.seed[g] ^ (sample *% 0x9e3779b97f4a7c15));
            inline for (0..lanes) |l| {
                const noise = rng.float01() * 2 - 1;
                c.value[l][i] = c.from[l][i] + c.delta[l][i] * noise * env;
            }
        },
    }
}

// ---- the vector step ---------------------------------------------------------------------------------------------

/// Tweens `step` takes at a time on the vector path: one vector of f32 (4 on NEON and SSE, 8 on AVX2). The f64 pass maths
/// then takes two registers on AVX2 and four on NEON. A root file that declares `pub const gk_motion_lanes` sets it (the
/// tests use 4 to run the narrow path on a wider machine).
const W = if (@hasDecl(root, "gk_motion_lanes")) root.gk_motion_lanes else std.math.clamp(std.simd.suggestVectorLength(f32) orelse 4, 4, 8);

/// Whether `step` uses vectors at all. 32-bit ARM does not: its NEON flushes subnormal f32 values to zero in vector
/// arithmetic, so the vector pass would not give the bits of the scalar one.
const use_vectors = switch (builtin.cpu.arch) {
    .arm, .armeb, .thumb, .thumbeb => false,
    else => true,
};
const VF = @Vector(W, f32);
const VD = @Vector(W, f64);
const VU = @Vector(W, u32);
const VB = @Vector(W, bool);
const V8 = @Vector(W, u8);
const Bits = @Int(.unsigned, W);
const all_lanes: Bits = std.math.maxInt(Bits);

// Bit patterns of `Flags`, for testing the flag bytes of a vector of tweens without unpacking them.
const mode_mask: u8 = 3 << @bitOffsetOf(Flags, "mode");
const wide_bits: u8 = @as(u8, @backingInt(Mode.fast_wide)) << @bitOffsetOf(Flags, "mode");
const real_bit: u8 = 1 << @bitOffsetOf(Flags, "real_clock");
const loop_mask: u8 = 3 << @bitOffsetOf(Flags, "loop_type");
const yoyo_bits: u8 = @as(u8, @backingInt(LoopBits.yoyo)) << @bitOffsetOf(Flags, "loop_type");
const incr_bits: u8 = @as(u8, @backingInt(LoopBits.incremental)) << @bitOffsetOf(Flags, "loop_type");

/// `easeProgress` for a whole vector of one ease, bit for bit (`motion.evaluateVec`, with the clamps of `easeProgress`).
/// Lanes that are not this ease's hold other values, some outside 0 to 1: their results are discarded by the caller.
inline fn clampedVec(comptime ease: Ease, t: VF) VF {
    const zero: VF = @splat(0);
    const one: VF = @splat(1);
    return @select(f32, t <= zero, zero, @select(f32, t >= one, one, motion.evaluateVec(ease, W, t)));
}

fn vectorEase(comptime ease: Ease) *const fn (VF) VF {
    return &struct {
        noinline fn f(t: VF) VF {
            return clampedVec(ease, t);
        }
    }.f;
}

const EaseKind = enum(u8) {
    /// Evaluated one tween at a time: the linear ease needs nothing, and `custom_curve` or a value that is not a named
    /// ease goes through `easeProgress`.
    scalar,
    /// Polynomials, circles, back and bounce: evaluated in place.
    cheap,
    /// The sine, exponential and elastic eases: a vector of `dmath` work, called as a function and only worth it from
    /// `min_costly_lanes` lanes of the same ease.
    costly,
};

fn kindOfEase(ease: Ease) EaseKind {
    return switch (ease) {
        .linear, .custom_curve => .scalar,
        .in_sine, .out_sine, .in_out_sine, .in_expo, .out_expo, .in_out_expo, .in_elastic, .out_elastic, .in_out_elastic => .costly,
        else => .cheap,
    };
}

/// By the value of an `Ease`.
const ease_kind = blk: {
    var table: [256]EaseKind = @splat(.scalar);
    for (std.enums.values(Ease)) |ease| table[@backingInt(ease)] = kindOfEase(ease);
    break :blk table;
};

/// The named eases of a kind.
fn easesOf(comptime kind: EaseKind) []const Ease {
    comptime {
        var list: [std.enums.values(Ease).len]Ease = undefined;
        var n: usize = 0;
        for (std.enums.values(Ease)) |ease| if (kindOfEase(ease) == kind) {
            list[n] = ease;
            n += 1;
        };
        const done = list[0..n].*;
        return &done;
    }
}

/// Fewer lanes than this of a costly ease are evaluated one by one.
const min_costly_lanes: u32 = 3;

/// By the value of an `Ease`: the vector function of a costly one.
const ease_vector = blk: {
    var table: [256]?*const fn (VF) VF = @splat(null);
    @setEvalBranchQuota(10_000);
    for (std.enums.values(Ease)) |ease| {
        if (ease_kind[@backingInt(ease)] == .costly) table[@backingInt(ease)] = vectorEase(ease);
    }
    break :blk table;
};

inline fn load(comptime T: type, s: []const T, base: usize) @Vector(W, T) {
    const a: [W]T = s[base..][0..W].*;
    return a;
}

inline fn storeMasked(comptime T: type, dst: []T, base: usize, mask: VB, full: bool, v: @Vector(W, T)) void {
    if (!full) {
        const old = load(T, dst, base);
        dst[base..][0..W].* = @select(T, mask, v, old);
    } else dst[base..][0..W].* = v;
}

inline fn splat(comptime T: type, x: T) @Vector(W, T) {
    return @splat(x);
}

inline fn bitsOf(m: VB) Bits {
    return @bitCast(m);
}

/// Evaluates slot `i` (and its items) `elapsed` seconds after its own start and returns the pass it is in.
/// `later` is true inside a loop of an enclosing sequence after its first: every item was reached in the first one.
/// `base` is the root-timeline time at which the enclosing sequence's current pass began (0 for a root).
fn evalAt(noalias c: *const Columns, i: u32, elapsed: f64, later: bool, base: f64) Pass {
    c.elapsed[i] = elapsed;
    const fl = c.flags[i];
    if (isFast(fl.mode)) return evalFast(c, i, fl, elapsed);
    // Every slot that is not fast has a general one.
    const g = c.gen_of[i];
    std.debug.assert(g != none);
    const x = &c.g;
    const seq = x.is_seq[g];
    const len = if (seq) x.length[g] else c.duration[i];
    const tm = x.timing[g];
    // Without anything in `tm` the pass needs neither the every-loop nor the flip arithmetic. `passOf` gets `restart` for
    // `incremental`, which it treats the same.
    const p = if (tm.simple())
        passOf(c.delay[i], len, c.loops[i], if (fl.loop_type == .yoyo) .yoyo else .restart, false, elapsed)
    else if (tm.endless)
        endlessPass(c.delay[i], elapsed)
    else
        passOf(c.delay[i], len, c.loops[i], loopTypeOf(fl.loop_type), tm.every_loop, elapsed);
    // A root that is not a sequence derives these from its delay and time, like a fast slot (`read`).
    if (seq or fl.mode == .item) {
        x.started[g] = p.started or later;
        x.reached[g] = p.started;
        x.start[g] = base + x.offset[g] + @as(f64, c.delay[i]);
    }
    if (seq) {
        var ch = x.first[g];
        const inner = later or (p.started and p.index > 0);
        const loop: f64 = @floatFromInt(p.index);
        const origin = if (tm.endless) x.start[g] else if (tm.every_loop) x.start[g] + loop * (@as(f64, c.delay[i]) + x.length[g]) else x.start[g] + loop * x.length[g];
        // A sequence that has not started shows every item before its start.
        while (ch != none) : (ch = x.next[c.gen_of[ch]]) _ = evalAt(c, ch, if (p.started) p.time - x.offset[c.gen_of[ch]] else -1, inner, origin);
    } else evalLeaf(c, i, g, p);
    return p;
}

const Walk = struct {
    flags: []Flags,
    elapsed: []f64,
    loops: []u32,
    loop_index: []u32,
    gen_of: []u32,
    /// By general slot.
    is_seq: []bool,
    length: []f64,
    timing: []Timing,
    speed: []f32,
    inline fn of(c: *const Columns) Walk {
        return .{ .flags = c.flags, .elapsed = c.elapsed, .loops = c.loops, .loop_index = c.loop_index, .gen_of = c.gen_of, .is_seq = c.g.is_seq, .length = c.g.length, .timing = c.g.timing, .speed = c.g.speed };
    }
};

/// A motion with callbacks: one entry of `Motions.callbacks`.
const CallbackEntry = struct {
    /// The motion's slot, `none` for a free entry.
    slot: u32 = none,
    generation: u32 = 0,
    on_complete: ?Callback = null,
    on_loop: ?Callback = null,
    on_cancel: ?Callback = null,
    /// Its last event is queued in `due`: the entry is freed once that callback has run.
    closing: bool = false,
};

/// A callback to run at the end of `step`.
const Due = struct {
    callback: Callback,
    event: Event,
    /// The entry to free after the call (its motion's last event), or `none`.
    entry: u32,
};

inline fn denseLanes(d: *const Dense, k: usize) [4]f32 {
    return .{ d.value[0][k], d.value[1][k], d.value[2][k], d.value[3][k] };
}

pub const Motions = struct {
    /// One array per field of a slot (see `Columns`), carved out of `mem`.
    col: Columns,
    /// The one allocation behind `col`.
    mem: []align(64) u8,
    free: []u32,
    free_len: u32,
    /// Free general slots are `col.g.free[0..gfree_len]`.
    gfree_len: u32,
    /// Slots at and above this index have never been in use since the last time `step` saw them free: `step` stops there.
    high: u32 = 0,
    /// Running plain tweens, packed in `col.dn`.
    dense_len: u32 = 0,
    /// One bit per slot, four sets (`gen_off` and so on): active general roots, finished slots to free, and, inside a step
    /// only, plain tweens that finished or started a later loop with events.
    bits: []u64,
    events: []Event,
    event_head: u32 = 0,
    event_len: u32 = 0,
    events_dropped: u64 = 0,
    /// Motions with callbacks; `callbacks_used` of them are taken.
    callbacks: []CallbackEntry,
    callbacks_used: u32 = 0,
    /// Callbacks waiting for the end of `step`, a ring of `2 * callbacks.len`: at most one loop event per entry from one
    /// step, plus one last event per entry, which keeps the entry until it has run.
    due: []Due,
    due_head: u32 = 0,
    due_len: u32 = 0,
    /// Set while callbacks run: `step` and `deinit` must not be called from a callback.
    in_callbacks: bool = false,
    rng: Rng,
    /// Set by the first `hold`: the address the bank has been used at. Owners that keep a pointer to the bank (the UI
    /// binding) need it not to move; a later `hold` on a moved bank asserts.
    anchor: ?*const Motions = null,
    /// `Options.debug_name` by slot; empty without `Config.debug_names`.
    names: []DebugName = &.{},

    pub fn init(gpa: std.mem.Allocator, config: Config) std.mem.Allocator.Error!Motions {
        const n: usize = config.capacity;
        // A quarter of the capacity, rounded up, unless the caller says otherwise.
        const gn: usize = @min(config.general_capacity orelse config.capacity / 4 + @intFromBool(config.capacity % 4 != 0), config.capacity);
        const mem = try gpa.alignedAlloc(u8, .@"64", Columns.carve(n, gn, null).bytes);
        errdefer gpa.free(mem);
        const free = try gpa.alloc(u32, n);
        errdefer gpa.free(free);
        const bits = try gpa.alloc(u64, 4 * ((n + 63) / 64));
        errdefer gpa.free(bits);
        @memset(bits, 0);
        const events = try gpa.alloc(Event, config.event_capacity);
        errdefer gpa.free(events);
        const callbacks = try gpa.alloc(CallbackEntry, @min(config.callback_capacity, no_callbacks));
        errdefer gpa.free(callbacks);
        @memset(callbacks, .{});
        const due = try gpa.alloc(Due, 2 * callbacks.len);
        errdefer gpa.free(due);
        const names: []DebugName = if (config.debug_names) try gpa.alloc(DebugName, n) else &.{};
        @memset(names, .{});
        const col = Columns.carve(n, gn, mem.ptr).cols;
        @memset(col.generation, 1);
        for (0..n) |i| col.reset(i);
        for (0..gn) |g| col.resetGeneral(g);
        // The lowest index is handed out first.
        for (free, 0..) |*f, i| f.* = @intCast(config.capacity - 1 - i);
        for (col.g.free, 0..) |*f, g| f.* = @intCast(gn - 1 - g);
        return .{ .col = col, .mem = mem, .free = free, .free_len = config.capacity, .gfree_len = @intCast(gn), .bits = bits, .events = events, .callbacks = callbacks, .due = due, .rng = Rng.init(config.seed), .names = names };
    }

    pub fn deinit(m: *Motions, gpa: std.mem.Allocator) void {
        std.debug.assert(!m.in_callbacks); // not from a callback
        gpa.free(m.mem);
        gpa.free(m.free);
        gpa.free(m.bits);
        gpa.free(m.events);
        gpa.free(m.callbacks);
        gpa.free(m.due);
        gpa.free(m.names);
        m.* = undefined;
    }

    pub fn capacity(m: *const Motions) u32 {
        return @intCast(m.col.flags.len);
    }

    /// Slots in use, children of sequences and finished-but-unread motions included.
    pub fn used(m: *const Motions) u32 {
        return m.capacity() - m.free_len;
    }

    /// Slots of the general pool: the most sequences and general motions (see `Config.general_capacity`) that can run
    /// at once.
    pub fn generalCapacity(m: *const Motions) u32 {
        return @intCast(m.col.g.free.len);
    }

    /// General slots in use, finished-but-unread ones included.
    pub fn generalUsed(m: *const Motions) u32 {
        return m.generalCapacity() - m.gfree_len;
    }

    // ---- starting ------------------------------------------------------------------------------------------------

    /// Starts a motion; it first advances on the next `step`. `error.CapacityExceeded` when no slot is free (or no
    /// callback entry, for a motion with callbacks).
    pub fn start(m: *Motions, spec: Spec) Error!Handle {
        try validate(spec, false);
        if (spec.opt.hasCallbacks() and m.callbacks_used == m.callbacks.len) return error.CapacityExceeded;
        const s = try m.alloc(!plainTween(spec));
        m.arm(s, spec, false, false);
        return m.handleOf(s.i);
    }

    /// Starts an empty sequence. Fill it with `append`, `join` and `insert` before its first step. `Options.delay`,
    /// `delay_every_loop`, `loops`, `loop_type` (restart or yoyo), `clock`, `user`, `loop_events` and the callbacks
    /// apply to the whole timeline.
    pub fn sequence(m: *Motions, opt: Options) Error!Handle {
        const spec: Spec = .{ .opt = opt };
        try validate(spec, true);
        if (opt.loop_type == .incremental or opt.loop_type == .flip) return error.InvalidArgument;
        if (opt.hasCallbacks() and m.callbacks_used == m.callbacks.len) return error.CapacityExceeded;
        const s = try m.alloc(true);
        m.arm(s, spec, true, false);
        return m.handleOf(s.i);
    }

    /// Adds a motion to `seq` and returns its handle (read its value with `read` or `get`). An item takes its timing from
    /// the sequence: its own `clock`, `user`, `loop_events` and callbacks are `error.InvalidArgument`. An item may loop
    /// endlessly: the sequence then never ends (it can still be cancelled), and nothing can be appended after it.
    pub fn add(m: *Motions, seq: Handle, at: Placement, spec: Spec) Error!Handle {
        const parent = try m.openSequence(seq);
        try validate(spec, false);
        if (!plainItem(spec.opt)) return error.InvalidArgument;
        const start_time = try m.placement(parent, at);
        const s = try m.alloc(true);
        m.arm(s, spec, false, true);
        m.adopt(parent, s.i, start_time);
        return m.handleOf(s.i);
    }

    pub fn append(m: *Motions, seq: Handle, spec: Spec) Error!Handle {
        return m.add(seq, .append, spec);
    }

    pub fn join(m: *Motions, seq: Handle, spec: Spec) Error!Handle {
        return m.add(seq, .join, spec);
    }

    pub fn insert(m: *Motions, seq: Handle, at: f32, spec: Spec) Error!Handle {
        return m.add(seq, .{ .insert = at }, spec);
    }

    /// Adds `seconds` of nothing at the end of `seq`: the next `append` starts after the gap, and a sequence that ends on
    /// one waits it out before it completes or loops. Like an item, the gap is where the next `join` starts.
    pub fn appendInterval(m: *Motions, seq: Handle, seconds: f32) Error!void {
        const parent = try m.openSequence(seq);
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidArgument;
        const x = &m.col.g;
        const g = m.col.gen_of[parent];
        if (!std.math.isFinite(x.length[g])) return error.InvalidArgument;
        x.cursor[g] = x.length[g];
        x.length[g] += seconds;
    }

    /// Nests a built sequence (`child`, from `sequence`) into `seq`. `child` must be a top-level sequence that has not
    /// started and has finite loops and the default `clock`, `user` and `loop_events` (the outer sequence owns them);
    /// `seq` takes over its control, and its handle then only reads.
    pub fn addSequence(m: *Motions, seq: Handle, at: Placement, child: Handle) Error!void {
        const c = &m.col;
        const parent = try m.openSequence(seq);
        const ci = m.slotIndex(child) orelse return error.InvalidHandle;
        if (!c.isSeq(ci) or c.flags[ci].state != .active or c.parentOf(ci) != none or ci == parent) return error.InvalidHandle;
        if (c.g.started[c.gen_of[ci]] or c.elapsed[ci] != 0) return error.SequenceStarted;
        const fl = c.flags[ci];
        if (c.loops[ci] == 0 or fl.real_clock or c.user[ci] != 0 or fl.loop_events or m.callbackEntry(ci) != null) return error.InvalidArgument;
        var up: u32 = parent;
        while (up != none) : (up = c.parentOf(up)) if (up == ci) return error.InvalidArgument;
        const start_time = try m.placement(parent, at);
        // The child's holders (bound items) now hold the timeline it became part of.
        const holds = std.math.add(u16, c.holds[parent], c.holds[ci]) catch return error.InvalidArgument;
        c.holds[parent] = holds;
        c.holds[ci] = 0;
        m.adopt(parent, ci, start_time);
    }

    // ---- control -------------------------------------------------------------------------------------------------

    /// Whether the motion or sequence (or the sequence that owns this item) is still running.
    pub fn isActive(m: *const Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        return m.col.flags[m.rootOf(i)].state == .active;
    }

    /// Stops a running motion or sequence without finishing it; its handle goes stale at once and a `cancelled` event
    /// is queued. Returns false for a stale handle, a finished motion or an item inside a sequence.
    pub fn cancel(m: *Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        if (m.col.flags[i].state != .active or m.col.parentOf(i) != none) return false;
        m.push(.cancelled, i);
        m.release(i);
        return true;
    }

    /// Jumps to the end (the value of the last loop's end) and queues `completed`. The handle stays readable until the
    /// next step. Returns false for a stale or finished handle, an item inside a sequence, infinite loops, or a sequence
    /// with an endless item.
    pub fn complete(m: *Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        const c = &m.col;
        if (c.flags[i].state != .active or c.parentOf(i) != none or !std.math.isFinite(c.total(i))) return false;
        m.finishAt(i, c.total(i));
        return true;
    }

    // ---- playback ------------------------------------------------------------------------------------------------
    //
    // On a root motion or sequence (a plain motion is its own root); an item of a sequence is `error.InvalidHandle`, as
    // is a finished motion. A plain tween that is paused or given another speed moves to the general pool (it then
    // takes a general slot, so this can be `error.CapacityExceeded`), which keeps the packed path of the others as it is.

    /// Stops the motion where it is until `unpause`: `step` no longer advances it, and it stays `isActive`.
    pub fn pause(m: *Motions, h: Handle) Error!void {
        const i = try m.rootSlot(h);
        const g = try m.generalOf(i);
        m.col.g.timing[g].paused = true;
    }

    /// Lets a paused motion run again from where it stopped. A motion that is not paused is left as it is.
    pub fn unpause(m: *Motions, h: Handle) Error!void {
        const i = try m.rootSlot(h);
        const g = m.col.gen_of[i];
        if (g != none) m.col.g.timing[g].paused = false;
    }

    /// Whether the root motion or sequence of `h` is paused; false for a stale handle.
    pub fn isPaused(m: *const Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        const g = m.col.gen_of[m.rootOf(i)];
        return g != none and m.col.g.timing[g].paused;
    }

    /// Multiplies the dt the motion advances by on each `step`: 2 runs twice as fast, 0 holds it (like `pause`), a
    /// negative factor plays it backwards. Played backwards, it shows its earlier values loop by loop, reports no `loop`
    /// events, and once it reaches time zero it stops there (on its start value) and reports `completed`. Forwards again,
    /// it reports `loop` events as it enters later loops.
    pub fn setSpeed(m: *Motions, h: Handle, factor: f32) Error!void {
        if (!std.math.isFinite(factor)) return error.InvalidArgument;
        const i = try m.rootSlot(h);
        const g = m.col.gen_of[i];
        // A plain tween at the default speed stays where it is.
        if (g == none and factor == 1) return;
        const gs = try m.generalOf(i);
        m.col.g.speed[gs] = factor;
        m.col.g.timing[gs].sped = factor != 1;
    }

    /// The factor of `setSpeed` (1 unless set); null for a stale handle or an item.
    pub fn speed(m: *const Motions, h: Handle) ?f32 {
        const i = m.rootOnly(h) orelse return null;
        const g = m.col.gen_of[i];
        return if (g == none) 1 else m.col.g.speed[g];
    }

    /// Moves the motion to `seconds` after its start (its delay included) and shows the values of that time at once.
    /// Reports no events, except that a time at or past the end completes the motion (`completed`, as `complete` does).
    /// The motion goes on from there at the next `step`, paused or not as it was. `error.InvalidArgument` for a negative
    /// or non-finite time.
    pub fn seek(m: *Motions, h: Handle, seconds: f64) Error!void {
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidArgument;
        const i = try m.rootSlot(h);
        const c = &m.col;
        const end = c.total(i);
        if (seconds >= end) return m.finishAt(i, end);
        const k = c.dense_of[i];
        if (k != none) {
            const d = &c.dn;
            d.elapsed[k] = seconds;
            d.loop_index[k] = evalFast(d, k, d.flags[k], seconds).index;
        } else {
            c.loop_index[i] = evalAt(c, i, seconds, false, 0).index;
        }
    }

    /// Seconds since the motion started, its delay included: the time `seek` takes. Null for a stale handle or an item.
    pub fn time(m: *const Motions, h: Handle) ?f64 {
        const i = m.rootOnly(h) orelse return null;
        const k = m.col.dense_of[i];
        return if (k != none) m.col.dn.elapsed[k] else m.col.elapsed[i];
    }

    /// Seconds of one loop: the duration of a motion, the length of a sequence's timeline (infinite with an endless
    /// item). Also for an item. Null for a stale handle.
    pub fn duration(m: *const Motions, h: Handle) ?f64 {
        const i = m.slotIndex(h) orelse return null;
        return m.col.passLength(i);
    }

    /// Seconds from the start to the end: the delay (every loop's with `delay_every_loop`) and every loop. Infinite for
    /// endless loops. Also for an item. Null for a stale handle.
    pub fn totalDuration(m: *const Motions, h: Handle) ?f64 {
        const i = m.slotIndex(h) orelse return null;
        return m.col.total(i);
    }

    /// Loops finished so far: 0 during the first, the loop count once the motion has completed. Null for a stale handle
    /// or an item.
    pub fn completedLoops(m: *const Motions, h: Handle) ?u32 {
        const i = m.rootOnly(h) orelse return null;
        const t = m.time(h).?;
        const p = m.col.passNow(i, t);
        if (p.finished) return m.col.loops[i];
        return if (p.started) p.index else 0;
    }

    /// Like `cancel`, for the whole timeline an item belongs to (a plain motion is its own timeline). Used when the owner
    /// of the item goes away.
    pub fn cancelRoot(m: *Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        return m.cancel(m.handleOf(m.rootOf(i)));
    }

    /// Like `complete`, for the whole timeline an item belongs to. False for endless loops and finished timelines.
    pub fn completeRoot(m: *Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        return m.complete(m.handleOf(m.rootOf(i)));
    }

    /// Keeps the finished timeline of `h` (its slot and final values) from being freed by `step` or by a start that
    /// needs room, until `unhold`. For an owner that must read the final value after the step that finished it, such as
    /// the UI binding, which keeps a pointer to the bank: the bank must keep its address and outlive the holder. Holds count; a hold on a running timeline just waits. A cancelled timeline loses its holds.
    pub fn hold(m: *Motions, h: Handle) bool {
        std.debug.assert(m.anchor == null or m.anchor == m); // a bank that has holders must not move
        m.anchor = m;
        const i = m.slotIndex(h) orelse return false;
        const holds = &m.col.holds[m.rootOf(i)];
        if (holds.* == std.math.maxInt(u16)) return false;
        holds.* += 1;
        return true;
    }

    /// Releases one `hold`. The timeline is freed by the next `step` once nothing holds it.
    pub fn unhold(m: *Motions, h: Handle) void {
        _ = m.unholdCount(h);
    }

    /// `unhold` for an owner that also ends the timeline with its last hold: when nothing holds the timeline any more
    /// and it is still running, it is cancelled (`cancelled` event). A timeline another holder still has is left alone.
    /// Returns whether it was cancelled.
    pub fn releaseHold(m: *Motions, h: Handle) bool {
        const left = m.unholdCount(h) orelse return false;
        return left == 0 and m.cancelRoot(h);
    }

    /// Drops one hold and returns how many are left; null for a stale handle.
    fn unholdCount(m: *Motions, h: Handle) ?u16 {
        const i = m.slotIndex(h) orelse return null;
        const holds = &m.col.holds[m.rootOf(i)];
        std.debug.assert(holds.* != 0); // every unhold pairs with a hold
        if (holds.* != 0) holds.* -= 1;
        return holds.*;
    }

    /// Whether `a` and `b` are items of the same sequence.
    pub fn sameSequence(m: *const Motions, a: Handle, b: Handle) bool {
        const ia = m.slotIndex(a) orelse return false;
        const ib = m.slotIndex(b) orelse return false;
        const ra = m.rootOf(ia);
        return ra == m.rootOf(ib) and m.col.isSeq(ra) and ia != ra and ib != ra;
    }

    /// Seconds in one pass from the start of the root timeline to the place of `h` in it: the offsets along the way plus
    /// the delay of every enclosing sequence, the root's included. The delay of `h` itself is not counted (see
    /// `timelineStart`).
    pub fn timelineOffset(m: *const Motions, h: Handle) ?f64 {
        const c = &m.col;
        var at = m.slotIndex(h) orelse return null;
        var sum: f64 = 0;
        while (c.parentOf(at) != none) : (at = c.parentOf(at)) sum += c.g.offset[c.gen_of[at]] + @as(f64, c.delay[c.parentOf(at)]);
        return sum;
    }

    /// `timelineOffset` plus the item's own delay: when, in the first pass of every enclosing sequence, `h` begins to
    /// move. `Reading.start` is the same time for the current loops.
    pub fn timelineStart(m: *const Motions, h: Handle) ?f64 {
        const i = m.slotIndex(h) orelse return null;
        return (m.timelineOffset(h) orelse return null) + @as(f64, m.col.delay[i]);
    }

    /// Current reading of a motion or of an item inside a sequence; null for a stale handle or a sequence itself.
    pub fn read(m: *const Motions, h: Handle) ?Reading {
        const i = m.slotIndex(h) orelse return null;
        const c = &m.col;
        const fl = c.flags[i];
        if (fl.mode != .item) {
            if (c.isSeq(i)) return null;
            // A root tween keeps no derived state: it is reached once its delay is over, and starts at its delay. The `0.0 +`
            // is the root's base and offset in `evalAt`: it turns a delay of -0.0 into +0.0, as for every other slot.
            const delay: f64 = c.delay[i];
            const k = c.dense_of[i];
            const elapsed = if (k != none) c.dn.elapsed[k] else c.elapsed[i];
            const reached = !(elapsed - delay < 0);
            const phase: Phase = if (fl.state == .done) .settled else if (!reached) .pending else .running;
            return .{ .kind = c.kind[i], .phase = phase, .reached = reached, .start = 0.0 + delay, .lanes = if (k != none) denseLanes(&c.dn, k) else m.valueLanes(i) };
        }
        const g = c.gen_of[i];
        const phase: Phase = if (c.flags[m.rootOf(i)].state == .done) .settled else if (!c.g.started[g]) .pending else .running;
        return .{ .kind = c.kind[i], .phase = phase, .reached = c.g.reached[g], .start = c.g.start[g], .lanes = m.valueLanes(i) };
    }

    /// The value lanes of slot `i`; for the `f64` and `i64` kinds the value rounded to f32 alone.
    inline fn valueLanes(m: *const Motions, i: u32) [4]f32 {
        const c = &m.col;
        const g = c.gen_of[i];
        if (g != none and c.g.width[g] == .f64) return .{ c.value[0][i], 0, 0, 0 };
        return c.lanes(i);
    }

    /// The value a motion or an item of a sequence ends on, computed from its spec: a tween's value at the end of its last
    /// pass (a yoyo with an even count ends on `from`, an incremental one on `to` plus `count - 1` steps, a curve at its
    /// own value for 1), a punch or shake's origin. Null for a stale handle, a sequence, a motion that loops endlessly, and
    /// an item of a sequence that loops (it has no single end value).
    pub fn endLanes(m: *const Motions, h: Handle) ?[4]f32 {
        const i = m.slotIndex(h) orelse return null;
        const c = &m.col;
        if (c.isSeq(i)) return null;
        if (c.loops[i] == 0) return null;
        const count = c.loops[i];
        var up = c.parentOf(i);
        while (up != none) : (up = c.parentOf(up)) if (c.loops[up] != 1) return null;
        const g = c.gen_of[i];
        const is64 = g != none and c.g.width[g] == .f64;
        const from = if (is64) [4]f32{ c.from[0][i], 0, 0, 0 } else [4]f32{ c.from[0][i], c.from[1][i], c.from[2][i], c.from[3][i] };
        switch (c.shapeOf(i)) {
            .punch, .shake, .ring => return from,
            .tween => {
                const lt = c.flags[i].loop_type;
                const odd = (count - 1) & 1 == 1;
                const t: f32 = if (lt == .yoyo and odd) 0 else 1;
                var e = if (c.curveOf(i)) |cv| cv.evaluate(t) else easeProgress(c.ease[i], t);
                if (lt == .flip and odd) e = 1 - e;
                const k: f32 = if (lt == .incremental) @floatFromInt(count - 1) else 0;
                if (is64) return .{ @floatCast(std.math.clamp(get64(c.from, i) + get64(c.delta, i) * @as(f64, e + k), -std.math.floatMax(f32), std.math.floatMax(f32))), 0, 0, 0 };
                var out: [4]f32 = undefined;
                for (&out, 0..) |*v, l| v.* = c.from[l][i] + c.delta[l][i] * (e + k);
                return out;
            },
        }
    }

    /// Seconds from the start of the root timeline at which `endLanes(h)` is reached (the first pass of the enclosing
    /// sequences). Null where `endLanes` is.
    pub fn endTime(m: *const Motions, h: Handle) ?f64 {
        _ = m.endLanes(h) orelse return null;
        const i = m.slotIndex(h) orelse return null;
        const loops: f64 = @floatFromInt(m.col.loops[i]);
        const end = (m.timelineStart(h) orelse return null) + loops * m.col.passLength(i);
        // The delays of the later loops.
        return if (m.col.everyLoop(i)) end + (loops - 1) * @as(f64, m.col.delay[i]) else end;
    }

    /// The current value as `T` (see `Spec.tween`); null for a stale handle, a sequence or a different kind. A `Quat`
    /// comes normalised; `f64` and `i64` in full precision.
    pub fn get(m: *const Motions, comptime T: type, h: Handle) ?T {
        // A plain tween keeps its value in the arrays of its own: no need to build a full `Reading`.
        const c = &m.col;
        if (T == f64 or T == i64) {
            const i = m.slotIndex(h) orelse return null;
            if (c.kind[i] != kindOf(T) or c.isSeq(i)) return null;
            return fromWide64(T, get64(c.value, i));
        }
        // A slot in `dn` is running, and its generation is that of the handle if the handle is not stale.
        if (h.index < c.flags.len and c.generation[h.index] == h.generation) {
            const k = c.dense_of[h.index];
            if (k != none) return if (c.kind[h.index] == kindOf(T)) fromLanes(T, denseLanes(&c.dn, k)) else null;
        }
        if (m.slotIndex(h)) |i| {
            if (isFast(c.flags[i].mode)) return if (c.kind[i] == kindOf(T)) fromLanes(T, c.lanes(i)) else null;
        }
        const r = m.read(h) orelse return null;
        if (r.kind != kindOf(T)) return null;
        return fromLanes(T, r.lanes);
    }

    // ---- inspection ----------------------------------------------------------------------------------------------
    //
    // For the dev tools (the Motions window, `gk-ctl get motions`) and tests: none of it is needed to run motions.

    /// A motion, sequence or item as the dev tools show it (`inspect`).
    pub const Info = struct {
        /// The motion this describes.
        handle: Handle,
        /// `Options.debug_name`: empty when it has none or the bank keeps no names (`Config.debug_names`). It points into
        /// the bank and is valid until the slot is freed.
        name: []const u8,
        /// Null for a sequence.
        shape: ?Shape,
        /// The kind of value; `f32` for a sequence, which has none.
        kind: Kind,
        /// The sequence this is an item of; `Handle.invalid` for a root.
        parent: Handle,
        /// Pending, running or settled (see `Phase`).
        phase: Phase,
        /// The root of the timeline is paused (`pause`).
        paused: bool,
        /// The `setSpeed` factor of the root of the timeline.
        speed: f32,
        /// Seconds since it started, its delay included: `time` for a root. An item counts from the start of the current
        /// pass of its sequence, less its place in it.
        time: f64,
        /// `duration`: one loop, or one pass of a sequence.
        duration: f64,
        /// `totalDuration`: infinite for endless loops.
        total: f64,
        /// Loops finished so far (`completedLoops`; for an item, in the current pass of its sequence).
        completed_loops: u32,
        /// The loop count; 0 for endless loops.
        loops: u32,
        /// How each loop after the first runs.
        loop_type: LoopType,
        /// The value lanes (`Reading.lanes`); zeros for a sequence.
        lanes: [4]f32,
        /// `Options.user`, the tag the game gave the motion.
        user: u64,
    };

    /// Everything the dev tools show about a motion, sequence or item; null for a stale handle.
    pub fn inspect(m: *const Motions, h: Handle) ?Info {
        const i = m.slotIndex(h) orelse return null;
        const c = &m.col;
        const top = m.rootOf(i);
        const seq = c.isSeq(i);
        const k = c.dense_of[i];
        const elapsed = if (k != none) c.dn.elapsed[k] else c.elapsed[i];
        const p = c.passNow(i, elapsed);
        const fl = c.flags[i];
        const g = c.gen_of[i];
        const phase: Phase = if (c.flags[top].state == .done)
            .settled
        else if (seq or fl.mode == .item)
            (if (c.g.started[g]) .running else .pending)
        else if (p.started) .running else .pending;
        const rg = c.gen_of[top];
        return .{
            .handle = h,
            .name = if (m.names.len != 0) m.names[i].slice() else "",
            .shape = if (seq) null else c.shapeOf(i),
            .kind = c.kind[i],
            .parent = if (c.parentOf(i) != none) m.handleOf(c.parentOf(i)) else .invalid,
            .phase = phase,
            .paused = rg != none and c.g.timing[rg].paused,
            .speed = if (rg != none) c.g.speed[rg] else 1,
            .time = elapsed,
            .duration = c.passLength(i),
            .total = c.total(i),
            .completed_loops = if (p.finished) c.loops[i] else if (p.started) p.index else 0,
            .loops = c.loops[i],
            .loop_type = loopTypeOf(fl.loop_type),
            .lanes = if (seq) @splat(0) else if (k != none) denseLanes(&c.dn, k) else m.valueLanes(i),
            .user = c.user[i],
        };
    }

    /// Whether the bank keeps debug names (`Config.debug_names`).
    pub fn keepsNames(m: *const Motions) bool {
        return m.names.len != 0;
    }

    /// The slots in use, in slot order: running motions, sequences and their items, and finished ones not yet freed.
    /// `var it = bank.live(); while (it.next()) |h| ...`. Starting or freeing motions during the walk is not allowed.
    pub fn live(m: *const Motions) Live {
        return .{ .bank = m };
    }

    /// The walk `live` returns.
    pub const Live = struct {
        bank: *const Motions,
        at: u32 = 0,

        /// The next slot in use, or null at the end.
        pub fn next(it: *Live) ?Handle {
            const b = it.bank;
            while (it.at < b.high) {
                const i = it.at;
                it.at += 1;
                if (b.col.flags[i].state != .free) return b.handleOf(i);
            }
            return null;
        }
    };

    /// The items of sequence `seq` in the order they were added; nothing for a stale handle or anything else.
    pub fn items(m: *const Motions, seq: Handle) Items {
        const i = m.slotIndex(seq) orelse return .{ .bank = m, .at = none };
        if (!m.col.isSeq(i)) return .{ .bank = m, .at = none };
        return .{ .bank = m, .at = m.col.g.first[m.col.gen_of[i]] };
    }

    /// The walk `items` returns.
    pub const Items = struct {
        bank: *const Motions,
        at: u32,

        /// The next item of the sequence, or null after the last.
        pub fn next(it: *Items) ?Handle {
            if (it.at == none) return null;
            const b = it.bank;
            const h = b.handleOf(it.at);
            it.at = b.col.g.next[b.col.gen_of[it.at]];
            return h;
        }
    };

    // ---- stepping ------------------------------------------------------------------------------------------------

    /// Advances every running motion by the dt of its clock (a non-finite or negative dt counts as zero), queues
    /// events, and frees the motions that finished in an earlier step (unless held, see `hold`). Returns how many are
    /// still running. Events of one step are in slot order, not in the order the motions finished.
    ///
    /// The plain tweens are advanced `W` at a time with vector arithmetic, bit for bit what one at a time gives. Then the
    /// slots with something to do (plain tweens that finished or looped, running general roots, finished slots to free) are
    /// walked in index order, so events and frees come out in slot order. A general root reads and writes only its own
    /// tree and a plain tween only itself, so doing the plain ones first changes no value.
    pub fn step(m: *Motions, dt_game: f32, dt_real: f32) u32 {
        std.debug.assert(!m.in_callbacks); // not from a callback
        // Callbacks of events raised since the last step (`complete`, `cancel`, `seek`), while their slots are readable.
        if (m.due_len != 0) m.runCallbacks();
        const game = sanitize(dt_game);
        const real = sanitize(dt_real);
        var running = m.stepPlain(game, real);
        const w: Walk = .of(&m.col);
        // Nothing in a step adds slots.
        const high = m.high;
        const words = m.bits.len >> 2;
        const gen = m.bits[gen_set * words ..][0..words];
        const done = m.bits[done_set * words ..][0..words];
        const fin = m.bits[fin_set * words ..][0..words];
        const loops = m.bits[loop_set * words ..][0..words];
        for (0..(high + 63) / 64) |wi| {
            var todo = gen[wi] | done[wi] | fin[wi] | loops[wi];
            const fin_w = fin[wi];
            const loop_w = loops[wi];
            fin[wi] = 0;
            loops[wi] = 0;
            if (fin_w | loop_w == 0) {
                // Every slot with a bit is a running general root, or finished.
                const done_w = done[wi];
                while (todo != 0) : (todo &= todo - 1) {
                    const slot = wi * 64 + @ctz(todo);
                    if (done_w >> @intCast(@ctz(todo)) & 1 != 0) m.stepDone(&m.col, slot) else running += m.stepGeneral(&m.col, w, slot, game, real);
                }
                continue;
            }
            while (todo != 0) : (todo &= todo - 1) {
                const b: u6 = @intCast(@ctz(todo));
                const slot = wi * 64 + b;
                const bit = @as(u64, 1) << b;
                if (fin_w & bit != 0) {
                    m.finishPlain(slot);
                } else if (loop_w & bit != 0) {
                    m.push(.loop, @intCast(slot));
                } else running += m.stepOther(&m.col, w, slot, game, real);
            }
        }
        while (m.high > 0 and m.col.flags[m.high - 1].state == .free) m.high -= 1;
        if (m.due_len != 0) m.runCallbacks();
        return running;
    }

    /// `step` one slot at a time, the reference of the vector path (tests only).
    fn stepScalar(m: *Motions, dt_game: f32, dt_real: f32) u32 {
        std.debug.assert(!m.in_callbacks); // not from a callback
        if (m.due_len != 0) m.runCallbacks();
        const game = sanitize(dt_game);
        const real = sanitize(dt_real);
        var running: u32 = 0;
        for (0..m.high) |n| {
            const k = m.col.dense_of[n];
            if (k == none) {
                running += m.stepOther(&m.col, .of(&m.col), n, game, real);
                continue;
            }
            running += m.stepDense(k, game, real);
            if (m.takeBit(fin_set, n)) {
                m.finishPlain(n);
            } else if (m.takeBit(loop_set, n)) m.push(.loop, @intCast(n));
        }
        while (m.high > 0 and m.col.flags[m.high - 1].state == .free) m.high -= 1;
        if (m.due_len != 0) m.runCallbacks();
        return running;
    }

    const gen_set = 0;
    const done_set = 1;
    const fin_set = 2;
    const loop_set = 3;

    inline fn setBit(m: *Motions, set: usize, i: usize) void {
        m.bits[set * (m.bits.len >> 2) + i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    inline fn clearBit(m: *Motions, set: usize, i: usize) void {
        m.bits[set * (m.bits.len >> 2) + i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
    }

    fn takeBit(m: *Motions, set: usize, i: usize) bool {
        const word = &m.bits[set * (m.bits.len >> 2) + i / 64];
        const bit = @as(u64, 1) << @intCast(i % 64);
        const was = word.* & bit != 0;
        word.* &= ~bit;
        return was;
    }

    /// Slot `i` just became `done` (it keeps its value until it is freed in a later step).
    fn markDone(m: *Motions, i: usize) void {
        m.col.flags[i].state = .done;
        m.clearBit(gen_set, i);
        m.setBit(done_set, i);
    }

    /// A plain tween finished: its values go back to its slot, which lingers until the next step.
    fn finishPlain(m: *Motions, i: usize) void {
        m.denseRemove(@intCast(i), true);
        m.markDone(i);
        m.push(.completed, @intCast(i));
    }

    /// One slot of `step` that is not a running plain tween: 1 if it is still running afterwards, else 0.
    inline fn stepOther(m: *Motions, noalias c: *const Columns, w: Walk, n: usize, game: f64, real: f64) u32 {
        const fl = w.flags[n];
        switch (fl.state) {
            .free => return 0,
            .done => m.stepDone(c, n),
            .active => if (fl.mode != .item) return m.stepGeneral(c, w, n, game, real),
        }
        return 0;
    }

    /// A finished slot: freed unless it belongs to a sequence or is held.
    inline fn stepDone(m: *Motions, noalias c: *const Columns, n: usize) void {
        if (c.parentOf(n) == none and c.holds[n] == 0) m.release(@intCast(n));
    }

    /// A running general root (a sequence, a punch, a shake, a tween on a curve).
    inline fn stepGeneral(m: *Motions, noalias c: *const Columns, w: Walk, n: usize, game: f64, real: f64) u32 {
        const i: u32 = @intCast(n);
        const fl = w.flags[n];
        // An endless sequence without an item, or with only zero-length ones, has nothing to repeat: it ends here as cancelled.
        const g = w.gen_of[n];
        std.debug.assert(g != none);
        if (w.loops[n] == 0 and w.is_seq[g] and !(w.length[g] > 0)) {
            m.push(.cancelled, i);
            m.release(i);
            return 0;
        }
        const dt = if (fl.real_clock) real else game;
        // Most roots run forwards at speed 1: that path has no pause or speed to check.
        return if (w.timing[g].simple()) m.advance(true, c, w, n, dt) else m.advance(false, c, w, n, dt);
    }

    /// Moves running general root `n` on by `dt` seconds of its clock. `simple`: its `Timing` has nothing set.
    inline fn advance(m: *Motions, comptime simple: bool, noalias c: *const Columns, w: Walk, n: usize, dt: f64) u32 {
        const i: u32 = @intCast(n);
        const fl = w.flags[n];
        var el = w.elapsed[n] + dt;
        var forward = true;
        if (!simple) {
            const g = w.gen_of[n];
            if (w.timing[g].paused) return 1;
            // A factor of 1 leaves the dt as it is, bit for bit.
            const factor = w.speed[g];
            el = w.elapsed[n] + dt * factor;
            if (factor < 0 and dt > 0 and !(el > 0)) {
                // Played backwards to its start: it ends there.
                m.finishAt(i, 0);
                return 0;
            }
            forward = factor >= 0;
        }
        w.elapsed[n] = el;
        const p = evalAt(c, i, el, false, 0);
        if (p.finished) {
            // The values are already written by the evaluation above; the slot lingers until the next step.
            m.markDone(n);
            m.push(.completed, i);
            return 0;
        }
        if (p.index > w.loop_index[n]) {
            w.loop_index[n] = p.index;
            if (fl.loop_events and forward) m.push(.loop, i);
        } else if (!simple and p.index < w.loop_index[n]) w.loop_index[n] = p.index;
        return 1;
    }

    /// Advances plain tween `k` (a position in `dn`) by one step. Returns 1 if it is still running; a finished one, and one
    /// that started a later loop with events, set their slot's bit for the walk in `step`.
    inline fn stepDense(m: *Motions, k: usize, game: f64, real: f64) u32 {
        const d = &m.col.dn;
        const fl = d.flags[k];
        const el = d.elapsed[k] + (if (fl.real_clock) real else game);
        d.elapsed[k] = el;
        const p = evalFast(d, k, fl, el);
        if (p.finished) {
            m.setBit(fin_set, d.slot_of[k]);
            return 0;
        }
        if (p.index > d.loop_index[k]) {
            d.loop_index[k] = p.index;
            if (fl.loop_events) m.setBit(loop_set, d.slot_of[k]);
        }
        return 1;
    }

    /// Advances all running plain tweens; returns how many still run.
    fn stepPlain(m: *Motions, game: f64, real: f64) u32 {
        const len = m.dense_len;
        var running: u32 = 0;
        var k: usize = 0;
        if (use_vectors) while (k + W <= len) : (k += W) {
            running += m.passDense(k, game, real);
        };
        while (k < len) : (k += 1) running += m.stepDense(k, game, real);
        return running;
    }

    /// The vector pass over `W` plain tweens from `base` in `dn`: the same arithmetic as `stepDense` for each, in one set
    /// of vector operations. Returns how many still run.
    fn passDense(m: *Motions, base: usize, game: f64, real: f64) u32 {
        const c = &m.col.dn;
        const dur32 = load(f32, c.duration, base);
        const fl: V8 = load(u8, std.mem.sliceAsBytes(c.flags), base);

        // The pass: `passOf`, per lane.
        const zero: VD = @splat(0);
        const real_bits = bitsOf((fl & splat(u8, real_bit)) != splat(u8, 0));
        const dt: VD = if (real_bits == 0) @splat(game) else if (real_bits == all_lanes) @splat(real) else @select(f64, @as(VB, @bitCast(real_bits)), @as(VD, @splat(real)), @as(VD, @splat(game)));
        const el = load(f64, c.elapsed, base) + dt;
        const delay: VD = @floatCast(load(f32, c.delay, base));
        const dur: VD = @floatCast(dur32);
        const loops = load(u32, c.loops, base);
        const loops_f: VD = @floatFromInt(loops);
        const local = el - delay;
        const x = local / dur;
        const fx = @floor(x);
        // The last loop index is `loops - 1`; for endless loops (0) it wraps to the cap `passOf` puts on the index.
        const last: VD = @floatFromInt(loops -% splat(u32, 1));
        // Before the start `x` is negative: the index is 0 there.
        const index = @max(@min(fx, last), zero);
        // `index` is a whole number below 2^32: adding 2^52 leaves it in the low bits of the double.
        const idx: VU = @truncate(@as(@Vector(W, u64), @bitCast(index + @as(VD, @splat(4503599627370496.0)))));
        const over = x >= @select(f64, loops == splat(u32, 0), @as(VD, @splat(std.math.inf(f64))), loops_f);
        var t = @select(f64, over, @as(VD, @splat(1)), x - fx);
        const yoyo = (fl & splat(u8, loop_mask)) == splat(u8, yoyo_bits);
        if (@reduce(.Or, yoyo)) t = @select(f64, yoyo & ((idx & splat(u32, 1)) != splat(u32, 0)), @as(VD, @splat(1)) - t, t);

        // The ease, `easeProgress` per lane. Linear is `t` itself (within 0 to 1, so the clamps are no-ops). Lanes that
        // share another ease are evaluated together, whatever the other lanes do.
        var e: VF = @floatCast(t);
        const ease_v: V8 = load(u8, std.mem.sliceAsBytes(c.ease), base);
        const shaped_mask = ease_v != splat(u8, @backingInt(Ease.linear));
        var lone: Bits = 0;
        if (bitsOf(shaped_mask) != 0) {
            // `lone` collects the lanes evaluated one by one afterwards (see `EaseKind`).
            var rest = shaped_mask;
            while (bitsOf(rest) != 0) {
                const first = c.ease[base + @ctz(bitsOf(rest))];
                const same = rest & (ease_v == splat(u8, @backingInt(first)));
                rest = rest & ~same;
                switch (ease_kind[@backingInt(first)]) {
                    .cheap => switch (first) {
                        inline else => |ease| if (comptime kindOfEase(ease) == .cheap) {
                            e = @select(f32, same, clampedVec(ease, e), e);
                        } else unreachable,
                        _ => unreachable,
                    },
                    // Evaluating a vector costs the same for one lane as for all: a few lanes are better done on their own.
                    .costly => if (@popCount(bitsOf(same)) >= min_costly_lanes) {
                        e = @select(f32, same, ease_vector[@backingInt(first)].?(e), e);
                    } else {
                        lone |= bitsOf(same);
                    },
                    .scalar => lone |= bitsOf(same),
                }
            }
        }
        const incr = (fl & splat(u8, loop_mask)) == splat(u8, incr_bits);
        const k: VF = if (@reduce(.Or, incr)) @select(f32, incr, @as(VF, @floatFromInt(idx)), splat(f32, 0)) else splat(f32, 0);
        const ek = e + k;

        // Values: lane 0 for every plain tween, lanes 1 to 3 for the wide ones.
        c.elapsed[base..][0..W].* = el;
        const f0 = load(f32, c.from[0], base);
        c.value[0][base..][0..W].* = f0 + load(f32, c.delta[0], base) * ek;
        const wide = (fl & splat(u8, mode_mask)) == splat(u8, wide_bits);
        if (@reduce(.Or, wide)) {
            const wide_full = bitsOf(wide) == all_lanes;
            inline for (1..4) |l| {
                const f = load(f32, c.from[l], base);
                storeMasked(f32, c.value[l], base, wide, wide_full, f + load(f32, c.delta[l], base) * ek);
            }
        }
        // The lanes of an ease with no vector version (or too few lanes of it): `e` is not theirs yet.
        if (lone != 0) {
            const e_arr: [W]f32 = e;
            const k_arr: [W]f32 = k;
            var lb = lone;
            while (lb != 0) : (lb &= lb - 1) {
                const l = @ctz(lb);
                const ep = easeProgress(c.ease[base + l], e_arr[l]);
                const lanes: usize = if (c.flags[base + l].mode == .fast_wide) 4 else 1;
                for (0..lanes) |j| c.value[j][base + l] = c.from[j][base + l] + c.delta[j][base + l] * (ep + k_arr[l]);
            }
        }
        // A tween still in its delay shows `from`.
        const waiting = bitsOf(local < zero);
        if (waiting != 0) {
            for (0..W) |l| {
                if (waiting & (@as(Bits, 1) << @intCast(l)) != 0) {
                    const n = base + l;
                    c.value[0][n] = c.from[0][n];
                    if (c.flags[n].mode == .fast_wide) for (1..4) |j| {
                        c.value[j][n] = c.from[j][n];
                    };
                }
            }
        }

        // The tweens that finished or started a later loop.
        const fin_bits = bitsOf(over);
        const loop_bits = bitsOf(idx > load(u32, c.loop_index, base)) & ~fin_bits;
        if ((fin_bits | loop_bits) != 0) {
            const idx_arr: [W]u32 = idx;
            var fb = fin_bits;
            while (fb != 0) : (fb &= fb - 1) m.setBit(fin_set, c.slot_of[base + @ctz(fb)]);
            var lb = loop_bits;
            while (lb != 0) : (lb &= lb - 1) {
                const l = @ctz(lb);
                c.loop_index[base + l] = idx_arr[l];
                if (c.flags[base + l].loop_events) m.setBit(loop_set, c.slot_of[base + l]);
            }
        }
        return W - @popCount(fin_bits);
    }

    // ---- the packed plain tweens ---------------------------------------------------------------------------------

    /// Puts slot `i`, a plain tween that has just been armed, into `dn`.
    fn denseInsert(m: *Motions, i: u32) void {
        const c = &m.col;
        const d = &c.dn;
        std.debug.assert(c.duration[i] > 0);
        const k = m.dense_len;
        m.dense_len += 1;
        c.dense_of[i] = k;
        d.slot_of[k] = i;
        d.elapsed[k] = c.elapsed[i];
        d.delay[k] = c.delay[i];
        d.duration[k] = c.duration[i];
        d.loops[k] = c.loops[i];
        d.loop_index[k] = c.loop_index[i];
        d.flags[k] = c.flags[i];
        d.ease[k] = c.ease[i];
        for (0..4) |l| {
            d.from[l][k] = c.from[l][i];
            d.delta[l][k] = c.delta[l][i];
            d.value[l][k] = c.value[l][i];
        }
    }

    /// Takes slot `i` out of `dn` (the last tween takes its place). With `keep` its elapsed time, loop index and value go
    /// back to the slot, which then reads and evaluates on its own arrays.
    fn denseRemove(m: *Motions, i: u32, keep: bool) void {
        const c = &m.col;
        const d = &c.dn;
        const k = c.dense_of[i];
        if (keep) {
            c.elapsed[i] = d.elapsed[k];
            c.loop_index[i] = d.loop_index[k];
            for (0..4) |l| c.value[l][i] = d.value[l][k];
        }
        c.dense_of[i] = none;
        m.dense_len -= 1;
        const last = m.dense_len;
        if (k == last) return;
        const moved = d.slot_of[last];
        c.dense_of[moved] = k;
        d.slot_of[k] = moved;
        d.elapsed[k] = d.elapsed[last];
        d.delay[k] = d.delay[last];
        d.duration[k] = d.duration[last];
        d.loops[k] = d.loops[last];
        d.loop_index[k] = d.loop_index[last];
        d.flags[k] = d.flags[last];
        d.ease[k] = d.ease[last];
        for (0..4) |l| {
            d.from[l][k] = d.from[l][last];
            d.delta[l][k] = d.delta[l][last];
            d.value[l][k] = d.value[l][last];
        }
    }

    // ---- events --------------------------------------------------------------------------------------------------

    pub fn pollEvent(m: *Motions) ?Event {
        if (m.event_len == 0) return null;
        const e = m.events[m.event_head];
        m.event_head = (m.event_head + 1) % @as(u32, @intCast(m.events.len));
        m.event_len -= 1;
        return e;
    }

    /// Moves up to `out.len` events, oldest first. Returns how many were written.
    pub fn pollEvents(m: *Motions, out: []Event) usize {
        var n: usize = 0;
        while (n < out.len) : (n += 1) out[n] = m.pollEvent() orelse break;
        return n;
    }

    pub fn pendingEvents(m: *const Motions) u32 {
        return m.event_len;
    }

    // ---- internals -----------------------------------------------------------------------------------------------

    fn sanitize(dt: f32) f64 {
        return if (std.math.isFinite(dt) and dt > 0) dt else 0;
    }

    /// Items take timing from their sequence: only the default clock, user, loop events and no callbacks are allowed on
    /// them.
    fn plainItem(o: Options) bool {
        return o.clock == .game and o.user == 0 and !o.loop_events and !o.hasCallbacks();
    }

    fn validate(spec: Spec, is_seq: bool) Error!void {
        const o = spec.opt;
        if (!std.math.isFinite(o.duration) or o.duration < 0) return error.InvalidArgument;
        // A zero-length loop that never ends would finish at once, which is never what was meant.
        if (!is_seq and o.loops == .infinite and !(o.duration > 0)) return error.InvalidArgument;
        if (!std.math.isFinite(o.delay) or o.delay < 0) return error.InvalidArgument;
        switch (o.loops) {
            .count => |n| if (n == 0) return error.InvalidArgument,
            .infinite => {},
        }
        for (spec.from, spec.to) |a, b| if (!std.math.isFinite(a) or !std.math.isFinite(b)) return error.InvalidArgument;
        switch (spec.kind) {
            .f64, .i64 => if (!std.math.isFinite(spec.from64) or !std.math.isFinite(spec.to64) or !std.math.isFinite(spec.to64 - spec.from64))
                return error.InvalidArgument,
            // A rotation runs only as a tween, from and to a non-zero quaternion.
            .quat => if (spec.shape != .tween or o.loop_type == .incremental or !(quatLength(spec.from) > 0) or !(quatLength(spec.to) > 0))
                return error.InvalidArgument,
            else => {},
        }
        if (o.curve) |c| c.validate() catch return error.InvalidArgument;
        if (spec.shape != .tween) {
            if (o.loop_type == .incremental or o.loop_type == .flip) return error.InvalidArgument;
            if (!std.math.isFinite(o.frequency) or o.frequency < 0 or !std.math.isFinite(o.damping) or o.damping < 0)
                return error.InvalidArgument;
            if (spec.shape == .shake and !(o.frequency > 0)) return error.InvalidArgument;
            if (spec.shape == .ring and !(o.decay > 0 and std.math.isFinite(o.decay))) return error.InvalidArgument;
        }
    }

    fn quatLength(l: [4]f32) f32 {
        return @sqrt(l[0] * l[0] + l[1] * l[1] + l[2] * l[2] + l[3] * l[3]);
    }

    /// A root tween without a curve, with a duration above zero, a restart, yoyo or incremental loop, a delay only before
    /// the first loop and f32 lanes: the only motion that runs among the packed tweens and needs no general slot.
    fn plainTween(spec: Spec) bool {
        return fastSpec(spec) and spec.opt.duration > 0 and !spec.opt.hasCallbacks();
    }

    /// `plainTween` whatever the duration: a root of this spec evaluates with `evalFast`.
    fn fastSpec(spec: Spec) bool {
        const o = spec.opt;
        return spec.shape == .tween and o.curve == null and o.loop_type != .flip and !(o.delay_every_loop and o.delay > 0) and
            spec.kind != .f64 and spec.kind != .i64;
    }

    /// A main slot and the slot in the general pool that goes with it (`none` for a plain tween).
    const Slots = struct { i: u32, g: u32 };

    /// Takes a slot, and a general one when `general`. `error.CapacityExceeded` takes nothing.
    fn alloc(m: *Motions, general: bool) Error!Slots {
        if (general and m.gfree_len == 0) {
            // Only slots that give a general one back: a refusal must not free plain tweens that happen to be finished.
            m.reapGeneral();
            if (m.gfree_len == 0) return error.CapacityExceeded;
        }
        if (m.free_len == 0) m.reap();
        if (m.free_len == 0) return error.CapacityExceeded;
        m.free_len -= 1;
        const i = m.free[m.free_len];
        m.high = @max(m.high, i + 1);
        var g: u32 = none;
        if (general) {
            m.gfree_len -= 1;
            g = m.col.g.free[m.gfree_len];
        }
        return .{ .i = i, .g = g };
    }

    /// Frees finished motions nobody has stepped past yet, to make room. Held ones stay.
    fn reap(m: *Motions) void {
        const c = &m.col;
        for (c.flags[0..m.high], 0..) |fl, n| if (fl.state == .done and c.parentOf(n) == none and c.holds[n] == 0 and !m.callbackPending(n)) m.release(@intCast(n));
    }

    /// Whether finished slot `n` still waits for its last callback (a start from a callback must not free it first).
    fn callbackPending(m: *const Motions, n: usize) bool {
        const g = m.col.gen_of[n];
        return g != none and m.col.g.callback[g] != no_callbacks;
    }

    /// `reap` for the finished roots that hold a general slot.
    fn reapGeneral(m: *Motions) void {
        const c = &m.col;
        for (c.flags[0..m.high], 0..) |fl, n| if (fl.state == .done and c.gen_of[n] != none and c.parentOf(n) == none and c.holds[n] == 0 and !m.callbackPending(n)) m.release(@intCast(n));
    }

    fn arm(m: *Motions, s: Slots, spec: Spec, is_seq: bool, item: bool) void {
        const i = s.i;
        const o = spec.opt;
        const c = &m.col;
        const tween = spec.shape == .tween;
        const fast = !item and !is_seq and fastSpec(spec);
        c.reset(i);
        var from = spec.from;
        var to = spec.to;
        if (spec.kind == .quat) {
            // Unit quaternions on the same side, so the lanes run the shorter way round.
            const lf = quatLength(from);
            const lt = quatLength(to);
            var dot: f32 = 0;
            for (&from, &to) |*a, *b| {
                a.* /= lf;
                b.* /= lt;
                dot += a.* * b.*;
            }
            if (dot < 0) for (&to) |*b| {
                b.* = -b.*;
            };
        }
        for (0..4) |l| {
            c.from[l][i] = from[l];
            c.delta[l][i] = if (tween) to[l] - from[l] else to[l];
        }
        // A scalar motion whose lanes 1 to 3 are all +0 keeps them at +0 for good (`+0 + +0 * x`), so evaluation skips them.
        const wide = switch (spec.kind) {
            .f32, .int => for (1..4) |l| {
                if (@as(u32, @bitCast(c.from[l][i])) != 0 or @as(u32, @bitCast(c.delta[l][i])) != 0) break true;
            } else false,
            .f64, .i64 => false,
            else => true,
        };
        if (spec.kind == .f64 or spec.kind == .i64) {
            for (1..4) |l| {
                c.from[l][i] = 0;
                c.delta[l][i] = 0;
            }
            put64(c.from, i, spec.from64);
            put64(c.delta, i, if (tween) spec.to64 - spec.from64 else spec.to64);
        }
        c.delay[i] = o.delay;
        c.duration[i] = o.duration;
        c.loops[i] = switch (o.loops) {
            .count => |n| n,
            .infinite => 0,
        };
        c.flags[i] = .{
            .state = .active,
            .mode = if (item) .item else if (fast) (if (wide) .fast_wide else .fast) else .general,
            .real_clock = o.clock == .real,
            .loop_events = o.loop_events or o.on_loop != null,
            .loop_type = switch (o.loop_type) {
                .restart => .restart,
                .yoyo => .yoyo,
                .incremental => .incremental,
                .flip => .flip,
            },
        };
        c.kind[i] = spec.kind;
        c.ease[i] = o.ease;
        c.user[i] = o.user;
        // A plain tween (`plainTween`) has no general slot; every other motion has one.
        std.debug.assert((s.g == none) == (fast and o.duration > 0 and !o.hasCallbacks()));
        if (s.g != none) {
            const g = s.g;
            c.resetGeneral(g);
            c.gen_of[i] = g;
            const x = &c.g;
            x.width[g] = if (spec.kind == .f64 or spec.kind == .i64) .f64 else if (wide) .four else .one;
            x.timing[g] = .{ .every_loop = o.delay_every_loop and o.delay > 0, .flip = o.loop_type == .flip };
            x.curve[g] = o.curve;
            x.shape[g] = spec.shape;
            x.is_seq[g] = is_seq;
            x.frequency[g] = o.frequency;
            x.damping[g] = if (spec.shape == .ring) o.decay else o.damping;
            x.seed[g] = if (spec.shape == .shake) (if (o.seed != 0) o.seed else m.rng.next()) else 0;
        }
        if (o.hasCallbacks()) m.takeCallbacks(i, s.g, o);
        if (m.names.len != 0) m.names[i].set(o.debug_name);
        if (!is_seq) _ = evalAt(&m.col, i, 0, false, 0);
        // A zero-length tween has no pass to vectorize (`passOf`): it steps as a general root and ends on its first step.
        if (s.g == none) m.denseInsert(i) else if (!item) m.setBit(gen_set, i);
    }

    fn handleOf(m: *const Motions, i: u32) Handle {
        return .{ .index = i, .generation = m.col.generation[i] };
    }

    fn slotIndex(m: *const Motions, h: Handle) ?u32 {
        if (h.index >= m.col.flags.len) return null;
        if (m.col.flags[h.index].state == .free or m.col.generation[h.index] != h.generation) return null;
        return h.index;
    }

    fn rootOf(m: *const Motions, i: u32) u32 {
        var at = i;
        while (m.col.flags[at].mode == .item) at = m.col.g.parent[m.col.gen_of[at]];
        return at;
    }

    /// Frees a slot, its general slot and, for a sequence, all of its items.
    fn release(m: *Motions, i: u32) void {
        const c = &m.col;
        const g = c.gen_of[i];
        if (g != none) {
            var ch = c.g.first[g];
            while (ch != none) {
                const next = c.g.next[c.gen_of[ch]];
                m.release(ch);
                ch = next;
            }
            c.gen_of[i] = none;
            c.g.free[m.gfree_len] = g;
            m.gfree_len += 1;
        }
        if (c.dense_of[i] != none) m.denseRemove(i, false);
        m.clearBit(gen_set, i);
        m.clearBit(done_set, i);
        c.flags[i].state = .free;
        c.generation[i] +%= 1;
        if (c.generation[i] == 0) c.generation[i] = 1;
        m.free[m.free_len] = i;
        m.free_len += 1;
    }

    noinline fn push(m: *Motions, kind: EventKind, i: u32) void {
        const event: Event = .{ .kind = kind, .handle = m.handleOf(i), .user = m.col.user[i] };
        if (m.callbacks_used != 0) m.queueCallback(event, i);
        if (m.event_len == m.events.len) {
            m.events_dropped += 1;
            return;
        }
        const tail = (m.event_head + m.event_len) % @as(u32, @intCast(m.events.len));
        m.events[tail] = event;
        m.event_len += 1;
    }

    // ---- callbacks -----------------------------------------------------------------------------------------------

    /// The callback entry of slot `i`, if it has one that is not closing: one look-up through its general slot.
    fn callbackEntry(m: *const Motions, i: u32) ?u32 {
        const g = m.col.gen_of[i];
        if (g == none) return null;
        const n = m.col.g.callback[g];
        if (n == no_callbacks or m.callbacks[n].closing) return null;
        return n;
    }

    /// Takes a free entry for slot `i`, whose general slot is `g` (`start` checked there is one).
    fn takeCallbacks(m: *Motions, i: u32, g: u32, o: Options) void {
        for (m.callbacks, 0..) |*e, n| if (e.slot == none) {
            e.* = .{ .slot = i, .generation = m.col.generation[i], .on_complete = o.on_complete, .on_loop = o.on_loop, .on_cancel = o.on_cancel };
            m.col.g.callback[g] = @intCast(n);
            m.callbacks_used += 1;
            return;
        };
        unreachable;
    }

    /// Frees entry `n`, and the mark on its motion's general slot if the motion still has it.
    fn freeCallbacks(m: *Motions, n: u32) void {
        const e = m.callbacks[n];
        const c = &m.col;
        if (c.flags[e.slot].state != .free and c.generation[e.slot] == e.generation) {
            const g = c.gen_of[e.slot];
            if (g != none and c.g.callback[g] == n) c.g.callback[g] = no_callbacks;
        }
        m.callbacks[n] = .{};
        m.callbacks_used -= 1;
    }

    /// Queues the callback of `event` of slot `i`, if it has one. The last event of a motion frees its entry, at once
    /// without a callback, else just before the callback runs.
    fn queueCallback(m: *Motions, event: Event, i: u32) void {
        const n = m.callbackEntry(i) orelse return;
        const e = &m.callbacks[n];
        const last = event.kind != .loop;
        const cb = switch (event.kind) {
            .completed => e.on_complete,
            .loop => e.on_loop,
            .cancelled => e.on_cancel,
        } orelse {
            if (last) m.freeCallbacks(n);
            return;
        };
        // At most one loop event per entry from a step plus one last event per entry (see `due`), so it always fits.
        std.debug.assert(m.due_len < m.due.len);
        if (last) e.closing = true;
        const tail = (m.due_head + m.due_len) % @as(u32, @intCast(m.due.len));
        m.due[tail] = .{ .callback = cb, .event = event, .entry = if (last) n else none };
        m.due_len += 1;
    }

    /// Runs the queued callbacks, oldest first, the ones they queue included. A last callback frees its entry, and with
    /// it the hold on the motion's slot, before it runs, so it can start the next motion with callbacks in a full bank.
    fn runCallbacks(m: *Motions) void {
        m.in_callbacks = true;
        defer m.in_callbacks = false;
        while (m.due_len != 0) {
            const d = m.due[m.due_head];
            m.due_head = (m.due_head + 1) % @as(u32, @intCast(m.due.len));
            m.due_len -= 1;
            if (d.entry != none) m.freeCallbacks(d.entry);
            d.callback.function(d.callback.context, d.event);
        }
    }

    /// Finishes running root `i` at time `at` (its end, or zero played backwards): evaluates it there and queues
    /// `completed`. The slot lingers until the next step.
    fn finishAt(m: *Motions, i: u32, at: f64) void {
        if (m.col.dense_of[i] != none) m.denseRemove(i, true);
        m.col.elapsed[i] = at;
        _ = evalAt(&m.col, i, at, false, 0);
        m.markDone(i);
        m.push(.completed, i);
    }

    /// The slot of a running root motion or sequence.
    fn rootSlot(m: *const Motions, h: Handle) Error!u32 {
        const i = m.slotIndex(h) orelse return error.InvalidHandle;
        if (m.col.flags[i].state != .active or m.col.parentOf(i) != none) return error.InvalidHandle;
        return i;
    }

    /// The slot of a root motion or sequence, running or finished; null for an item.
    fn rootOnly(m: *const Motions, h: Handle) ?u32 {
        const i = m.slotIndex(h) orelse return null;
        return if (m.col.parentOf(i) == none) i else null;
    }

    /// The general slot of root `i`; a plain tween takes one first and leaves the packed tweens, keeping its fast mode
    /// (`evalFast` on its own columns, the same bits).
    fn generalOf(m: *Motions, i: u32) Error!u32 {
        const c = &m.col;
        if (c.gen_of[i] != none) return c.gen_of[i];
        if (m.gfree_len == 0) m.reapGeneral();
        if (m.gfree_len == 0) return error.CapacityExceeded;
        m.gfree_len -= 1;
        const g = c.g.free[m.gfree_len];
        c.resetGeneral(g);
        c.g.width[g] = if (c.flags[i].mode == .fast_wide) .four else .one;
        m.denseRemove(i, true);
        c.gen_of[i] = g;
        m.setBit(gen_set, i);
        return g;
    }

    fn openSequence(m: *Motions, seq: Handle) Error!u32 {
        const i = m.slotIndex(seq) orelse return error.InvalidHandle;
        const c = &m.col;
        if (!c.isSeq(i) or c.flags[i].state != .active or c.parentOf(i) != none) return error.InvalidHandle;
        if (c.g.started[c.gen_of[i]] or c.elapsed[i] != 0) return error.SequenceStarted;
        return i;
    }

    fn placement(m: *const Motions, parent: u32, at: Placement) Error!f64 {
        const x = &m.col.g;
        const g = m.col.gen_of[parent];
        return switch (at) {
            // Nothing comes after an endless item.
            .append => if (std.math.isFinite(x.length[g])) x.length[g] else error.InvalidArgument,
            .join => x.cursor[g],
            .insert => |t| if (std.math.isFinite(t) and t >= 0) t else error.InvalidArgument,
        };
    }

    fn adopt(m: *Motions, parent: u32, ch: u32, start_time: f64) void {
        const c = &m.col;
        const x = &c.g;
        const gp = c.gen_of[parent];
        const gc = c.gen_of[ch];
        c.flags[ch].mode = .item;
        m.clearBit(gen_set, ch);
        x.parent[gc] = parent;
        x.offset[gc] = start_time;
        x.next[gc] = none;
        if (x.last[gp] == none) x.first[gp] = ch else x.next[c.gen_of[x.last[gp]]] = ch;
        x.last[gp] = ch;
        x.cursor[gp] = start_time;
        x.length[gp] = @max(x.length[gp], start_time + c.total(ch));
        x.timing[gp].endless = std.math.isInf(x.length[gp]);
        // The new item shows its start until the sequence reaches it.
        _ = evalAt(&m.col, ch, -1 - start_time, false, 0);
    }
};

// Banks full of plain tweens, so most vectors are full, stepped by `step` and by `stepScalar`: every value, reading,
// event and count must be the same bits.
test "the vector step gives the slot by slot results" {
    try equalSteps(&.{ .linear, .linear, .linear, .out_quad, .in_out_sine, .out_back, .in_cubic }, false);
    // One ease next to linear ones, for every named ease: runs of the same ease in a vector.
    inline for (std.enums.values(Ease)) |ease| try equalSteps(&.{ .linear, ease, ease, ease }, false);
}

test "the root file can set the vector width" {
    if (@hasDecl(root, "gk_motion_lanes")) try std.testing.expectEqual(root.gk_motion_lanes, W);
    try std.testing.expect(W >= 4 and W <= 8);
}

// A zero-length tween has no pass to vectorize: it steps as a general root and never sits among the packed tweens.
test "a zero-length plain tween with a delay stays out of the packed array" {
    const gpa = std.testing.allocator;
    var b = try Motions.init(gpa, .{ .capacity = 32 });
    defer b.deinit(gpa);
    for (0..16) |_| _ = try b.start(Spec.tween(f32, 0, 10, .{ .duration = 10, .ease = .in_out_sine }));
    const z = try b.start(Spec.tween(f32, 3, 8, .{ .duration = 0, .delay = 0.5, .loops = .{ .count = 3 }, .loop_type = .incremental }));
    try std.testing.expectEqual(@as(u32, 16), b.dense_len);
    try std.testing.expectEqual(@as(?f32, 3), b.get(f32, z));
    try std.testing.expectEqual(@as(u32, 17), b.step(0.25, 0.25));
    try std.testing.expectEqual(@as(?f32, 3), b.get(f32, z));
    try std.testing.expectEqual(@as(u32, 16), b.step(0.5, 0.5));
    // The pass at the end of the delay is the last of three incremental ones: 3 + 5 * (1 + 2).
    try std.testing.expectEqual(@as(?f32, 18), b.get(f32, z));
    try std.testing.expectEqual(EventKind.completed, b.pollEvent().?.kind);
}

// Plain tweens among shakes, punches, curves and sequences, with cancels, early completions and holds: the plain ones
// come and go in the packed array while the general roots and the frees keep slot order.
test "the vector step gives the slot by slot results in a mixed bank with churn" {
    try equalSteps(&.{ .linear, .linear, .out_quad, .in_out_quad, .in_out_sine, .out_back, .in_cubic, .out_quint }, true);
    try equalSteps(&.{.linear}, true);
    try equalSteps(&.{ .out_cubic, .in_out_cubic, .in_quart }, true);
}

const test_keys = [_]curve_mod.Key{ curve_mod.Key.linear(0, 0), curve_mod.Key.linear(0.4, 2), curve_mod.Key.linear(1, 1) };

/// Starts the same general motion in both banks: a shake, a punch, a curve tween, or a sequence with items. Returns how many
/// handles it wrote to each array.
fn startGeneralPair(a: *Motions, b: *Motions, ha: []Handle, hb: []Handle, rng: *Rng) !usize {
    const dur: f32 = 0.125 * @as(f32, @floatFromInt(1 + rng.below(8)));
    const loops: Loops = if (rng.below(3) == 0) .{ .count = 1 + rng.below(3) } else .once;
    switch (rng.below(4)) {
        0, 1, 2 => {
            const spec: Spec = switch (rng.below(3)) {
                0 => Spec.shake([2]f32, .{ 0, 1 }, .{ 3, 3 }, .{ .duration = dur, .frequency = 8, .loops = loops, .seed = rng.next() | 1, .user = rng.next(), .loop_events = rng.below(2) == 0 }),
                1 => Spec.punch(f32, 0, 5, .{ .duration = dur, .frequency = 4, .damping = 1, .loops = loops, .user = rng.next() }),
                else => Spec.tween(f32, 0, 10, .{ .duration = dur, .curve = .{ .keys = &test_keys }, .loops = loops, .loop_events = rng.below(2) == 0 }),
            };
            ha[0] = try a.start(spec);
            hb[0] = try b.start(spec);
            return 1;
        },
        else => {
            const opt: Options = .{ .loops = loops, .loop_events = rng.below(2) == 0, .user = rng.next() };
            ha[0] = try a.sequence(opt);
            hb[0] = try b.sequence(opt);
            var n: usize = 1;
            for (0..1 + rng.below(3)) |_| {
                const spec = Spec.tween(f32, 0, 1, .{ .duration = 0.125 * @as(f32, @floatFromInt(1 + rng.below(4))), .ease = .in_out_quad });
                ha[n] = try a.append(ha[0], spec);
                hb[n] = try b.append(hb[0], spec);
                n += 1;
            }
            return n;
        },
    }
}

fn equalSteps(eases: []const Ease, mixed: bool) !void {
    const gpa = std.testing.allocator;
    var a = try Motions.init(gpa, .{ .capacity = 203, .general_capacity = 203, .event_capacity = 40 });
    defer a.deinit(gpa);
    var b = try Motions.init(gpa, .{ .capacity = 203, .general_capacity = 203, .event_capacity = 40 });
    defer b.deinit(gpa);
    var rng = Rng.init(7);
    var ha: [203]Handle = undefined;
    var hb: [203]Handle = undefined;
    var live: usize = 0;
    var holds: [203]u8 = @splat(0);
    for (0..150) |round| {
        // Start a few more now and then: reuses freed slots, and mixes kinds, delays, loops and clocks.
        for (0..if (round == 0) 190 else rng.below(4)) |_| {
            if (live == ha.len) break;
            if (mixed and live + 5 <= ha.len and rng.below(3) == 0) {
                live += try startGeneralPair(&a, &b, ha[live..], hb[live..], &rng);
                continue;
            }
            var spec: Spec = switch (rng.below(5)) {
                0 => Spec.tween([2]f32, .{ 0, 1 }, .{ 5, -3 }, .{}),
                1 => Spec.tween(Rgba, .{ .r = 0, .g = 40, .b = 0 }, .{ .r = 255, .g = 100, .b = 9 }, .{}),
                2 => Spec.tween(i32, 0, 90, .{}),
                else => Spec.tween(f32, @floatFromInt(rng.range(-9, 9)), @floatFromInt(rng.range(-9, 9)), .{}),
            };
            if (rng.below(40) == 0) spec.from[2] = 3; // a scalar with an extra lane
            // Half of them in exact binary fractions, so that loops end exactly on a step.
            const exact = rng.below(2) == 0;
            spec.opt.duration = if (rng.below(50) == 0) 0 else if (exact) 0.125 * @as(f32, @floatFromInt(1 + rng.below(8))) else 0.05 + 0.5 * rng.float01();
            spec.opt.delay = if (exact) 0.0625 * @as(f32, @floatFromInt(rng.below(5))) else if (rng.below(4) == 0) 0.4 * rng.float01() else 0;
            spec.opt.ease = eases[rng.below(@intCast(eases.len))];
            spec.opt.loops = switch (rng.below(4)) {
                0 => .infinite,
                1 => .{ .count = 1 + rng.below(3) },
                else => .once,
            };
            if (spec.opt.loops == .infinite and !(spec.opt.duration > 0)) spec.opt.duration = 0.1;
            spec.opt.loop_type = switch (rng.below(5)) {
                0 => .yoyo,
                1 => .incremental,
                else => .restart,
            };
            spec.opt.clock = if (rng.below(5) == 0) .real else .game;
            spec.opt.loop_events = rng.below(3) == 0;
            spec.opt.user = rng.next();
            ha[live] = try a.start(spec);
            hb[live] = try b.start(spec);
            live += 1;
        }
        const dt: f32 = switch (rng.below(12)) {
            0 => 0,
            1 => std.math.nan(f32),
            2, 3, 4, 5 => 0.0625 * @as(f32, @floatFromInt(1 + rng.below(4))),
            else => 0.03 * rng.float01(),
        };
        const dr: f32 = if (rng.below(2) == 0) 0.0625 else 0.02 * rng.float01();
        if (mixed and live > 0) {
            // Both banks get the same call on the same handle.
            for (0..rng.below(4)) |_| {
                const at = rng.below(@intCast(live));
                switch (rng.below(6)) {
                    0 => try std.testing.expectEqual(b.cancel(hb[at]), a.cancel(ha[at])),
                    1 => try std.testing.expectEqual(b.complete(hb[at]), a.complete(ha[at])),
                    2 => {
                        const held = a.hold(ha[at]);
                        try std.testing.expectEqual(b.hold(hb[at]), held);
                        if (held) holds[at] += 1;
                    },
                    3 => if (holds[at] > 0) {
                        holds[at] -= 1;
                        a.unhold(ha[at]);
                        b.unhold(hb[at]);
                    },
                    else => {},
                }
            }
        }
        try std.testing.expectEqual(b.stepScalar(dt, dr), a.step(dt, dr));
        try std.testing.expectEqual(b.event_len, a.event_len);
        // The mixed runs let the ring fill up now and then, to compare what is dropped as well.
        while (!(mixed and round % 3 != 0)) {
            const ea = a.pollEvent() orelse break;
            const eb = b.pollEvent().?;
            try std.testing.expectEqual(eb, ea);
        }
        try std.testing.expectEqual(b.events_dropped, a.events_dropped);
        try std.testing.expectEqual(b.free_len, a.free_len);
        for (ha[0..live], hb[0..live]) |x, y| {
            const rx = a.read(x);
            const ry = b.read(y);
            try std.testing.expectEqual(ry == null, rx == null);
            if (rx) |r| {
                const q = ry.?;
                try std.testing.expectEqual(q.phase, r.phase);
                try std.testing.expectEqual(q.reached, r.reached);
                try std.testing.expectEqual(@as(u64, @bitCast(q.start)), @as(u64, @bitCast(r.start)));
                try std.testing.expectEqual(@as([4]u32, @bitCast(q.lanes)), @as([4]u32, @bitCast(r.lanes)));
            }
        }
    }
    if (mixed) try std.testing.expect(a.events_dropped > 0);
}

test {
    _ = @import("motions_test.zig");
    _ = @import("playback_test.zig");
    _ = @import("golden_test.zig");
}
