//! `Motions`: a LitMotion-style motion bank. Struct-based motions started from code, stepped by caller-supplied dts,
//! with no closures, no clock and no allocation after `init`.
//!
//! - **Values:** f32, vec2, vec3, vec4, RGBA colour (per channel) and i32 (rounded), each as up to four f32 lanes.
//! - **Shapes:** `tween` (`from` to `to`), `punch` (a decaying oscillation around `from`) and `shake` (seeded noise
//!   around `from` that decays linearly). For punch and shake `to` is the strength vector, not a target.
//! - **Timing:** an initial `delay`, a `duration`, an `Ease` or a custom `Curve`, `loops` (a count or infinite) with a
//!   `LoopType` (restart, yoyo, incremental) and a `Clock` per motion (game time or real time): `step(dt_game, dt_real)`.
//! - **Handles:** `Handle` is index plus generation, so a stale handle is safe everywhere. A motion that finishes keeps
//!   its slot, and its final value readable, until the next `step` (or until the capacity is needed), then the handle
//!   goes stale.
//! - **Events:** completed, loop and cancelled go to a fixed FIFO that the caller polls. Each carries the caller's
//!   `user` token. A full buffer drops the new event and counts it in `events_dropped`.
//! - **Sequences:** a sequence is a motion whose content is a timeline of other motions and sequences. `append`
//!   starts an item after everything so far, `join` runs it in parallel with the previous item, `insert` places it at a
//!   time. One handle controls the whole timeline; the items' handles are for reading their values.
//! - **Capacity:** fixed at `init` and shared by motions and sequences; `CapacityExceeded` is an explicit error.
//!
//! Determinism: the same sequence of calls and dts produces the same values. Shake noise is a pure function of the
//! seed and the sample index (GabKit `Rng`), so it does not depend on the step size. A shake seed of 0 takes the next
//! value from the bank's own `Rng`, seeded at `init`.

const std = @import("std");
const motion = @import("root.zig");
const curve_mod = @import("curve.zig");
const Rng = @import("gk_rng").Rng;
const dmath = @import("gk_numeric").dmath;

pub const Ease = motion.Ease;
pub const Curve = curve_mod.Curve;

const none = std.math.maxInt(u32);

pub const Handle = extern struct {
    index: u32,
    generation: u32,

    pub const invalid: Handle = .{ .index = none, .generation = 0 };
};

pub const Kind = enum(u8) { f32, vec2, vec3, vec4, color, int };
pub const Shape = enum(u8) { tween, punch, shake };
pub const Clock = enum(u8) {
    /// Scaled game time (`dt_game`).
    game,
    /// Unscaled real time (`dt_real`), for UI that must keep moving while the game is paused or slowed.
    real,
};
pub const LoopType = enum(u8) {
    /// Every loop runs `from` to `to` again.
    restart,
    /// Odd loops run backwards, so the motion ping-pongs.
    yoyo,
    /// Every loop continues from where the last ended: loop `k` runs `from + k*(to-from)` to `to + k*(to-from)`.
    /// Tweens only.
    incremental,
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

pub const Options = struct {
    /// Seconds of one loop. Zero completes on the first step after the delay.
    duration: f32 = 0.3,
    /// Seconds before the first loop. The motion shows `from` and writes nothing bound to it until the delay ends.
    delay: f32 = 0,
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
    /// Punch: oscillations per loop. Shake: noise samples per second.
    frequency: f32 = 10,
    /// Extra exponential decay of a punch or shake over a loop, on top of the linear fade (0 = none).
    damping: f32 = 0,
    /// Shake noise seed; 0 draws one from the bank's `Rng` when the motion starts.
    seed: u64 = 0,
};

pub const Spec = struct {
    kind: Kind = .f32,
    shape: Shape = .tween,
    from: [4]f32 = @splat(0),
    /// The target of a tween; the strength of a punch or shake.
    to: [4]f32 = @splat(0),
    opt: Options = .{},

    /// `T` is f32, [2]f32, [3]f32, [4]f32, `Rgba` or i32.
    pub fn tween(comptime T: type, from: T, to: T, opt: Options) Spec {
        return .{ .kind = kindOf(T), .shape = .tween, .from = lanesOf(T, from), .to = lanesOf(T, to), .opt = opt };
    }

    /// Kicks away from `origin` by up to `strength` and rings back to it: `origin + strength * sin(2 pi f t) * fade(t)`.
    /// `Options.ease` and `curve` do not apply.
    pub fn punch(comptime T: type, origin: T, strength: T, opt: Options) Spec {
        return .{ .kind = kindOf(T), .shape = .punch, .from = lanesOf(T, origin), .to = lanesOf(T, strength), .opt = opt };
    }

    /// Random offsets in `[-strength, strength]` per lane around `origin`, redrawn `frequency` times a second and fading
    /// to nothing. `Options.ease` and `curve` do not apply.
    pub fn shake(comptime T: type, origin: T, strength: T, opt: Options) Spec {
        return .{ .kind = kindOf(T), .shape = .shake, .from = lanesOf(T, origin), .to = lanesOf(T, strength), .opt = opt };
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
    /// No free slot: every motion and sequence slot is in use.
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
    /// Pending events that fit before new ones are dropped.
    event_capacity: u32 = 64,
    /// Seeds the bank's `Rng` (shake seeds drawn when `Options.seed` is 0).
    seed: u64 = 1,
};

pub fn kindOf(comptime T: type) Kind {
    return switch (T) {
        f32 => .f32,
        [2]f32 => .vec2,
        [3]f32 => .vec3,
        [4]f32 => .vec4,
        Rgba => .color,
        i32 => .int,
        else => @compileError("motion value type must be f32, [2]f32, [3]f32, [4]f32, Rgba or i32, not " ++ @typeName(T)),
    };
}

pub fn lanesOf(comptime T: type, v: T) [4]f32 {
    return switch (T) {
        f32 => .{ v, 0, 0, 0 },
        [2]f32 => .{ v[0], v[1], 0, 0 },
        [3]f32 => .{ v[0], v[1], v[2], 0 },
        [4]f32 => v,
        Rgba => .{ @floatFromInt(v.r), @floatFromInt(v.g), @floatFromInt(v.b), @floatFromInt(v.a) },
        i32 => .{ @floatFromInt(v), 0, 0, 0 },
        else => @compileError("unsupported motion value type"),
    };
}

fn channel(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

pub fn fromLanes(comptime T: type, l: [4]f32) T {
    return switch (T) {
        f32 => l[0],
        [2]f32 => .{ l[0], l[1] },
        [3]f32 => .{ l[0], l[1], l[2] },
        [4]f32 => l,
        Rgba => .{ .r = channel(l[0]), .g = channel(l[1]), .b = channel(l[2]), .a = channel(l[3]) },
        i32 => @intFromFloat(std.math.clamp(@round(l[0]), -2147483648.0, 2147483520.0)),
        else => @compileError("unsupported motion value type"),
    };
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

/// `LoopType` in two bits.
const LoopBits = enum(u2) { restart, yoyo, incremental };

const Flags = packed struct(u8) {
    state: State = .free,
    mode: Mode = .general,
    real_clock: bool = false,
    loop_events: bool = false,
    loop_type: LoopBits = .restart,
};

/// Every field of a slot in its own array (a structure of arrays), allocated once in `init`. `step` over a plain tween
/// reads the arrays of the first block only, and for a scalar one only lane 0 of `from`, `delta` and `value`. The second
/// block is what the general path, events and the sequence tree need. `delay`, `duration`, `loops`, `ease`, `kind` and the
/// flags are copies of the spec, which is immutable once a slot is armed.
const Columns = struct {
    // ---- hot: what `step` reads and writes for a plain tween ----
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
    seed: []u64,
    curve: []?Curve,
    shape: []Shape,
    is_seq: []bool,
    /// Whether lanes 1 to 3 can be other than +0: a vector or colour kind, or a scalar whose spec has such lanes. When not,
    /// evaluating lane 0 alone gives the same bits (`+0 + +0 * x` is `+0`).
    wide: []bool,
    frequency: []f32,
    damping: []f32,
    // Sequence tree: the item list of a sequence, and this slot's place in its parent's list.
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
    /// `Reading.start`, derived on every evaluation (a fast slot: its delay).
    start: []f64,
    /// Whether the timeline has reached this slot: its own pass has started, or a loop of an enclosing sequence later
    /// than the first is running. Derived from the position on every evaluation, so it does not depend on step sizes.
    /// A fast slot does not store it: it is the same as `reached`.
    started: []bool,
    /// Whether the position in the current pass is at or past this slot's start (own delay included).
    reached: []bool,
    /// Roots: holders (`hold`) that need the finished value to stay readable.
    holds: []u16,

    /// Bytes of every array together, per slot.
    const slot_bytes = blk: {
        var sum: usize = 0;
        for (@typeInfo(Columns).@"struct".field_types) |ft| switch (@typeInfo(ft)) {
            .array => |a| sum += a.len * @sizeOf(@typeInfo(a.child).pointer.child),
            .pointer => |p| sum += @sizeOf(p.child),
            else => unreachable,
        };
        break :blk sum;
    };

    comptime {
        std.debug.assert(slot_bytes == 182);
    }

    fn take(comptime S: type, off: *usize, n: usize, base: ?[*]u8) S {
        const E = @typeInfo(S).pointer.child;
        off.* = std.mem.alignForward(usize, off.*, @alignOf(E));
        // Sizing pass: nothing is read through the dangling, aligned address.
        const p: [*]E = if (base) |b| @ptrCast(@alignCast(b + off.*)) else @ptrFromInt(@alignOf(E));
        off.* += n * @sizeOf(E);
        return p[0..n];
    }

    /// Carves `n` slots out of `base`; with no base it only measures.
    fn carve(n: usize, base: ?[*]u8) struct { cols: Columns, bytes: usize } {
        var cols: Columns = undefined;
        var off: usize = 0;
        inline for (@typeInfo(Columns).@"struct".field_names, @typeInfo(Columns).@"struct".field_types) |name, ft| switch (@typeInfo(ft)) {
            .array => |a| for (&@field(cols, name)) |*s| {
                s.* = take(a.child, &off, n, base);
            },
            else => @field(cols, name) = take(ft, &off, n, base),
        };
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
        c.seed[i] = 0;
        c.curve[i] = null;
        c.shape[i] = .tween;
        c.is_seq[i] = false;
        c.wide[i] = false;
        c.frequency[i] = 0;
        c.damping[i] = 0;
        c.parent[i] = none;
        c.first[i] = none;
        c.last[i] = none;
        c.next[i] = none;
        c.offset[i] = 0;
        c.length[i] = 0;
        c.cursor[i] = 0;
        c.start[i] = 0;
        c.started[i] = false;
        c.reached[i] = false;
        c.holds[i] = 0;
    }

    fn lanes(noalias c: *const Columns, i: usize) [4]f32 {
        return .{ c.value[0][i], c.value[1][i], c.value[2][i], c.value[3][i] };
    }

    fn passLength(noalias c: *const Columns, i: usize) f64 {
        return if (c.is_seq[i]) c.length[i] else c.duration[i];
    }

    /// Delay plus all loops, seconds; infinite for infinite loops.
    fn total(noalias c: *const Columns, i: usize) f64 {
        if (c.loops[i] == 0) return std.math.inf(f64);
        return @as(f64, c.delay[i]) + @as(f64, @floatFromInt(c.loops[i])) * c.passLength(i);
    }
};

const Pass = struct {
    started: bool,
    finished: bool,
    index: u32,
    /// Progress through the loop, 0..1, already reversed on a yoyo's odd loops.
    t: f64,
    /// `t` in seconds.
    time: f64,
};

/// `loops` is 0 for endless.
inline fn passOf(delay: f32, duration: f64, loops: u32, yoyo: bool, elapsed: f64) Pass {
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
    if (yoyo and idx & 1 == 1) t = 1 - t;
    return .{ .started = true, .finished = finished, .index = idx, .t = t, .time = t * duration };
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
/// slot is wide. The chunked step in `stepChunk` does the same arithmetic for several slots at once and must give the
/// same bits.
inline fn evalFast(noalias c: *const Columns, i: usize, fl: Flags, elapsed: f64) Pass {
    const p = passOf(c.delay[i], c.duration[i], c.loops[i], fl.loop_type == .yoyo, elapsed);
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

fn evalLeaf(noalias c: *const Columns, i: usize, p: Pass) void {
    if (c.wide[i]) evalLanes(4, c, i, p) else evalLanes(1, c, i, p);
}

/// `lanes` is 4 or 1; one lane is enough while the other three are +0.
inline fn evalLanes(comptime lanes: usize, noalias c: *const Columns, i: usize, p: Pass) void {
    if (!p.started) {
        inline for (0..lanes) |l| c.value[l][i] = c.from[l][i];
        return;
    }
    const t: f32 = @floatCast(p.t);
    switch (c.shape[i]) {
        .tween => {
            const e = if (c.curve[i]) |cv| cv.evaluate(t) else easeProgress(c.ease[i], t);
            const k: f32 = if (c.flags[i].loop_type == .incremental) @floatFromInt(p.index) else 0;
            inline for (0..lanes) |l| c.value[l][i] = c.from[l][i] + c.delta[l][i] * (e + k);
        },
        .punch => {
            const w = dmath.sin(std.math.tau * c.frequency[i] * t) * envelope(t, c.damping[i]);
            inline for (0..lanes) |l| c.value[l][i] = c.from[l][i] + c.delta[l][i] * w;
        },
        .shake => {
            const env = envelope(t, c.damping[i]);
            const sample: u64 = @intFromFloat(@min(@floor(p.time * @as(f64, c.frequency[i])), 1e18));
            var rng = Rng.init(c.seed[i] ^ (sample *% 0x9e3779b97f4a7c15));
            inline for (0..lanes) |l| {
                const noise = rng.float01() * 2 - 1;
                c.value[l][i] = c.from[l][i] + c.delta[l][i] * noise * env;
            }
        },
    }
}

/// Evaluates slot `i` (and its items) `elapsed` seconds after its own start and returns the pass it is in.
/// `later` is true inside a loop of an enclosing sequence after its first: every item was reached in the first one.
/// `base` is the root-timeline time at which the enclosing sequence's current pass began (0 for a root).
fn evalAt(noalias c: *const Columns, i: u32, elapsed: f64, later: bool, base: f64) Pass {
    c.elapsed[i] = elapsed;
    const fl = c.flags[i];
    if (isFast(fl.mode)) return evalFast(c, i, fl, elapsed);
    const p = passOf(c.delay[i], c.passLength(i), c.loops[i], fl.loop_type == .yoyo, elapsed);
    c.started[i] = p.started or later;
    c.reached[i] = p.started;
    c.start[i] = base + c.offset[i] + @as(f64, c.delay[i]);
    if (c.is_seq[i]) {
        var ch = c.first[i];
        const inner = later or (p.started and p.index > 0);
        const origin = c.start[i] + @as(f64, @floatFromInt(p.index)) * c.length[i];
        // A sequence that has not started shows every item before its start.
        while (ch != none) : (ch = c.next[ch]) _ = evalAt(c, ch, if (p.started) p.time - c.offset[ch] else -1, inner, origin);
    } else evalLeaf(c, i, p);
    return p;
}

pub const Motions = struct {
    /// One array per field of a slot (see `Columns`), carved out of `mem`.
    col: Columns,
    /// The one allocation behind `col`.
    mem: []align(64) u8,
    free: []u32,
    free_len: u32,
    /// Slots at and above this index have never been in use since the last time `step` saw them free: `step` stops there.
    high: u32 = 0,
    events: []Event,
    event_head: u32 = 0,
    event_len: u32 = 0,
    events_dropped: u64 = 0,
    rng: Rng,
    /// Set by the first `hold`: the address the bank has been used at. Owners that keep a pointer to the bank (the UI
    /// binding) need it not to move; a later `hold` on a moved bank asserts.
    anchor: ?*const Motions = null,

    pub fn init(gpa: std.mem.Allocator, config: Config) std.mem.Allocator.Error!Motions {
        const n: usize = config.capacity;
        const mem = try gpa.alignedAlloc(u8, .@"64", Columns.carve(n, null).bytes);
        errdefer gpa.free(mem);
        const free = try gpa.alloc(u32, n);
        errdefer gpa.free(free);
        const events = try gpa.alloc(Event, config.event_capacity);
        const col = Columns.carve(n, mem.ptr).cols;
        @memset(col.generation, 1);
        for (0..n) |i| col.reset(i);
        // The lowest index is handed out first.
        for (free, 0..) |*f, i| f.* = @intCast(config.capacity - 1 - i);
        return .{ .col = col, .mem = mem, .free = free, .free_len = config.capacity, .events = events, .rng = Rng.init(config.seed) };
    }

    pub fn deinit(m: *Motions, gpa: std.mem.Allocator) void {
        gpa.free(m.mem);
        gpa.free(m.free);
        gpa.free(m.events);
        m.* = undefined;
    }

    pub fn capacity(m: *const Motions) u32 {
        return @intCast(m.col.flags.len);
    }

    /// Slots in use, children of sequences and finished-but-unread motions included.
    pub fn used(m: *const Motions) u32 {
        return m.capacity() - m.free_len;
    }

    // ---- starting ------------------------------------------------------------------------------------------------

    /// Starts a motion; it first advances on the next `step`. `error.CapacityExceeded` when no slot is free.
    pub fn start(m: *Motions, spec: Spec) Error!Handle {
        try validate(spec, false);
        const i = try m.alloc();
        m.arm(i, spec, false, false);
        return m.handleOf(i);
    }

    /// Starts an empty sequence. Fill it with `append`, `join` and `insert` before its first step. `Options.delay`,
    /// `loops`, `loop_type` (not incremental), `clock`, `user` and `loop_events` apply to the whole timeline.
    pub fn sequence(m: *Motions, opt: Options) Error!Handle {
        const spec: Spec = .{ .opt = opt };
        try validate(spec, true);
        if (opt.loop_type == .incremental) return error.InvalidArgument;
        const i = try m.alloc();
        m.arm(i, spec, true, false);
        return m.handleOf(i);
    }

    /// Adds a motion to `seq` and returns its handle (read its value with `read` or `get`). An item takes its timing from
    /// the sequence: its own `clock`, `user` and `loop_events`, and infinite loops, are `error.InvalidArgument`.
    pub fn add(m: *Motions, seq: Handle, at: Placement, spec: Spec) Error!Handle {
        const parent = try m.openSequence(seq);
        try validate(spec, false);
        if (spec.opt.loops == .infinite or !plainItem(spec.opt)) return error.InvalidArgument;
        const start_time = try m.placement(parent, at);
        const i = try m.alloc();
        m.arm(i, spec, false, true);
        m.adopt(parent, i, start_time);
        return m.handleOf(i);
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

    /// Nests a built sequence (`child`, from `sequence`) into `seq`. `child` must be a top-level sequence that has not
    /// started and has finite loops and the default `clock`, `user` and `loop_events` (the outer sequence owns them);
    /// `seq` takes over its control, and its handle then only reads.
    pub fn addSequence(m: *Motions, seq: Handle, at: Placement, child: Handle) Error!void {
        const c = &m.col;
        const parent = try m.openSequence(seq);
        const ci = m.slotIndex(child) orelse return error.InvalidHandle;
        if (!c.is_seq[ci] or c.flags[ci].state != .active or c.parent[ci] != none or ci == parent) return error.InvalidHandle;
        if (c.started[ci] or c.elapsed[ci] != 0) return error.SequenceStarted;
        const fl = c.flags[ci];
        if (c.loops[ci] == 0 or fl.real_clock or c.user[ci] != 0 or fl.loop_events) return error.InvalidArgument;
        var up: u32 = parent;
        while (up != none) : (up = c.parent[up]) if (up == ci) return error.InvalidArgument;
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
        if (m.col.flags[i].state != .active or m.col.parent[i] != none) return false;
        m.push(.cancelled, i);
        m.release(i);
        return true;
    }

    /// Jumps to the end (the value of the last loop's end) and queues `completed`. The handle stays readable until the
    /// next step. Returns false for a stale or finished handle, an item inside a sequence, or infinite loops.
    pub fn complete(m: *Motions, h: Handle) bool {
        const i = m.slotIndex(h) orelse return false;
        const c = &m.col;
        if (c.flags[i].state != .active or c.parent[i] != none or c.loops[i] == 0) return false;
        c.elapsed[i] = c.total(i);
        m.settle(i);
        return true;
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
        return ra == m.rootOf(ib) and m.col.is_seq[ra] and ia != ra and ib != ra;
    }

    /// Seconds in one pass from the start of the root timeline to the place of `h` in it: the offsets along the way plus
    /// the delay of every enclosing sequence, the root's included. The delay of `h` itself is not counted (see
    /// `timelineStart`).
    pub fn timelineOffset(m: *const Motions, h: Handle) ?f64 {
        const c = &m.col;
        var at = m.slotIndex(h) orelse return null;
        var sum: f64 = 0;
        while (c.parent[at] != none) : (at = c.parent[at]) sum += c.offset[at] + @as(f64, c.delay[c.parent[at]]);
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
        if (isFast(fl.mode)) {
            // A root tween keeps no derived state: it is reached once its delay is over, and starts at its delay. The `0.0 +`
            // is the root's base and offset in `evalAt`: it turns a delay of -0.0 into +0.0, as for every other slot.
            const delay: f64 = c.delay[i];
            const reached = !(c.elapsed[i] - delay < 0);
            const phase: Phase = if (fl.state == .done) .settled else if (!reached) .pending else .running;
            return .{ .kind = c.kind[i], .phase = phase, .reached = reached, .start = 0.0 + delay, .lanes = c.lanes(i) };
        }
        if (c.is_seq[i]) return null;
        const phase: Phase = if (c.flags[m.rootOf(i)].state == .done) .settled else if (!c.started[i]) .pending else .running;
        return .{ .kind = c.kind[i], .phase = phase, .reached = c.reached[i], .start = c.start[i], .lanes = c.lanes(i) };
    }

    /// The value a motion or an item of a sequence ends on, computed from its spec: a tween's value at the end of its last
    /// pass (a yoyo with an even count ends on `from`, an incremental one on `to` plus `count - 1` steps, a curve at its
    /// own value for 1), a punch or shake's origin. Null for a stale handle, a sequence, a motion that loops endlessly, and
    /// an item of a sequence that loops (it has no single end value).
    pub fn endLanes(m: *const Motions, h: Handle) ?[4]f32 {
        const i = m.slotIndex(h) orelse return null;
        const c = &m.col;
        if (c.is_seq[i]) return null;
        if (c.loops[i] == 0) return null;
        const count = c.loops[i];
        var up = c.parent[i];
        while (up != none) : (up = c.parent[up]) if (c.loops[up] != 1) return null;
        const from = [4]f32{ c.from[0][i], c.from[1][i], c.from[2][i], c.from[3][i] };
        switch (c.shape[i]) {
            .punch, .shake => return from,
            .tween => {
                const lt = c.flags[i].loop_type;
                const odd_yoyo = lt == .yoyo and (count - 1) & 1 == 1;
                const t: f32 = if (odd_yoyo) 0 else 1;
                const e = if (c.curve[i]) |cv| cv.evaluate(t) else easeProgress(c.ease[i], t);
                const k: f32 = if (lt == .incremental) @floatFromInt(count - 1) else 0;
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
        return (m.timelineStart(h) orelse return null) + @as(f64, @floatFromInt(m.col.loops[i])) * m.col.passLength(i);
    }

    /// The current value as `T` (see `Spec.tween`); null for a stale handle, a sequence or a different kind.
    pub fn get(m: *const Motions, comptime T: type, h: Handle) ?T {
        // A plain tween keeps its value in the arrays of its own: no need to build a full `Reading`.
        if (m.slotIndex(h)) |i| {
            if (isFast(m.col.flags[i].mode)) return if (m.col.kind[i] == kindOf(T)) fromLanes(T, m.col.lanes(i)) else null;
        }
        const r = m.read(h) orelse return null;
        if (r.kind != kindOf(T)) return null;
        return fromLanes(T, r.lanes);
    }

    // ---- stepping ------------------------------------------------------------------------------------------------

    /// Advances every running motion by the dt of its clock (a non-finite or negative dt counts as zero), queues
    /// events, and frees the motions that finished in an earlier step (unless held, see `hold`). Returns how many are
    /// still running. Events of one step are in slot order, not in the order the motions finished.
    pub fn step(m: *Motions, dt_game: f32, dt_real: f32) u32 {
        const game = sanitize(dt_game);
        const real = sanitize(dt_real);
        var running: u32 = 0;
        var n: usize = 0;
        while (n < m.high) : (n += 1) {
            if (!idle(m.col.flags[n])) running += m.stepOne(&m.col, n, game, real);
        }
        while (m.high > 0 and m.col.flags[m.high - 1].state == .free) m.high -= 1;
        return running;
    }

    /// Slots `step` has nothing to do for: free ones, and the items of a sequence (their root evaluates them).
    inline fn idle(fl: Flags) bool {
        return fl.state == .free or (fl.state == .active and fl.mode == .item);
    }

    /// One slot of `step`, whatever its state: 1 if it is still running afterwards, else 0.
    inline fn stepOne(m: *Motions, noalias c: *const Columns, n: usize, game: f64, real: f64) u32 {
        const i: u32 = @intCast(n);
        const fl = c.flags[n];
        switch (fl.state) {
            .free => return 0,
            .done => {
                if (c.parent[n] == none and c.holds[n] == 0) m.release(i);
                return 0;
            },
            .active => {},
        }
        const dt = if (fl.real_clock) real else game;
        const p: Pass = switch (fl.mode) {
            .item => return 0,
            .fast, .fast_wide => blk: {
                const el = c.elapsed[n] + dt;
                c.elapsed[n] = el;
                break :blk evalFast(c, n, fl, el);
            },
            .general => blk: {
                // An endless sequence without an item, or with only zero-length ones, has nothing to repeat: it ends here as cancelled.
                if (c.is_seq[n] and c.loops[n] == 0 and !(c.length[n] > 0)) {
                    m.push(.cancelled, i);
                    m.release(i);
                    return 0;
                }
                c.elapsed[n] += dt;
                break :blk evalAt(c, i, c.elapsed[n], false, 0);
            },
        };
        if (p.finished) {
            // The values are already written by the evaluation above; the slot lingers until the next step.
            c.flags[n].state = .done;
            m.push(.completed, i);
            return 0;
        }
        if (p.index > c.loop_index[n]) {
            c.loop_index[n] = p.index;
            if (fl.loop_events) m.push(.loop, i);
        }
        return 1;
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

    /// Items take timing from their sequence: only the default clock, user and loop events are allowed on them.
    fn plainItem(o: Options) bool {
        return o.clock == .game and o.user == 0 and !o.loop_events;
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
        if (o.curve) |c| c.validate() catch return error.InvalidArgument;
        if (spec.shape != .tween) {
            if (o.loop_type == .incremental) return error.InvalidArgument;
            if (!std.math.isFinite(o.frequency) or o.frequency < 0 or !std.math.isFinite(o.damping) or o.damping < 0)
                return error.InvalidArgument;
            if (spec.shape == .shake and !(o.frequency > 0)) return error.InvalidArgument;
        }
    }

    fn alloc(m: *Motions) Error!u32 {
        if (m.free_len == 0) m.reap();
        if (m.free_len == 0) return error.CapacityExceeded;
        m.free_len -= 1;
        const i = m.free[m.free_len];
        m.high = @max(m.high, i + 1);
        return i;
    }

    /// Frees finished motions nobody has stepped past yet, to make room. Held ones stay.
    fn reap(m: *Motions) void {
        const c = &m.col;
        for (c.flags[0..m.high], 0..) |fl, n| if (fl.state == .done and c.parent[n] == none and c.holds[n] == 0) m.release(@intCast(n));
    }

    fn arm(m: *Motions, i: u32, spec: Spec, is_seq: bool, item: bool) void {
        const o = spec.opt;
        const c = &m.col;
        const tween = spec.shape == .tween;
        const fast = !item and !is_seq and tween and o.curve == null;
        c.reset(i);
        for (0..4) |l| {
            c.from[l][i] = spec.from[l];
            c.delta[l][i] = if (tween) spec.to[l] - spec.from[l] else spec.to[l];
        }
        // A scalar motion whose lanes 1 to 3 are all +0 keeps them at +0 for good (`+0 + +0 * x`), so evaluation skips them.
        const wide = switch (spec.kind) {
            .f32, .int => for (1..4) |l| {
                if (@as(u32, @bitCast(c.from[l][i])) != 0 or @as(u32, @bitCast(c.delta[l][i])) != 0) break true;
            } else false,
            else => true,
        };
        c.wide[i] = wide;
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
            .loop_events = o.loop_events,
            .loop_type = switch (o.loop_type) {
                .restart => .restart,
                .yoyo => .yoyo,
                .incremental => .incremental,
            },
        };
        c.kind[i] = spec.kind;
        c.ease[i] = o.ease;
        c.user[i] = o.user;
        c.curve[i] = o.curve;
        c.shape[i] = spec.shape;
        c.is_seq[i] = is_seq;
        c.frequency[i] = o.frequency;
        c.damping[i] = o.damping;
        c.seed[i] = if (spec.shape == .shake) (if (o.seed != 0) o.seed else m.rng.next()) else 0;
        if (!is_seq) _ = evalAt(&m.col, i, 0, false, 0);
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
        while (m.col.flags[at].mode == .item) at = m.col.parent[at];
        return at;
    }

    /// Frees a slot and, for a sequence, all of its items.
    fn release(m: *Motions, i: u32) void {
        const c = &m.col;
        var ch = c.first[i];
        while (ch != none) {
            const next = c.next[ch];
            m.release(ch);
            ch = next;
        }
        c.flags[i].state = .free;
        c.generation[i] +%= 1;
        if (c.generation[i] == 0) c.generation[i] = 1;
        m.free[m.free_len] = i;
        m.free_len += 1;
    }

    fn push(m: *Motions, kind: EventKind, i: u32) void {
        if (m.event_len == m.events.len) {
            m.events_dropped += 1;
            return;
        }
        const tail = (m.event_head + m.event_len) % @as(u32, @intCast(m.events.len));
        m.events[tail] = .{ .kind = kind, .handle = m.handleOf(i), .user = m.col.user[i] };
        m.event_len += 1;
    }

    /// Marks a root finished (`complete`): evaluates it at its `elapsed` and queues `completed`. The slot lingers until the
    /// next step.
    fn settle(m: *Motions, i: u32) void {
        _ = evalAt(&m.col, i, m.col.elapsed[i], false, 0);
        m.col.flags[i].state = .done;
        m.push(.completed, i);
    }

    fn openSequence(m: *Motions, seq: Handle) Error!u32 {
        const i = m.slotIndex(seq) orelse return error.InvalidHandle;
        const c = &m.col;
        if (!c.is_seq[i] or c.flags[i].state != .active or c.parent[i] != none) return error.InvalidHandle;
        if (c.started[i] or c.elapsed[i] != 0) return error.SequenceStarted;
        return i;
    }

    fn placement(m: *const Motions, parent: u32, at: Placement) Error!f64 {
        return switch (at) {
            .append => m.col.length[parent],
            .join => m.col.cursor[parent],
            .insert => |t| if (std.math.isFinite(t) and t >= 0) t else error.InvalidArgument,
        };
    }

    fn adopt(m: *Motions, parent: u32, ch: u32, start_time: f64) void {
        const c = &m.col;
        c.flags[ch].mode = .item;
        c.parent[ch] = parent;
        c.offset[ch] = start_time;
        c.next[ch] = none;
        if (c.last[parent] == none) c.first[parent] = ch else c.next[c.last[parent]] = ch;
        c.last[parent] = ch;
        c.cursor[parent] = start_time;
        c.length[parent] = @max(c.length[parent], start_time + c.total(ch));
        // The new item shows its start until the sequence reaches it.
        _ = evalAt(&m.col, ch, -1 - start_time, false, 0);
    }
};

test {
    _ = @import("motions_test.zig");
    _ = @import("golden_test.zig");
}
