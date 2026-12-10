//! Clip playback (docs/ui-stack.md, "Playing clips"): the players a tree keeps, the value of a baked track at a clip time,
//! and the events a player reports. The tree owns the table (`Tree.clips`) and every write goes through it, beside the
//! state transitions and bound motions; clips do not use the `gk_motion.Motions` bank, but they share its easing, its
//! ring (`gk_motion.wobble`) and its shake noise.
//!
//! A track's value is a pure function of the clip time, so play, seek, reverse and scrub need no other state: the tween
//! block that started last at or before the time (holding its `to` after it ends; before the first tween, that tween's
//! `from`, or the value at play when the first tween is a step), plus every oscillation block running at that time.
//! Per-track cursors only make finding that block cheap. A loaded blob was checked by the reader, so nothing is checked
//! per frame, and nothing allocates after the table is made.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree_mod = @import("tree.zig");
const transition = @import("transition.zig");
const motion_bind = @import("motion_bind.zig");
const motion = @import("gk_motion");
const dmath = @import("gk_dmath");
const Rng = @import("gk_rng").Rng;
const Tree = tree_mod.Tree;
const Id = tree_mod.Id;
const Index = tree_mod.Index;
const Allocator = std.mem.Allocator;

pub const Target = schema.ClipTarget;
const none: u32 = std.math.maxInt(u32);

/// Players a tree holds until `Screen.reserveClips` raises it.
pub const default_players: u32 = 16;
/// Clip events that wait to be polled before new ones are dropped.
pub const default_events: u32 = 32;
/// Particle starts from keys that wait for the next `gk_ui_fx.Fx.step`.
pub const burst_capacity = 16;

/// A playing clip. Stale once the clip is stopped, ends without anything to hold, or is played again.
pub const Handle = extern struct {
    slot: u32 = 0,
    generation: u32 = 0,
};

pub const Options = struct {
    /// Seconds into the clip to start at, clamped to its length. Null starts at the beginning, or at the end when
    /// `speed` is negative.
    start_at: ?f32 = null,
    /// Clip seconds per second of `step`; a negative speed plays backwards. Must be finite.
    speed: f32 = 1,
    /// How many times the clip plays: null keeps the clip's own (`loop` repeats for ever, otherwise once), 0 repeats
    /// for ever. The clip named by `then` follows with its own setting.
    loops: ?u32 = null,
    /// Plays a clip of the component instance or runtime item whose root node this is (its document's clips, the ids of
    /// its generated `Clip`), not of the screen. Null plays the screen's own clip.
    on: ?Id = null,
};

pub const Error = error{
    /// No such clip id in the document.
    UnknownClip,
    /// `Options.on` is not a component instance or item root.
    UnknownNode,
    /// The handle is stale.
    InvalidHandle,
    /// A non-finite speed or time.
    InvalidArgument,
    /// Every player is playing or paused (`Screen.reserveClips`).
    CapacityExceeded,
};

pub const Status = enum(u8) {
    playing,
    paused,
    /// Ended and keeping its end values, at no cost per frame, until stopped or replaced.
    held,
};

pub const EventKind = enum(u8) {
    /// The playhead passed a key.
    key,
    /// The clip reached its end (its start when playing backwards) and stopped there. A clip with `then` reports it
    /// before the next clip starts under the same handle.
    ended,
};

pub const Event = struct {
    kind: EventKind,
    handle: Handle,
    /// The document of the clip: the screen's own (`Tree.document_index`) or a component's.
    document: u32,
    /// The clip id in that document (the generated bindings' `Clip`).
    clip: u32,
    /// For a key, the event id in that document (the generated bindings' `Event`); 0 for `ended`.
    event: u32 = 0,
    /// Seconds into the clip.
    time: f32,
    /// Reported by `skip`, not reached by playing.
    skipped: bool = false,
    /// The particle node the key started, or null.
    burst: ?Id = null,
};

/// Whether a time lies before every block of a track, among them, or after all of them: outside, the value is constant.
const Region = enum(u8) { unknown, before, inside, after };

const TrackState = struct {
    /// How many blocks have started at the time last evaluated.
    cursor: u32 = 0,
    /// The last of those that is a tween, or `none`.
    tween: u32 = none,
    first_tween: u32 = none,
    has_oscillation: bool = false,
    /// Another writer took this value over (a later clip, a state, a bind, a direct write): the player leaves it alone.
    owned: bool = true,
    written: bool = false,
    region: Region = .unknown,
    /// Clip time at which the last block ends.
    end: f32 = 0,
    pivot: ?[2]f32 = null,
    /// The value restored by `stop(restore)`: the node's value at play for a property, the neutral value for a paint
    /// target.
    rest: [4]f32 = @splat(0),
    /// The node's value at play, where a capturing tween starts.
    capture: [4]f32 = @splat(0),
    last: [4]f32 = @splat(0),
};

const Player = struct {
    generation: u32 = 0,
    live: bool = false,
    status: Status = .playing,
    /// Index in `Model.clips` of the clip playing now, and of the one `play` named (they differ after a `then`).
    clip: u32 = 0,
    played: u32 = 0,
    document: u32 = 0,
    /// The node id of the clip's root: a track's node id is `base + track.node`.
    base: Id = 0,
    time: f32 = 0,
    speed: f32 = 1,
    /// Passes left, the current one included; 0 repeats for ever.
    passes: u32 = 1,
    /// Keys before `time`, while playing forwards.
    key: u32 = 0,
    /// Play order, so the oldest held player gives its slot up first.
    order: u64 = 0,
    /// For a clip a state transition played: the state category (borrowed from the model). Null for `play`.
    category: ?[]const u8 = null,
};

pub const Table = struct {
    players: []Player = &.{},
    /// `stride` track states per player.
    tracks: []TrackState = &.{},
    stride: u32 = 0,
    events: []Event = &.{},
    event_head: u32 = 0,
    event_len: u32 = 0,
    /// Events lost to a full queue.
    events_dropped: u64 = 0,
    bursts: [burst_capacity]Id = undefined,
    burst_len: u32 = 0,
    /// Bursts lost to a full queue.
    bursts_dropped: u64 = 0,
    order: u64 = 0,
    live: u32 = 0,
    /// Per document: how many nodes an instance of a component with clips has (0 for the others), to check that an
    /// instance's nodes line up with the clip's.
    doc_nodes: []u32 = &.{},

    /// Empty when no document of the model has a clip.
    pub fn init(a: Allocator, model: uib.Model) Allocator.Error!Table {
        if (model.clips.len == 0) return .{};
        var stride: u32 = 1;
        for (model.clips) |c| stride = @max(stride, c.tracks.len);
        var table: Table = .{ .stride = stride };
        errdefer table.deinit(a);
        table.doc_nodes = try a.alloc(u32, model.documents.len);
        for (model.documents, table.doc_nodes, 0..) |d, *n, i| {
            n.* = 0;
            if (d.kind != .component or d.clip_names.len == 0) continue;
            const count = uib.countInstances(a, model, @intCast(i), null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            n.* = std.math.cast(u32, count) orelse 0;
        }
        try table.reserve(a, default_players, default_events);
        return table;
    }

    pub fn deinit(table: *Table, a: Allocator) void {
        a.free(table.doc_nodes);
        a.free(table.players);
        a.free(table.tracks);
        a.free(table.events);
        table.* = .{};
    }

    /// Grows the players and the event queue to at least these sizes. Handles stay valid.
    pub fn reserve(table: *Table, a: Allocator, players: u32, events: u32) Allocator.Error!void {
        if (table.stride == 0) return;
        if (players > table.players.len) {
            const grown = try a.alloc(Player, players);
            errdefer a.free(grown);
            const tracks = try a.alloc(TrackState, @as(usize, players) * table.stride);
            @memcpy(grown[0..table.players.len], table.players);
            @memset(grown[table.players.len..], .{});
            @memcpy(tracks[0..table.tracks.len], table.tracks);
            a.free(table.players);
            a.free(table.tracks);
            table.players = grown;
            table.tracks = tracks;
        }
        if (events > table.events.len) {
            const grown = try a.alloc(Event, events);
            for (0..table.event_len) |i| grown[i] = table.events[(table.event_head + i) % table.events.len];
            a.free(table.events);
            table.events = grown;
            table.event_head = 0;
        }
    }

    fn find(table: *const Table, h: Handle) ?usize {
        if (h.slot >= table.players.len) return null;
        const p = table.players[h.slot];
        return if (p.live and p.generation == h.generation) h.slot else null;
    }

    fn handleOf(table: *const Table, slot: usize) Handle {
        return .{ .slot = @intCast(slot), .generation = table.players[slot].generation };
    }

    fn states(table: *Table, slot: usize) []TrackState {
        return table.tracks[slot * table.stride ..][0..table.stride];
    }

    fn push(table: *Table, e: Event) void {
        if (table.event_len == table.events.len) {
            table.events_dropped +%= 1;
            return;
        }
        table.events[(table.event_head + table.event_len) % table.events.len] = e;
        table.event_len += 1;
    }

    pub fn poll(table: *Table) ?Event {
        if (table.event_len == 0) return null;
        const e = table.events[table.event_head];
        table.event_head = @intCast((table.event_head + 1) % table.events.len);
        table.event_len -= 1;
        return e;
    }

    /// The particle nodes keys started since the last call, oldest first; `gk_ui_fx.Fx.step` starts them. Valid until
    /// the next step of the clips.
    pub fn takeBursts(table: *Table) []const Id {
        const out = table.bursts[0..table.burst_len];
        table.burst_len = 0;
        return out;
    }

    /// Players still advancing (playing, not paused or held).
    pub fn playing(table: *const Table) usize {
        var n: usize = 0;
        for (table.players) |p| n += @intFromBool(p.live and p.status == .playing);
        return n;
    }
};

// ---- targets and channels ----------------------------------------------------------------------------------------

fn lanesOf(target: Target) usize {
    return switch (target.valueKind()) {
        .number, .boolean => 1,
        .pair => 2,
        .color => 4,
    };
}

fn isPaint(target: Target) bool {
    return switch (target) {
        .offset, .offset_x, .offset_y, .scale, .scale_x, .scale_y, .squash, .rotation, .tint => true,
        else => false,
    };
}

/// The values a track takes from other writers. A squash and a scale both write the paint scale, so they go together.
pub fn claimBits(target: Target) u32 {
    return switch (target) {
        .scale, .scale_x, .scale_y, .squash => Target.channels(.scale) | Target.channels(.squash),
        else => target.channels(),
    };
}

fn targetProperty(target: Target) ?schema.Property {
    return switch (target) {
        .alpha => .alpha,
        .visible => .visible,
        .fill_amount => .fill_amount,
        .tile_offset => .tile_offset,
        .w => .w,
        .h => .h,
        // M5: a material parameter target names no property; its value goes to the node's own parameter block.
        else => null,
    };
}

/// The clip values a write of `prop` takes over; 0 when no clip target writes it.
pub fn propertyBits(prop: schema.Property) u32 {
    const target: Target = switch (prop) {
        .alpha => .alpha,
        .visible => .visible,
        .fill_amount => .fill_amount,
        .tile_offset => .tile_offset,
        .w => .w,
        .h => .h,
        else => return 0,
    };
    return claimBits(target);
}

/// The clip values a motion bound to `channel` takes over.
pub fn bindBits(channel: motion_bind.Target.Channel) u32 {
    return switch (channel) {
        .property => |prop| propertyBits(prop),
        .scale => claimBits(.scale),
        .paint_offset => claimBits(.offset),
        .paint_rotation => claimBits(.rotation),
        .paint_tint => claimBits(.tint),
    };
}

/// The clip values a direct paint write of these channels takes over.
pub fn paintBits(channels: Tree.PaintChannels) u32 {
    var bits: u32 = 0;
    if (channels.scale) bits |= claimBits(.scale);
    if (channels.offset) bits |= claimBits(.offset);
    if (channels.rotation) bits |= claimBits(.rotation);
    if (channels.tint) bits |= claimBits(.tint);
    return bits;
}

pub const all_paint_bits: u32 = paintBits(.{ .scale = true, .offset = true, .rotation = true, .tint = true });

fn neutral(target: Target) [4]f32 {
    return switch (target) {
        .scale, .scale_x, .scale_y, .squash => .{ 1, 0, 0, 0 },
        .tint => @splat(1),
        else => @splat(0),
    };
}

/// The node's value of `target` now, in the target's lanes.
fn current(t: *const Tree, index: Index, target: Target) [4]f32 {
    const p = t.nodes[index].paint;
    return switch (target) {
        .offset => .{ p.dx, p.dy, 0, 0 },
        .offset_x => .{ p.dx, 0, 0, 0 },
        .offset_y => .{ p.dy, 0, 0, 0 },
        .scale, .scale_x => .{ p.sx, 0, 0, 0 },
        .scale_y => .{ p.sy, 0, 0, 0 },
        // A squash cannot be read back out of the scale: it starts at rest.
        .squash => .{ 1, 0, 0, 0 },
        .rotation => .{ p.rotation, 0, 0, 0 },
        .tint => .{ unit(p.tint.r), unit(p.tint.g), unit(p.tint.b), unit(p.tint.a) },
        else => blk: {
            const prop = targetProperty(target).?;
            const value = schema.property(t.nodes[index].p, prop) orelse break :blk @splat(0);
            if (value == .boolean) break :blk .{ @floatFromInt(@intFromBool(value.boolean)), 0, 0, 0 };
            break :blk if (transition.lane(prop, value)) |l| l.v else @splat(0);
        },
    };
}

fn unit(channel: u8) f32 {
    return @as(f32, @floatFromInt(channel)) / 255;
}

// ---- evaluation (pure in the clip time) --------------------------------------------------------------------------

fn tweenValue(model: uib.Model, b: uib.Block, from: [4]f32, time: f32) [4]f32 {
    if (b.duration == 0 or time >= b.start + b.duration) return b.to;
    const progress = @max(0, (time - b.start) / b.duration);
    const e = if (b.curve != uib.no_index)
        (motion.Curve{ .keys = model.curves[b.curve].keys.of(motion.Key, model.curve_keys) }).evaluate(progress)
    else
        motion.evaluate(b.ease, progress);
    var v: [4]f32 = undefined;
    for (&v, from, b.to) |*out, x, y| out.* = x + (y - x) * e;
    return v;
}

/// An oscillation `age` seconds into its block, per lane.
fn oscillation(b: uib.Block, age: f32, lanes: usize) [4]f32 {
    var out: [4]f32 = @splat(0);
    switch (b.kind) {
        .ring => {
            const w = motion.wobble(age, b.hz, b.decay);
            for (out[0..lanes], b.to[0..lanes]) |*v, amount| v.* = amount * w;
        },
        .wobble => {
            const progress = age / b.duration;
            const fade: f32 = switch (b.fade) {
                .none => 1,
                .in => progress,
                .out => 1 - progress,
            };
            const w = dmath.sin(std.math.tau * b.hz * age) * fade;
            for (out[0..lanes], b.to[0..lanes]) |*v, amount| v.* = amount * w;
        },
        .shake => {
            // gk_motion's shake noise: one seeded draw per lane, redrawn `hz` times a second, fading linearly.
            const sample: u64 = @intFromFloat(@min(@floor(@as(f64, age) * b.hz), 1e18));
            var rng = Rng.init(@as(u64, b.seed) ^ (sample *% 0x9e3779b97f4a7c15));
            const fade = 1 - std.math.clamp(age / b.duration, 0, 1);
            for (out[0..lanes], b.to[0..lanes]) |*v, amount| v.* = amount * (rng.float01() * 2 - 1) * fade;
        },
        .tween => unreachable,
    }
    return out;
}

fn lastTween(blocks: []const uib.Block) u32 {
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        if (blocks[i].kind == .tween) return @intCast(i);
    }
    return none;
}

fn regionOf(blocks: []const uib.Block, s: *const TrackState, time: f32) Region {
    if (time < blocks[0].start) return .before;
    if (time >= s.end) return .after;
    return .inside;
}

/// The track's value at `time`. Moves the cursor from where it was, so playing reads one or two blocks per frame.
fn evaluate(model: uib.Model, blocks: []const uib.Block, s: *TrackState, lanes: usize, time: f32) [4]f32 {
    while (s.cursor < blocks.len and blocks[s.cursor].start <= time) : (s.cursor += 1) {
        if (blocks[s.cursor].kind == .tween) s.tween = s.cursor;
    }
    while (s.cursor > 0 and blocks[s.cursor - 1].start > time) {
        s.cursor -= 1;
        if (s.tween == s.cursor) s.tween = lastTween(blocks[0..s.cursor]);
    }
    var v = if (s.tween != none) blk: {
        const b = blocks[s.tween];
        break :blk tweenValue(model, b, if (b.capture) s.capture else b.from, time);
    } else if (s.first_tween != none) blk: {
        // Before its first tween a track shows where that tween starts; a step only applies at its time.
        const b = blocks[s.first_tween];
        break :blk if (b.duration == 0) s.rest else if (b.capture) s.capture else b.from;
    } else s.rest;
    if (s.has_oscillation) for (blocks[0..s.cursor]) |b| {
        if (b.kind == .tween or time >= b.start + b.duration) continue;
        const add = oscillation(b, time - b.start, lanes);
        for (v[0..lanes], add[0..lanes]) |*x, y| x.* += y;
    };
    return v;
}

// ---- writing -------------------------------------------------------------------------------------------------------

fn writeProperty(t: *Tree, index: Index, target: Target, v: [4]f32) void {
    const value: schema.Value = switch (target) {
        .alpha => .{ .byte = transition.channel(v[0]) },
        .visible => .{ .boolean = v[0] != 0 },
        .fill_amount => .{ .number = v[0] },
        .tile_offset => .{ .pair = .{ v[0], v[1] } },
        .w, .h => .{ .size = .{ .px = v[0] } },
        // M5: a material parameter writes the node's own parameter block here.
        else => unreachable,
    };
    t.clipWriteProperty(index, targetProperty(target).?, value);
}

/// Composes the owned paint tracks of one node (`tracks` are all of that node's tracks) into its paint transform.
/// `restore` writes their rest values and takes the clip's pivot back.
fn writePaint(t: *Tree, index: Index, tracks: []const uib.Track, states_: []const TrackState, restore: bool) void {
    var p = t.nodes[index].paint;
    var scale: [2]f32 = .{ 1, 1 };
    var squash: f32 = 1;
    var scaled = false;
    var pivot: ?[2]f32 = null;
    var any = false;
    for (tracks, states_) |track, s| {
        if (!s.owned or !isPaint(track.target)) continue;
        any = true;
        if (s.pivot) |pv| pivot = pv;
        const v = if (restore) neutral(track.target) else s.last;
        switch (track.target) {
            .offset => {
                p.dx = v[0];
                p.dy = v[1];
            },
            .offset_x => p.dx = v[0],
            .offset_y => p.dy = v[0],
            .scale => {
                scale = .{ v[0], v[0] };
                scaled = true;
            },
            .scale_x => {
                scale[0] = v[0];
                scaled = true;
            },
            .scale_y => {
                scale[1] = v[0];
                scaled = true;
            },
            .squash => {
                squash = @max(v[0], 1e-4);
                scaled = true;
            },
            .rotation => p.rotation = v[0],
            .tint => p.tint = .{
                .r = transition.channel(v[0] * 255),
                .g = transition.channel(v[1] * 255),
                .b = transition.channel(v[2] * 255),
                .a = transition.channel(v[3] * 255),
            },
            else => unreachable,
        }
    }
    if (!any) return;
    if (scaled) {
        p.sx = Tree.nonZeroScale(scale[0] / squash);
        p.sy = Tree.nonZeroScale(scale[1] * squash);
    }
    if (pivot) |pv| p.pivot = if (restore) null else pv;
    t.clipWritePaint(index, p);
}

/// Evaluates every owned track of the player at its time and writes the values that changed.
fn apply(t: *Tree, slot: usize) void {
    const table = &t.clips;
    const p = &table.players[slot];
    const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
    const states_ = table.states(slot)[0..tracks.len];
    var i: usize = 0;
    while (i < tracks.len) {
        const node = tracks[i].node;
        const index = t.slot(p.base + node);
        var j = i;
        var paint = false;
        while (j < tracks.len and tracks[j].node == node) : (j += 1) {
            const s = &states_[j];
            if (!s.owned) continue;
            const track = tracks[j];
            const blocks = track.blocks.of(uib.Block, t.model.blocks);
            const region = regionOf(blocks, s, p.time);
            if (s.written and region == s.region and region != .inside) continue;
            s.region = region;
            const v = evaluate(t.model, blocks, s, lanesOf(track.target), p.time);
            if (s.written and std.mem.eql(f32, &v, &s.last)) continue;
            s.last = v;
            s.written = true;
            if (isPaint(track.target)) {
                paint = true;
            } else if (index) |at| writeProperty(t, at, track.target, v);
        }
        if (paint) if (index) |at| writePaint(t, at, tracks[i..j], states_[i..j], false);
        i = j;
    }
}

fn restoreAll(t: *Tree, slot: usize) void {
    const table = &t.clips;
    const p = table.players[slot];
    const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
    const states_ = table.states(slot)[0..tracks.len];
    var i: usize = 0;
    while (i < tracks.len) {
        const node = tracks[i].node;
        const index = t.slot(p.base + node);
        var j = i;
        while (j < tracks.len and tracks[j].node == node) : (j += 1) {
            if (!states_[j].owned or isPaint(tracks[j].target)) continue;
            if (index) |at| writeProperty(t, at, tracks[j].target, states_[j].rest);
        }
        if (index) |at| writePaint(t, at, tracks[i..j], states_[i..j], true);
        i = j;
    }
}

// ---- writers --------------------------------------------------------------------------------------------------------

/// Another writer took the values `bits` of node `node` over: the players (but `except`) stop writing them. A held
/// player left with nothing to hold is freed.
pub fn release(t: *Tree, node: Id, bits: u32, except: ?usize) void {
    const table = &t.clips;
    if (table.live == 0 or bits == 0) return;
    for (table.players, 0..) |*p, slot| {
        if (!p.live or slot == except) continue;
        const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
        if (node < p.base or node - p.base >= std.math.maxInt(u32)) continue;
        const local: u32 = @intCast(node - p.base);
        const states_ = table.states(slot);
        var owned = false;
        for (tracks, states_[0..tracks.len]) |track, *s| {
            if (track.node == local and claimBits(track.target) & bits != 0) s.owned = false;
            owned = owned or s.owned;
        }
        if (!owned and p.status == .held) free(table, slot);
    }
}

fn free(table: *Table, slot: usize) void {
    table.players[slot].live = false;
    table.live -= 1;
}

/// Starts clip `index` on the player in `slot` at its time: takes each track's values from other writers, reads the
/// values to start from and to restore, and writes the pose of that time.
fn begin(t: *Tree, slot: usize, index: u32) void {
    const table = &t.clips;
    const p = &table.players[slot];
    p.clip = index;
    const clip = t.model.clips[index];
    const tracks = clip.tracks.of(uib.Track, t.model.tracks);
    const pivots = clip.pivots.of(uib.Pivot, t.model.pivots);
    for (tracks, table.states(slot)[0..tracks.len]) |track, *s| {
        const node = p.base + track.node;
        t.clipClaim(node, track.target, claimBits(track.target), slot);
        const blocks = track.blocks.of(uib.Block, t.model.blocks);
        s.* = .{};
        for (blocks, 0..) |b, k| {
            s.end = @max(s.end, b.start + b.duration);
            if (b.kind != .tween) s.has_oscillation = true else if (s.first_tween == none) s.first_tween = @intCast(k);
        }
        for (pivots) |pv| if (pv.node == track.node) {
            s.pivot = pv.pivot;
        };
        if (t.slot(node)) |at| {
            s.capture = current(t, at, track.target);
            s.rest = if (isPaint(track.target)) neutral(track.target) else s.capture;
        }
    }
    p.key = keyIndex(t.model, clip, p.time);
    apply(t, slot);
}

// ---- events -------------------------------------------------------------------------------------------------------

/// Keys before `time`.
fn keyIndex(model: uib.Model, clip: uib.Clip, time: f32) u32 {
    var k: u32 = 0;
    for (clip.keys.of(uib.ClipKey, model.clip_keys)) |key| k += @intFromBool(key.time < time);
    return k;
}

fn report(t: *Tree, slot: usize, key: uib.ClipKey, skipped: bool) void {
    const table = &t.clips;
    const p = table.players[slot];
    const burst: ?Id = if (key.burst != uib.no_index) p.base + key.burst else null;
    if (burst) |id| {
        if (table.burst_len < burst_capacity) {
            table.bursts[table.burst_len] = id;
            table.burst_len += 1;
        } else table.bursts_dropped +%= 1;
    }
    table.push(.{
        .kind = .key,
        .handle = table.handleOf(slot),
        .document = p.document,
        .clip = p.clip - t.model.documents[p.document].first_clip,
        .event = key.event,
        .time = key.time,
        .skipped = skipped,
        .burst = burst,
    });
}

/// Reports the keys from the player's time up to `to` going forwards (`to` itself when `closed`).
fn reportForward(t: *Tree, slot: usize, to: f32, closed: bool, skipped: bool) void {
    const p = &t.clips.players[slot];
    const keys = t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys);
    while (p.key < keys.len and (keys[p.key].time < to or (closed and keys[p.key].time == to))) : (p.key += 1)
        report(t, slot, keys[p.key], skipped);
}

/// Reports the keys from the player's time down to `to` going backwards, latest first (`to` itself when `closed`).
fn reportBackward(t: *Tree, slot: usize, to: f32, closed: bool, skipped: bool) void {
    const p = t.clips.players[slot];
    const keys = t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys);
    var k = keys.len;
    while (k > 0) {
        k -= 1;
        const at = keys[k].time;
        if (at > p.time) continue;
        if (at < to or (!closed and at == to)) break;
        report(t, slot, keys[k], skipped);
    }
}

fn ended(t: *Tree, slot: usize) void {
    const table = &t.clips;
    const p = table.players[slot];
    table.push(.{
        .kind = .ended,
        .handle = table.handleOf(slot),
        .document = p.document,
        .clip = p.clip - t.model.documents[p.document].first_clip,
        .time = p.time,
    });
}

/// The player reached the end of its last pass, at `p.time`. Forwards into a clip with `then`, the next clip starts and
/// returns true; otherwise the player holds (or is freed when it owns nothing).
fn finish(t: *Tree, slot: usize, forwards: bool) bool {
    const table = &t.clips;
    const p = &table.players[slot];
    apply(t, slot);
    ended(t, slot);
    const then = t.model.clips[p.clip].then;
    if (forwards and then != uib.no_index) {
        p.time = 0;
        p.passes = if (t.model.clips[then].loop) 0 else 1;
        begin(t, slot, then);
        return true;
    }
    p.status = .held;
    for (table.states(slot)[0..t.model.clips[p.clip].tracks.len]) |s| if (s.owned) return false;
    free(table, slot);
    return false;
}

/// Moves the player by `delta` clip seconds, reporting the keys it passes, wrapping loops and following `then`.
fn advance(t: *Tree, slot: usize, delta: f32) void {
    const p = &t.clips.players[slot];
    var rest = delta;
    // A step many passes long skips the whole passes in its middle without their keys, rather than walk them.
    const first = t.model.clips[p.clip].length;
    if (@abs(rest) > 4 * first) {
        var whole = @floor(@abs(rest) / first) - 2;
        if (p.passes != 0) whole = @min(whole, @as(f32, @floatFromInt(p.passes - 1)));
        if (p.passes != 0) p.passes -= @intFromFloat(whole);
        rest -= std.math.copysign(whole * first, rest);
    }
    // A chain of `then` clips shorter than the step stops after a bounded number of hops.
    var hops: u32 = 0;
    while (rest != 0 and p.live and p.status == .playing and hops < 64) : (hops += 1) {
        const length = t.model.clips[p.clip].length;
        if (rest > 0) {
            const to = p.time + rest;
            if (to < length) {
                reportForward(t, slot, to, false, false);
                p.time = to;
                break;
            }
            reportForward(t, slot, length, true, false);
            rest = to - length;
            if (p.passes != 1) {
                if (p.passes > 1) p.passes -= 1;
                p.time = 0;
                p.key = 0;
                continue;
            }
            p.time = length;
            if (!finish(t, slot, true)) break;
        } else {
            const to = p.time + rest;
            if (to > 0) {
                reportBackward(t, slot, to, false, false);
                p.time = to;
                p.key = keyIndex(t.model, t.model.clips[p.clip], to);
                break;
            }
            reportBackward(t, slot, 0, true, false);
            rest = to;
            if (p.passes != 1) {
                if (p.passes > 1) p.passes -= 1;
                p.time = length;
                p.key = keyIndex(t.model, t.model.clips[p.clip], length);
                continue;
            }
            p.time = 0;
            p.key = 0;
            _ = finish(t, slot, false);
            break;
        }
    }
}

// ---- the public calls (`Screen.play` and on) -------------------------------------------------------------------------

/// Plays clip `id` of the screen's document, or of the component instance or item `options.on`. Starting it takes the
/// values its tracks write from every other writer (a running state transition, a bound motion, another clip), and the
/// pose at its start time is written at once. Playing a clip that already plays on the same root restarts it (the old
/// handle goes stale). A full table first frees its oldest held clip.
pub fn play(t: *Tree, id: u32, options: Options) Error!Handle {
    if (!std.math.isFinite(options.speed)) return error.InvalidArgument;
    if (options.start_at) |at| if (!std.math.isFinite(at)) return error.InvalidArgument;
    var base: Id = 0;
    var doc = t.document_index;
    if (options.on) |on| {
        doc = rootDocument(t, t.slot(on) orelse return error.UnknownNode) orelse return error.UnknownNode;
        base = on;
    }
    const d = t.model.documents[doc];
    if (id >= d.clip_names.len) return error.UnknownClip;
    // M8: with `t.fx_reduced_motion` on, play `clips[index].reduced` here instead (docs/ui-stack.md, "Playing clips").
    const index = d.first_clip + id;
    const slot = try claimSlot(t, base, index, null);
    start(t, slot, doc, base, index, options);
    return t.clips.handleOf(slot);
}

/// A free player for `index` on `base`: the one already playing it there, a free one, or the oldest held one.
fn claimSlot(t: *Tree, base: Id, index: u32, category: ?[]const u8) Error!usize {
    const table = &t.clips;
    if (table.players.len == 0) return error.UnknownClip;
    var free_slot: ?usize = null;
    var oldest: ?usize = null;
    for (table.players, 0..) |p, slot| {
        if (!p.live) {
            if (free_slot == null) free_slot = slot;
            continue;
        }
        if (p.base == base and p.played == index and sameCategory(p.category, category)) {
            // Playing it again restarts it: put its rest values back first, so the new run captures those and not a
            // mid-flight pose (`stop(restore)` would otherwise leave the node there).
            restoreAll(t, slot);
            free(table, slot);
            return slot;
        }
        if (p.status == .held and (oldest == null or p.order < table.players[oldest.?].order)) oldest = slot;
    }
    const slot = free_slot orelse oldest orelse return error.CapacityExceeded;
    if (table.players[slot].live) free(table, slot);
    return slot;
}

fn start(t: *Tree, slot: usize, doc: u32, base: Id, index: u32, options: Options) void {
    const table = &t.clips;
    const clip = t.model.clips[index];
    const p = &table.players[slot];
    table.order +%= 1;
    p.* = .{
        .generation = p.generation +% 1,
        .live = true,
        .clip = index,
        .played = index,
        .document = doc,
        .base = base,
        .speed = options.speed,
        .time = std.math.clamp(options.start_at orelse if (options.speed < 0) clip.length else 0, 0, clip.length),
        .passes = options.loops orelse @intFromBool(!clip.loop),
        .order = table.order,
    };
    table.live += 1;
    begin(t, slot, index);
}

fn sameCategory(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return schema.eql(a.?, b.?);
}

/// M4: what selecting a state of `category` (borrowed from the model) on node `index` does to clips. A clip that an
/// earlier state of the same node and category played stops: the values the new state or its clip took over stay with
/// them, and its other values go back to rest. When the state's transition names a clip of the node's document
/// (`clip_name`), that clip plays from the start; a document without a clip of that name applies the state at once.
pub fn selectState(t: *Tree, index: Index, category: []const u8, clip_name: ?[]const u8) void {
    const table = &t.clips;
    if (table.players.len == 0) return;
    const base = t.publicId(index);
    var earlier: [8]Handle = undefined;
    var earlier_len: usize = 0;
    for (table.players, 0..) |p, slot| {
        if (!p.live or p.base != base or !sameCategory(p.category, category)) continue;
        if (earlier_len < earlier.len) {
            earlier[earlier_len] = table.handleOf(slot);
            earlier_len += 1;
        } else free(table, slot);
    }
    if (clip_name) |name| play: {
        const doc = rootDocument(t, index) orelse break :play;
        const d = t.model.documents[doc];
        const clip = d.first_clip + (clipId(d, name) orelse break :play);
        const slot = claimSlot(t, base, clip, category) catch break :play;
        start(t, slot, doc, base, clip, .{});
        table.players[slot].category = category;
    }
    for (earlier[0..earlier_len]) |h| _ = stop(t, h, true);
}

pub fn pause(t: *Tree, h: Handle) Error!void {
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    if (p.status == .playing) p.status = .paused;
}

/// Plays a paused clip on from where it stopped.
pub fn unpause(t: *Tree, h: Handle) Error!void {
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    if (p.status == .paused) p.status = .playing;
}

/// Sets the speed (negative plays backwards). A held clip whose new direction leads away from where it stopped plays
/// again.
pub fn setSpeed(t: *Tree, h: Handle, speed: f32) Error!void {
    if (!std.math.isFinite(speed)) return error.InvalidArgument;
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    p.speed = speed;
    if (p.status != .held) return;
    const length = t.model.clips[p.clip].length;
    if ((speed > 0 and p.time < length) or (speed < 0 and p.time > 0)) {
        p.status = .playing;
        p.passes = 1;
    }
}

/// Plays the clip the other way from where it is.
pub fn reverse(t: *Tree, h: Handle) Error!void {
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    try setSpeed(t, h, -t.clips.players[slot].speed);
}

pub const SeekOptions = struct {
    /// Report the keys between the old and the new time. Off for a scrub.
    events: bool = false,
};

/// Moves the clip to `seconds` (clamped to its length) and writes that pose now. It keeps playing or stays paused; a
/// held clip moved short of its end is paused there.
pub fn seek(t: *Tree, h: Handle, seconds: f32, options: SeekOptions) Error!void {
    if (!std.math.isFinite(seconds)) return error.InvalidArgument;
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    const clip = t.model.clips[p.clip];
    const to = std.math.clamp(seconds, 0, clip.length);
    if (options.events) {
        if (to > p.time) reportForward(t, slot, to, false, false) else if (to < p.time) reportBackward(t, slot, to, false, false);
    }
    p.time = to;
    p.key = keyIndex(t.model, clip, to);
    if (p.status == .held and to > 0 and to < clip.length) p.status = .paused;
    apply(t, slot);
}

/// Jumps to the end in the direction of play (the start when playing backwards), reports the keys in between marked
/// `skipped`, and ends there: a clip with `then` starts the next clip from its beginning. A looping clip ends too.
pub fn skip(t: *Tree, h: Handle) Error!void {
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    const length = t.model.clips[p.clip].length;
    const forwards = p.speed >= 0;
    if (forwards) {
        reportForward(t, slot, length, true, true);
        p.time = length;
    } else {
        reportBackward(t, slot, 0, true, true);
        p.time = 0;
        p.key = 0;
    }
    p.passes = 1;
    if (p.status == .held) return apply(t, slot);
    _ = finish(t, slot, forwards);
}

/// Stops the clip. With `restore` the values it still writes go back to rest: paint targets to neutral, properties to
/// their values when it started. Without, they stay where they are. False for a stale handle.
pub fn stop(t: *Tree, h: Handle, restore: bool) bool {
    const slot = t.clips.find(h) orelse return false;
    if (restore) restoreAll(t, slot);
    free(&t.clips, slot);
    return true;
}

pub fn timeOf(t: *const Tree, h: Handle) ?f32 {
    const slot = t.clips.find(h) orelse return null;
    return t.clips.players[slot].time;
}

pub fn statusOf(t: *const Tree, h: Handle) ?Status {
    const slot = t.clips.find(h) orelse return null;
    return t.clips.players[slot].status;
}

/// Advances every playing clip by `dt` seconds and writes what changed. Allocation-free. Zero, negative and NaN steps
/// do nothing; infinity skips every clip that ends to its end.
pub fn step(t: *Tree, dt: f32) void {
    const table = &t.clips;
    if (table.live == 0) return;
    if (dt == std.math.inf(f32)) {
        for (table.players, 0..) |p, slot| {
            if (p.live and p.status == .playing and p.passes != 0) skip(t, table.handleOf(slot)) catch unreachable;
        }
        return;
    }
    if (!(dt > 0) or !std.math.isFinite(dt)) return;
    for (table.players, 0..) |*p, slot| {
        if (!p.live or p.status != .playing) continue;
        if (t.slot(p.base) == null) {
            free(table, slot);
            continue;
        }
        advance(t, slot, dt * p.speed);
        if (p.live) apply(t, slot);
    }
}

/// Frees the players whose root node is gone (a removed item). Their values went with it.
pub fn dropStale(t: *Tree) void {
    const table = &t.clips;
    for (table.players, 0..) |p, slot| {
        if (p.live and t.slot(p.base) == null) free(table, slot);
    }
}

/// A playing, paused or held clip as hot reload carries it to a new tree of the same document.
pub const Carried = struct {
    /// The clip played (not the one it moved on to with `then`), by name.
    name: []const u8,
    /// The clip playing now, by name; equal to `name` unless `then` moved on.
    now: []const u8,
    /// The state category for a clip a state played, null for `play`.
    category: ?[]const u8,
    status: Status,
    time: f32,
    speed: f32,
    passes: u32,
    /// The handle, kept on the new tree.
    handle: Handle,
};

/// The screen-root clips of `t` (clips on items are not carried), oldest first, for `carryTo`. Each is then stopped
/// with its values restored, so the old tree's written values hold no clip pose.
pub fn takeForReload(t: *Tree, out: []Carried) usize {
    const table = &t.clips;
    var n: usize = 0;
    var last: u64 = 0;
    while (n < out.len) {
        var next: ?usize = null;
        for (table.players, 0..) |p, slot| {
            if (!p.live or p.base != 0 or p.order <= last) continue;
            if (next == null or p.order < table.players[next.?].order) next = slot;
        }
        const slot = next orelse break;
        const p = table.players[slot];
        last = p.order;
        const d = t.model.documents[p.document];
        out[n] = .{
            .name = d.clip_names[p.played - d.first_clip],
            .now = d.clip_names[p.clip - d.first_clip],
            .category = p.category,
            .status = p.status,
            .time = p.time,
            .speed = p.speed,
            .passes = p.passes,
            .handle = table.handleOf(slot),
        };
        n += 1;
    }
    for (table.players, 0..) |p, slot| {
        if (p.live and p.base == 0) _ = stop(t, table.handleOf(slot), true);
    }
    return n;
}

/// Plays a carried clip on the new tree at the same time, speed and state, without events, under the same handle when
/// its slot is free. False when the document no longer has a clip of that name.
pub fn carryTo(t: *Tree, c: Carried) bool {
    const table = &t.clips;
    const d = t.model.documents[t.document_index];
    const played = clipId(d, c.name) orelse return false;
    const now = clipId(d, c.now) orelse return false;
    const index = d.first_clip + played;
    // The state's category, borrowed from the new model.
    const category: ?[]const u8 = if (c.category) |name| canonicalCategory(t, name) orelse return false else null;
    // Replaying the state selections may have started this clip already.
    for (table.players, 0..) |p, slot| {
        if (p.live and p.base == 0 and p.played == index and sameCategory(p.category, category)) free(table, slot);
    }
    const same = c.handle.slot < table.players.len and !table.players[c.handle.slot].live;
    const slot = if (same) c.handle.slot else claimSlot(t, 0, index, category) catch return false;
    start(t, slot, t.document_index, 0, index, .{ .speed = c.speed });
    const p = &table.players[slot];
    if (same) p.generation = c.handle.generation;
    p.category = category;
    if (now != played) begin(t, slot, d.first_clip + now);
    p.passes = c.passes;
    p.status = c.status;
    p.time = std.math.clamp(c.time, 0, t.model.clips[p.clip].length);
    p.key = keyIndex(t.model, t.model.clips[p.clip], p.time);
    apply(t, slot);
    return true;
}

/// The document whose clips play on node `index`: the screen's for its root, a component's for an instance or item of
/// it. Null for any other node, and for an instance whose nodes do not line up with the component's own (children
/// were mounted into it from the screen).
fn rootDocument(t: *const Tree, index: Index) ?u32 {
    if (index == 0) return t.document_index;
    const doc = t.nodes[index].state_doc orelse return null;
    const count = if (t.clips.doc_nodes.len == 0) 0 else t.clips.doc_nodes[doc];
    if (count == 0) return null;
    // An item is a copy of the component's own nodes.
    if (index >= t.static_count) return doc;
    const end = index + count;
    if (end > t.static_count or !within(t, end - 1, index)) return null;
    if (end < t.static_count and within(t, end, index)) return null;
    return doc;
}

fn within(t: *const Tree, index: Index, root: Index) bool {
    var at: ?Index = index;
    while (at) |i| : (at = t.nodes[i].parent) if (i == root) return true;
    return false;
}

fn clipId(d: uib.Document, name: []const u8) ?u32 {
    for (d.clip_names, 0..) |n, i| if (schema.eql(n, name)) return @intCast(i);
    return null;
}

fn canonicalCategory(t: *const Tree, name: []const u8) ?[]const u8 {
    for (t.document.states) |c| if (schema.eql(c.name, name)) return c.name;
    return null;
}
