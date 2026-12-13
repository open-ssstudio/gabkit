//! Clip playback (docs/ui-stack.md, "Playing clips"): the players a tree keeps, the value of a baked track at a clip time,
//! and the events a player reports. The tree owns the table (`Tree.clips`) and every write goes through it, beside the
//! state transitions and bound motions; clips do not use the `gk_motion.Motions` bank, but they share its easing, its
//! ring (`gk_motion.wobble`) and its shake noise.
//!
//! A track's value is a pure function of the clip time, so play, seek, reverse and scrub need no other state: the tween
//! block that started last at or before the time (holding its `to` after it ends; before the first tween, that tween's
//! `from`, or the track's base when the first tween is a step), plus every oscillation block running at that time. The
//! base is the node's value when the clip started for a property, and rest (no offset, scale 1...) for a paint target.
//! Per-track cursors make finding those blocks and the keys cheap: a frame walks no block or key list. A loaded blob was
//! checked by the reader, so nothing is checked per frame, and nothing allocates after the table is made.
//!
//! Restoring (`stop(restore)`, a state switch, a restart) puts back the authored screen: each track keeps the value to
//! restore (`rest`), which a `then` chain hands from clip to clip, and the tracks a clip of the chain no longer keys stay
//! on the player's restore list until the chain stops.
const std = @import("std");
const schema = @import("schema.zig");
const uib = @import("uib.zig");
const tree_mod = @import("tree.zig");
const transition = @import("transition.zig");
const motion_bind = @import("motion_bind.zig");
const node_material = @import("node_material.zig");
const motion = @import("gk_motion");
const dmath = @import("gk_dmath");
const Rng = @import("gk_rng").Rng;
const Tree = tree_mod.Tree;
const Id = tree_mod.Id;
const Index = tree_mod.Index;
const Allocator = std.mem.Allocator;

/// What a clip track animates: a paint channel or a property of its node (`schema.ClipTarget`).
pub const Target = schema.ClipTarget;
const none: u32 = std.math.maxInt(u32);

/// Players a tree holds until `Screen.reserveClips` raises it.
pub const default_players: u32 = 16;
/// Clip events that wait to be polled; while the queue is full, new ones are dropped.
pub const default_events: u32 = 32;
/// Particle starts from keys that wait for the next `gk_ui_fx.Fx.step`.
pub const burst_capacity = 16;
/// Sound and haptic cues from keys that wait for `Screen.takeClipCues`, until the next `step`.
pub const cue_capacity = 16;

/// What a key with a sound or a haptic id raised when the playhead reached it by playing. The ids are the host's, as in
/// a `Feel`'s cues: the game maps `sound` to its audio, and `host.ui_cues.play` plays `haptic`.
pub const Cue = struct {
    sound: u32,
    haptic: u32,
};

/// A playing clip. A handle `play` returns works with `pause`, `seek`, `stop` and the other calls until the game stops the
/// clip or plays it again, or the clip ends by playing (`step`, `skip`) with nothing left to hold, or another writer
/// takes every value of a clip that ended, or a full table gives the slot of a clip that ended to a new one. Then it is
/// stale. A clip that reduced motion jumps to its end at `play` holds there until stopped (`clip.play`).
pub const Handle = extern struct {
    /// The player slot in the tree's clip table.
    slot: u32 = 0,
    /// Bumped each time the slot is reused, so an old handle of the slot no longer matches.
    generation: u32 = 0,
};

/// How `Screen.play` starts a clip. The defaults play the screen's clip once from its start at normal speed.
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
    /// Plays the clip's own motion even with reduced motion on: no `reduced` variant and no jump to its end. For a clip the
    /// game poses with `seek` against its own clock, which already follows the player's motion setting.
    ignore_reduced_motion: bool = false,
};

/// How much of a clip `Screen.clipLength` measures.
pub const Span = enum {
    /// One pass of the clip, without the clips its `then` chain plays after it.
    pass,
    /// The clip and every clip its `then` chain plays after it, one pass each: how long until the chain ends. Infinity
    /// when a clip of the chain loops or the chain comes back to a clip it played. `Options.loops` is not counted.
    chain,
};

/// Errors of the clip calls (`Screen.play`, `seek`, `pause` and the others).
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

/// Where a clip is in its life. A stopped clip has no status: its handle is stale.
pub const Status = enum(u8) {
    /// Advancing with each `step`.
    playing,
    /// Stopped where it is by `pause`, or moved short of its end by a `seek`, until `unpause`.
    paused,
    /// Ended and keeping its end values, at no cost per frame, until stopped or replaced.
    held,
};

/// What a clip `Event` reports.
pub const EventKind = enum(u8) {
    /// The playhead passed a key.
    key,
    /// The clip reached its end (its start when playing backwards) and stopped there. A clip with `then` reports it
    /// before the next clip starts under the same handle.
    ended,
};

/// A key a clip passed or the end it reached, queued during `step` (and by `seek` when asked) and read with
/// `Screen.pollClipEvent`.
pub const Event = struct {
    kind: EventKind,
    /// The clip that reported it.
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
    /// The first block that may be an oscillation still running, and the latest end of the oscillations before it:
    /// a frame adds the oscillations from there to `cursor` only.
    osc_from: u32 = 0,
    osc_ended: f32 = -std.math.inf(f32),
    /// The value restored by `stop(restore)`: the authored one (the node's value when the chain or the writer it took
    /// the value from started) for a property, rest for a paint target.
    rest: [4]f32 = @splat(0),
    /// Where the track's value starts from: the node's value at play for a property, rest for a paint target.
    base: [4]f32 = @splat(0),
    /// The node's value at play, where a capturing tween starts.
    capture: [4]f32 = @splat(0),
    last: [4]f32 = @splat(0),
};

/// A value an earlier clip of a `then` chain wrote that the clip playing now does not key: restored with the chain.
const Orphan = struct {
    node: u32,
    target: Target,
    /// `Track.param`: which parameter of a `.material` target, zero otherwise.
    param: u32 = 0,
    owned: bool = true,
    /// The clip turned the node about its own pivot: a restore takes it back.
    pivot: bool = false,
    rest: [4]f32,
};

/// A value a carried clip no longer owned (another writer took it), by node and target.
pub const Released = struct {
    /// The track's node, counted from the clip's root node (`uib.Track.node`).
    node: u32,
    target: Target,
    /// For a `.material` target, which parameter (as `uib.Track.param` packs it); zero otherwise.
    param: u32 = 0,
};

const Player = struct {
    generation: u32 = 0,
    live: bool = false,
    status: Status = .playing,
    /// Index in `Model.clips` of the clip playing now, and of the one `play` named (they differ after a `then`, and when
    /// reduced motion played the named clip's variant).
    clip: u32 = 0,
    played: u32 = 0,
    /// The clip `play` started: `played`, or its reduced variant when reduced motion was on.
    first: u32 = 0,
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
    /// Entries of the player's restore list (`Table.orphans`).
    orphan_len: u32 = 0,
    /// Reduced motion jumped the clip to its end at `play`: it holds there even with no value left to hold, so the
    /// handle `play` returned stays valid until the game stops it.
    pinned: bool = false,
};

/// The clip players of one tree with their event, burst and cue queues. The tree keeps it as `Tree.clips`; games use it
/// through the `Screen` calls.
pub const Table = struct {
    players: []Player = &.{},
    /// `stride` track states per player.
    tracks: []TrackState = &.{},
    stride: u32 = 0,
    /// `orphan_stride` restore list entries per player: the tracks of every clip of the longest `then` chain.
    orphans: []Orphan = &.{},
    orphan_stride: u32 = 0,
    events: []Event = &.{},
    event_head: u32 = 0,
    event_len: u32 = 0,
    /// Events lost to a full queue.
    events_dropped: u64 = 0,
    bursts: [burst_capacity]Id = undefined,
    burst_len: u32 = 0,
    /// Bursts lost to a full queue.
    bursts_dropped: u64 = 0,
    cues: [cue_capacity]Cue = undefined,
    cue_len: u32 = 0,
    /// Cues lost to a full queue.
    cues_dropped: u64 = 0,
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
        const seen = try a.alloc(bool, model.clips.len);
        defer a.free(seen);
        for (model.clips, 0..) |c, i| {
            if (c.then == uib.no_index) continue;
            @memset(seen, false);
            var sum: u32 = 0;
            var at: u32 = @intCast(i);
            while (at != uib.no_index and !seen[at]) : (at = model.clips[at].then) {
                seen[at] = true;
                sum += model.clips[at].tracks.len;
            }
            table.orphan_stride = @max(table.orphan_stride, sum);
        }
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

    /// Frees the table and leaves it empty.
    pub fn deinit(table: *Table, a: Allocator) void {
        a.free(table.doc_nodes);
        a.free(table.players);
        a.free(table.tracks);
        a.free(table.orphans);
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
            errdefer a.free(tracks);
            const orphans = try a.alloc(Orphan, @as(usize, players) * table.orphan_stride);
            @memcpy(grown[0..table.players.len], table.players);
            @memset(grown[table.players.len..], .{});
            @memcpy(tracks[0..table.tracks.len], table.tracks);
            @memcpy(orphans[0..table.orphans.len], table.orphans);
            a.free(table.players);
            a.free(table.tracks);
            a.free(table.orphans);
            table.players = grown;
            table.tracks = tracks;
            table.orphans = orphans;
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

    fn orphansOf(table: *Table, slot: usize) []Orphan {
        return table.orphans[slot * table.orphan_stride ..][0..table.players[slot].orphan_len];
    }

    /// Adds a value to the player's restore list; one already there for that node and target keeps its older rest.
    fn pushOrphan(table: *Table, slot: usize, o: Orphan) void {
        for (table.orphansOf(slot)) |*e| if (e.node == o.node and e.target == o.target and e.param == o.param) {
            e.owned = e.owned or o.owned;
            return;
        };
        const p = &table.players[slot];
        std.debug.assert(p.orphan_len < table.orphan_stride);
        table.orphans[slot * table.orphan_stride + p.orphan_len] = o;
        p.orphan_len += 1;
    }

    fn removeOrphan(table: *Table, slot: usize, i: usize) void {
        const list = table.orphansOf(slot);
        list[i] = list[list.len - 1];
        table.players[slot].orphan_len -= 1;
    }

    fn push(table: *Table, e: Event) void {
        if (table.event_len == table.events.len) {
            table.events_dropped +%= 1;
            return;
        }
        table.events[(table.event_head + table.event_len) % table.events.len] = e;
        table.event_len += 1;
    }

    /// The oldest event not read yet, or null when the queue is empty (`Screen.pollClipEvent`).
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

    /// The cues keys raised since the last call, oldest first. Only a key reached by playing raises one: a seek, a skip
    /// and a clip that reduced motion jumped to its end raise none (the keys are still reported as events). A cue not taken
    /// by the next `step` is dropped, so none plays late. Valid until then.
    pub fn takeCues(table: *Table) []const Cue {
        const out = table.cues[0..table.cue_len];
        table.cue_len = 0;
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

fn lanesOf(target: Target, param: u32) usize {
    if (target == .material) return uib.MaterialParam.of(param).?.lanes;
    return switch (target.valueKind()) {
        .number, .boolean => 1,
        .pair => 2,
        .color => 4,
        .numbers => unreachable, // only `.material`, handled above
    };
}

fn isPaint(target: Target) bool {
    return switch (target) {
        .offset, .offset_x, .offset_y, .scale, .scale_x, .scale_y, .squash, .rotation, .tint, .parent_axes => true,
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

/// Whether a writer of the values `bits` takes what a track of `target` writes. A `.material` writer takes only the tracks
/// whose parameter bytes (`Track.param`) overlap its own `param`: two clips may animate different parameters of one node.
fn takes(bits: u32, param: u32, target: Target, track_param: u32) bool {
    if (claimBits(target) & bits == 0) return false;
    if (target != .material) return true;
    const a = uib.MaterialParam.of(param) orelse return true;
    const b = uib.MaterialParam.of(track_param) orelse return true;
    return a.offset < b.offset + 4 * @as(u32, b.lanes) and b.offset < a.offset + 4 * @as(u32, a.lanes);
}

fn targetProperty(target: Target) ?schema.Property {
    return switch (target) {
        .alpha => .alpha,
        .visible => .visible,
        .fill_amount => .fill_amount,
        .tile_offset => .tile_offset,
        .w => .w,
        .h => .h,
        // A material parameter names no property: `writeProperty` writes the node's parameter block.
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
        // Only bytes that overlap: `Tree.takeFromClips` releases a material bind's parameter, not this whole set.
        .material_param => claimBits(.material),
    };
}

/// The clip values a direct paint write of these channels takes over.
pub fn paintBits(channels: Tree.PaintChannels) u32 {
    var bits: u32 = 0;
    if (channels.scale) bits |= claimBits(.scale);
    if (channels.offset) bits |= claimBits(.offset);
    if (channels.rotation) bits |= claimBits(.rotation);
    if (channels.tint) bits |= claimBits(.tint);
    if (channels.parent_axes) bits |= claimBits(.parent_axes);
    return bits;
}

/// The clip values of every paint channel: what a full `Tree.setPaintTransform` takes over.
pub const all_paint_bits: u32 = paintBits(.{ .scale = true, .offset = true, .rotation = true, .tint = true, .parent_axes = true });

fn neutral(target: Target) [4]f32 {
    return switch (target) {
        .scale, .scale_x, .scale_y, .squash => .{ 1, 0, 0, 0 },
        .tint => @splat(1),
        else => @splat(0),
    };
}

/// The node's value of `target` now, in the target's lanes.
fn current(t: *const Tree, index: Index, target: Target, param: u32) [4]f32 {
    const p = t.nodes[index].paint;
    return switch (target) {
        .material => if (t.nodes[index].material != 0) node_material.readTrack(t, index, param) else @splat(0),
        .offset => .{ p.dx, p.dy, 0, 0 },
        .offset_x => .{ p.dx, 0, 0, 0 },
        .offset_y => .{ p.dy, 0, 0, 0 },
        .scale, .scale_x => .{ p.sx, 0, 0, 0 },
        .scale_y => .{ p.sy, 0, 0, 0 },
        // A squash cannot be read back out of the scale: it starts at rest.
        .squash => .{ 1, 0, 0, 0 },
        .rotation => .{ p.rotation, 0, 0, 0 },
        .tint => .{ unit(p.tint.r), unit(p.tint.g), unit(p.tint.b), unit(p.tint.a) },
        .parent_axes => .{ @floatFromInt(@intFromBool(p.parent_axes)), 0, 0, 0 },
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
        break :blk if (b.duration == 0) s.base else if (b.capture) s.capture else b.from;
    } else s.base;
    if (s.has_oscillation) {
        // Back before the end of an oscillation already passed: find the first running one again.
        if (time < s.osc_ended or s.osc_from > s.cursor) {
            s.osc_from = 0;
            s.osc_ended = -std.math.inf(f32);
        }
        while (s.osc_from < s.cursor) : (s.osc_from += 1) {
            const b = blocks[s.osc_from];
            if (b.kind == .tween) continue;
            if (time < b.start + b.duration) break;
            s.osc_ended = @max(s.osc_ended, b.start + b.duration);
        }
        for (blocks[s.osc_from..s.cursor]) |b| {
            if (b.kind == .tween or time >= b.start + b.duration) continue;
            const add = oscillation(b, time - b.start, lanes);
            for (v[0..lanes], add[0..lanes]) |*x, y| x.* += y;
        }
    }
    return v;
}

// ---- writing -------------------------------------------------------------------------------------------------------

fn writeProperty(t: *Tree, index: Index, target: Target, param: u32, v: [4]f32) void {
    if (target == .material) {
        // A loaded track always fits its node's block; a node that lost its material (a reload) is left alone.
        if (t.nodes[index].material != 0) node_material.writeTrack(t, index, param, v);
        return;
    }
    const value: schema.Value = switch (target) {
        .alpha => .{ .byte = transition.channel(v[0]) },
        .visible => .{ .boolean = v[0] != 0 },
        .fill_amount => .{ .number = v[0] },
        .tile_offset => .{ .pair = .{ v[0], v[1] } },
        .w, .h => .{ .size = .{ .px = v[0] } },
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
        const v = if (!restore) s.last else if (track.target == .parent_axes) s.rest else neutral(track.target);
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
            .parent_axes => p.parent_axes = v[0] != 0,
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
            const v = evaluate(t.model, blocks, s, lanesOf(track.target, track.param), p.time);
            if (s.written and std.mem.eql(f32, &v, &s.last)) continue;
            s.last = v;
            s.written = true;
            if (isPaint(track.target)) {
                paint = true;
            } else if (index) |at| writeProperty(t, at, track.target, track.param, v);
        }
        if (paint) if (index) |at| writePaint(t, at, tracks[i..j], states_[i..j], false);
        i = j;
    }
}

/// Writes back the rest values of what the player still owns: its restore list first, then the clip playing now.
fn restoreAll(t: *Tree, slot: usize) void {
    const table = &t.clips;
    const p = table.players[slot];
    for (table.orphansOf(slot)) |o| {
        if (!o.owned) continue;
        const at = t.slot(p.base + o.node) orelse continue;
        if (!isPaint(o.target)) {
            writeProperty(t, at, o.target, o.param, o.rest);
            continue;
        }
        var paint = t.nodes[at].paint;
        switch (o.target) {
            .offset => {
                paint.dx = 0;
                paint.dy = 0;
            },
            .offset_x => paint.dx = 0,
            .offset_y => paint.dy = 0,
            .scale_x => paint.sx = 1,
            .scale_y => paint.sy = 1,
            .scale, .squash => {
                paint.sx = 1;
                paint.sy = 1;
            },
            .rotation => paint.rotation = 0,
            .parent_axes => paint.parent_axes = o.rest[0] != 0,
            .tint => paint.tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            else => unreachable,
        }
        if (o.pivot) paint.pivot = null;
        t.clipWritePaint(at, paint);
    }
    const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
    const states_ = table.states(slot)[0..tracks.len];
    var i: usize = 0;
    while (i < tracks.len) {
        const node = tracks[i].node;
        const index = t.slot(p.base + node);
        var j = i;
        while (j < tracks.len and tracks[j].node == node) : (j += 1) {
            if (!states_[j].owned or isPaint(tracks[j].target)) continue;
            if (index) |at| writeProperty(t, at, tracks[j].target, tracks[j].param, states_[j].rest);
        }
        if (index) |at| writePaint(t, at, tracks[i..j], states_[i..j], true);
        i = j;
    }
}

// ---- writers --------------------------------------------------------------------------------------------------------

/// Another writer took the values `bits` of node `node` over: the players (but `except`) stop writing them. A held
/// player left with nothing to hold is freed.
pub fn release(t: *Tree, node: Id, bits: u32, except: ?usize) void {
    releaseParam(t, node, bits, 0, except);
}

/// `release` for a writer of one material parameter (`param` as `Track.param` packs it): only tracks on overlapping bytes
/// stop. `Tree.setMaterialParam` and a clip starting a `.material` track call it.
pub fn releaseParam(t: *Tree, node: Id, bits: u32, param: u32, except: ?usize) void {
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
            if (track.node == local and takes(bits, param, track.target, track.param)) s.owned = false;
            owned = owned or s.owned;
        }
        for (table.orphansOf(slot)) |*o| {
            if (o.node == local and takes(bits, param, o.target, o.param)) o.owned = false;
            owned = owned or o.owned;
        }
        if (!owned and p.status == .held and !p.pinned) free(table, slot);
    }
}

/// Whether the player still writes or restores anything.
fn ownsAny(t: *Tree, slot: usize) bool {
    const table = &t.clips;
    for (table.states(slot)[0..t.model.clips[table.players[slot].clip].tracks.len]) |s| if (s.owned) return true;
    for (table.orphansOf(slot)) |o| if (o.owned) return true;
    return false;
}

/// The rest value another player keeps for `node`'s `target`, which a clip starting on it takes over (MED: so its
/// restore gives the authored value, not the other clip's pose).
fn restOfOthers(t: *Tree, slot: usize, node: Id, target: Target, param: u32) ?[4]f32 {
    const table = &t.clips;
    for (table.players, 0..) |p, other| {
        if (!p.live or other == slot or node < p.base or node - p.base >= std.math.maxInt(u32)) continue;
        const local: u32 = @intCast(node - p.base);
        const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
        for (tracks, table.states(other)[0..tracks.len]) |track, s| {
            if (s.owned and track.node == local and track.target == target and track.param == param) return s.rest;
        }
        for (table.orphansOf(other)) |o| if (o.owned and o.node == local and o.target == target and o.param == param) return o.rest;
    }
    return null;
}

fn free(table: *Table, slot: usize) void {
    table.players[slot].live = false;
    table.live -= 1;
}

/// Starts clip `index` on the player in `slot` at its time: takes each track's values from other writers and reads the
/// values to start from and to restore. The caller writes the pose (`apply`). A track takes the rest value from the
/// player's restore list (an earlier clip of its `then` chain) or from the clip it takes the value from.
fn begin(t: *Tree, slot: usize, index: u32) void {
    const table = &t.clips;
    const p = &table.players[slot];
    p.clip = index;
    const clip = t.model.clips[index];
    const tracks = clip.tracks.of(uib.Track, t.model.tracks);
    const pivots = clip.pivots.of(uib.Pivot, t.model.pivots);
    for (tracks, table.states(slot)[0..tracks.len]) |track, *s| {
        const node = p.base + track.node;
        const taken = restOfOthers(t, slot, node, track.target, track.param);
        // No transition writes a material parameter; a motion bound to overlapping bytes stops.
        if (track.target == .material) {
            t.cancelMaterialBinds(node, track.param);
            releaseParam(t, node, claimBits(.material), track.param, slot);
        } else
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
            s.capture = current(t, at, track.target, track.param);
            // `parent_axes` is a setting of the node, not a relative pose: it rests where the game left it.
            s.base = if (isPaint(track.target) and track.target != .parent_axes) neutral(track.target) else s.capture;
        }
        s.rest = taken orelse s.base;
        // The chain's earlier value for this node: its rest stands; what this track's restore also resets leaves the list.
        var i: usize = 0;
        while (i < p.orphan_len) {
            const o = table.orphansOf(slot)[i];
            if (o.node != track.node or !takes(claimBits(track.target), track.param, o.target, o.param)) {
                i += 1;
                continue;
            }
            if (o.target == track.target and o.param == track.param and o.owned) s.rest = o.rest;
            table.removeOrphan(slot, i);
        }
    }
    p.key = moveKey(clip.keys.of(uib.ClipKey, t.model.clip_keys), 0, p.time);
}

/// `then`: the clip playing on `slot` hands over to `next`. Its values go on the restore list, where the next clip
/// takes back those it keys. Values other writers took stay there marked not owned, so a reload keeps them released.
fn chainTo(t: *Tree, slot: usize, next: u32) void {
    const table = &t.clips;
    const p = &table.players[slot];
    const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
    for (tracks, table.states(slot)[0..tracks.len]) |track, s| {
        table.pushOrphan(slot, .{ .node = track.node, .target = track.target, .param = track.param, .owned = s.owned, .pivot = s.pivot != null, .rest = s.rest });
    }
    p.time = 0;
    begin(t, slot, next);
}

// ---- events -------------------------------------------------------------------------------------------------------

/// The number of keys before `time`, moved from `from` (the count at a nearby time): a step moves it by the keys it
/// passed.
fn moveKey(keys: []const uib.ClipKey, from: u32, time: f32) u32 {
    var k = @min(from, keys.len);
    while (k > 0 and keys[k - 1].time >= time) k -= 1;
    while (k < keys.len and keys[k].time < time) k += 1;
    return @intCast(k);
}

/// How a key is reached: playing starts its particle burst and raises its cue, a skip or a seek reports it only.
const Reach = enum { play, seek, skip };

fn report(t: *Tree, slot: usize, key: uib.ClipKey, reach: Reach) void {
    const table = &t.clips;
    const p = table.players[slot];
    const burst: ?Id = if (key.burst != uib.no_index and reach == .play) p.base + key.burst else null;
    if (burst) |id| {
        if (table.burst_len < burst_capacity) {
            table.bursts[table.burst_len] = id;
            table.burst_len += 1;
        } else table.bursts_dropped +%= 1;
    }
    if (reach == .play and (key.sound != 0 or key.haptic != 0)) {
        if (table.cue_len < cue_capacity) {
            table.cues[table.cue_len] = .{ .sound = key.sound, .haptic = key.haptic };
            table.cue_len += 1;
        } else table.cues_dropped +%= 1;
    }
    table.push(.{
        .kind = .key,
        .handle = table.handleOf(slot),
        .document = p.document,
        .clip = p.clip - t.model.documents[p.document].first_clip,
        .event = key.event,
        .time = key.time,
        .skipped = reach == .skip,
        .burst = burst,
    });
}

/// Reports the keys from the player's time up to `to` going forwards (`to` itself when `closed`).
fn reportForward(t: *Tree, slot: usize, to: f32, closed: bool, reach: Reach) void {
    const p = &t.clips.players[slot];
    const keys = t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys);
    while (p.key < keys.len and (keys[p.key].time < to or (closed and keys[p.key].time == to))) : (p.key += 1)
        report(t, slot, keys[p.key], reach);
}

/// Reports the keys from the player's time (itself included) down to `to` going backwards, latest first (`to` itself
/// when `closed`), and moves the key cursor to `to`.
fn reportBackward(t: *Tree, slot: usize, to: f32, closed: bool, reach: Reach) void {
    const p = &t.clips.players[slot];
    const keys = t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys);
    var k: usize = p.key;
    while (k < keys.len and keys[k].time <= p.time) k += 1;
    while (k > 0) : (k -= 1) {
        const at = keys[k - 1].time;
        if (at < to or (!closed and at == to)) break;
        report(t, slot, keys[k - 1], reach);
    }
    p.key = moveKey(keys, @intCast(k), to);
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
        p.passes = if (t.model.clips[then].loop) 0 else 1;
        chainTo(t, slot, then);
        apply(t, slot);
        return true;
    }
    p.status = .held;
    if (!p.pinned and !ownsAny(t, slot)) free(table, slot);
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
                reportForward(t, slot, to, false, .play);
                p.time = to;
                break;
            }
            reportForward(t, slot, length, true, .play);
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
                reportBackward(t, slot, to, false, .play);
                p.time = to;
                break;
            }
            reportBackward(t, slot, 0, true, .play);
            rest = to;
            if (p.passes != 1) {
                if (p.passes > 1) p.passes -= 1;
                p.time = length;
                const keys = t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys);
                p.key = moveKey(keys, @intCast(keys.len), length);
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
///
/// With reduced motion on (`Tree.setReducedMotion`) the clip's `reduced` variant plays in its place, as a clip like any
/// other (its events carry its own clip id). A clip without one jumps to its end at once, along with the clips of its
/// `then` chain: its keys are reported as skipped and raise no cues, and it holds at its end (`.held`) until the game
/// stops it or plays it again, even when another writer takes its values. The handle is valid on return either way, so
/// `pause`, `seek` and `stop` work on it; a `seek` to a time between its start and its end pauses it there. `options.ignore_reduced_motion`
/// plays the clip as if reduced motion were off.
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
    var index = d.first_clip + id;
    var instant = false;
    if (t.fx_reduced_motion and !options.ignore_reduced_motion) {
        const reduced = t.model.clips[index].reduced;
        if (reduced != uib.no_index) index = reduced else instant = true;
    }
    const slot = try claimSlot(t, base, d.first_clip + id, null);
    start(t, slot, doc, base, d.first_clip + id, index, options);
    apply(t, slot);
    const h = t.clips.handleOf(slot);
    if (instant) {
        t.clips.players[slot].pinned = true;
        jumpToEnd(t, h);
    }
    return h;
}

/// Reduced motion without a variant: skips the clip and every clip its `then` chain starts. A chain longer than the
/// document's clips has come back to a clip it played, so the last skip does not chain: the player holds at that clip's end,
/// as a looping clip's does.
fn jumpToEnd(t: *Tree, h: Handle) void {
    var left = t.model.clips.len;
    while (statusOf(t, h) == .playing) {
        left -= 1;
        skipTo(t, h, left != 0) catch unreachable;
    }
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

fn start(t: *Tree, slot: usize, doc: u32, base: Id, played: u32, index: u32, options: Options) void {
    const table = &t.clips;
    const clip = t.model.clips[index];
    const p = &table.players[slot];
    table.order +%= 1;
    p.* = .{
        .generation = p.generation +% 1,
        .live = true,
        .clip = index,
        .played = played,
        .first = index,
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

/// What selecting a state of `category` (borrowed from the model) on node `index` does to clips. A clip that an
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
        } else {
            restoreAll(t, slot);
            free(table, slot);
        }
    }
    if (clip_name) |name| play: {
        const doc = rootDocument(t, index) orelse break :play;
        const d = t.model.documents[doc];
        const clip = d.first_clip + (clipId(d, name) orelse break :play);
        var chosen = clip;
        var instant = false;
        if (t.fx_reduced_motion) {
            const reduced = t.model.clips[chosen].reduced;
            if (reduced != uib.no_index) chosen = reduced else instant = true;
        }
        const slot = claimSlot(t, base, clip, category) catch break :play;
        start(t, slot, doc, base, clip, chosen, .{});
        table.players[slot].category = category;
        apply(t, slot);
        if (instant) jumpToEnd(t, table.handleOf(slot));
    }
    for (earlier[0..earlier_len]) |h| _ = stop(t, h, true);
}

/// How long a state that plays clip `clip_name` on node `index` keeps a node it hides visible: the clip's length, or 0
/// when it loops or the node has no such clip (the state then applies at once). Under reduced motion, the length of the
/// clip's `reduced` variant, or 0 when it has none (the clip jumps to its end).
pub fn holdLength(t: *const Tree, index: Index, clip_name: []const u8) f32 {
    if (t.clips.players.len == 0) return 0;
    const doc = rootDocument(t, index) orelse return 0;
    const d = t.model.documents[doc];
    var c = t.model.clips[d.first_clip + (clipId(d, clip_name) orelse return 0)];
    if (t.fx_reduced_motion) {
        if (c.reduced == uib.no_index) return 0;
        c = t.model.clips[c.reduced];
    }
    return if (c.loop) 0 else c.length;
}

/// Stops a playing clip where it is until `unpause`. A paused or held clip is left as it is.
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

/// How `seek` moves a clip.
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
    if (options.events and to > p.time) {
        reportForward(t, slot, to, false, .seek);
    } else if (options.events and to < p.time) {
        reportBackward(t, slot, to, false, .seek);
    }
    p.time = to;
    p.key = moveKey(clip.keys.of(uib.ClipKey, t.model.clip_keys), p.key, to);
    if (p.status == .held and to > 0 and to < clip.length) p.status = .paused;
    apply(t, slot);
}

/// Jumps to the end in the direction of play (the start when playing backwards), reports the keys in between marked
/// `skipped`, and ends there: a clip with `then` starts the next clip from its beginning. A looping clip ends too.
pub fn skip(t: *Tree, h: Handle) Error!void {
    return skipTo(t, h, true);
}

/// `skip`; without `chain` a clip with `then` ends and holds instead of starting the next clip.
fn skipTo(t: *Tree, h: Handle, chain: bool) Error!void {
    const slot = t.clips.find(h) orelse return error.InvalidHandle;
    const p = &t.clips.players[slot];
    const length = t.model.clips[p.clip].length;
    const forwards = p.speed >= 0;
    if (forwards) {
        reportForward(t, slot, length, true, .skip);
        p.time = length;
    } else {
        reportBackward(t, slot, 0, true, .skip);
        p.time = 0;
    }
    p.passes = 1;
    if (p.status == .held) return apply(t, slot);
    _ = finish(t, slot, forwards and chain);
}

/// Stops the clip. With `restore` the values it still writes go back to rest: paint targets to neutral, properties to
/// their values when it started. Without, they stay where they are. False for a stale handle.
pub fn stop(t: *Tree, h: Handle, restore: bool) bool {
    const slot = t.clips.find(h) orelse return false;
    if (restore) restoreAll(t, slot);
    free(&t.clips, slot);
    return true;
}

/// Seconds into the clip that plays now (the `then` clip after a chain moved on), or null for a stale handle.
pub fn timeOf(t: *const Tree, h: Handle) ?f32 {
    const slot = t.clips.find(h) orelse return null;
    return t.clips.players[slot].time;
}

/// Whether the clip is playing, paused or held, or null for a stale handle.
pub fn statusOf(t: *const Tree, h: Handle) ?Status {
    const slot = t.clips.find(h) orelse return null;
    return t.clips.players[slot].status;
}

/// The length in seconds of the clip that plays now under the handle (the `then` clip after a chain moved on, the
/// `reduced` variant when reduced motion played it), or null for a stale handle.
pub fn lengthOfHandle(t: *const Tree, h: Handle, span: Span) ?f32 {
    const slot = t.clips.find(h) orelse return null;
    return lengthOf(t.model, t.clips.players[slot].clip, span);
}

/// The length in seconds of clip `index` (an index in `Model.clips`), as authored.
pub fn lengthOf(model: uib.Model, index: u32, span: Span) f32 {
    var c = model.clips[index];
    if (span == .pass) return c.length;
    var total: f32 = 0;
    var hops: usize = 0;
    while (!c.loop and hops < model.clips.len) : (hops += 1) {
        total += c.length;
        if (c.then == uib.no_index) return total;
        c = model.clips[c.then];
    }
    return std.math.inf(f32);
}

/// The handle of the player whose clip `index` (an index in `Model.clips`) is the one it plays now, whether playing, paused
/// or held, on `base` (0 for the screen's own clips), or null. After a `then` the player is the same one but its clip is the
/// next, so the handle belongs to the `then` clip and the first clip has none: playing the first again restarts the chain
/// (`play`). Under reduced motion the player of a clip is the one playing its variant, so asking for the clip finds it.
/// For tools that pose a clip they did not start (`gk-ctl ui clip seek`). A state's clip has none.
pub fn handleFor(t: *const Tree, base: Id, index: u32) ?Handle {
    for (t.clips.players, 0..) |p, slot| {
        if (p.live and p.base == base and p.category == null and (p.clip == index or (p.played == index and p.clip == p.first))) return t.clips.handleOf(slot);
    }
    return null;
}

/// Advances every playing clip by `dt` seconds and writes what changed. Allocation-free. Zero, negative and NaN steps
/// do nothing; infinity skips every clip that ends to its end.
pub fn step(t: *Tree, dt: f32) void {
    const table = &t.clips;
    // A cue the game did not take within its frame is stale: it would sound late.
    table.cue_len = 0;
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
    /// The root node of the clip in the old tree: 0 for the screen's own clip, else a component instance's root. The
    /// reload finds the node with the same path in the new tree.
    base: Id,
    /// The clip played (not the one it moved on to with `then`), by name.
    name: []const u8,
    /// The clip that started first: `name`, or its reduced variant.
    first: []const u8,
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
    /// The values another writer had taken from it (a bind, a direct write): the new player leaves them alone.
    released: []const Released,
    /// Reduced motion jumped it to its end at `play`: it holds there until stopped.
    pinned: bool = false,
};

/// What `takeForReload` found.
pub const Taken = struct {
    /// Entries of `out` filled, oldest first.
    carried: usize = 0,
    /// Clips on runtime items: they go with their items, which the game adds again.
    on_items: usize = 0,
};

/// Every clip of `t` on the screen root or a component instance, oldest first, for `carryTo`; `released` holds their
/// released values (`releasedCapacity`). Then every clip stops with its values restored, so `carry` reads no clip pose
/// as a written value.
pub fn takeForReload(t: *Tree, out: []Carried, released: []Released) Taken {
    const table = &t.clips;
    var taken: Taken = .{};
    var used: usize = 0;
    var last: u64 = 0;
    while (taken.carried < out.len) {
        var next: ?usize = null;
        for (table.players, 0..) |p, slot| {
            if (!p.live or p.order <= last) continue;
            if (next == null or p.order < table.players[next.?].order) next = slot;
        }
        const slot = next orelse break;
        const p = table.players[slot];
        last = p.order;
        const at = t.slot(p.base) orelse continue;
        if (at >= t.static_count) {
            taken.on_items += 1;
            continue;
        }
        const d = t.model.documents[p.document];
        const first = used;
        const tracks = t.model.clips[p.clip].tracks.of(uib.Track, t.model.tracks);
        for (tracks, table.states(slot)[0..tracks.len]) |track, s| if (!s.owned and used < released.len) {
            released[used] = .{ .node = track.node, .target = track.target, .param = track.param };
            used += 1;
        };
        for (table.orphansOf(slot)) |o| if (!o.owned and used < released.len) {
            released[used] = .{ .node = o.node, .target = o.target, .param = o.param };
            used += 1;
        };
        out[taken.carried] = .{
            .base = p.base,
            .name = d.clip_names[p.played - d.first_clip],
            .first = d.clip_names[p.first - d.first_clip],
            .now = d.clip_names[p.clip - d.first_clip],
            .category = p.category,
            .status = p.status,
            .time = p.time,
            .speed = p.speed,
            .passes = p.passes,
            .handle = table.handleOf(slot),
            .released = released[first..used],
            .pinned = p.pinned,
        };
        taken.carried += 1;
    }
    for (table.players, 0..) |p, slot| {
        if (p.live) _ = stop(t, table.handleOf(slot), true);
    }
    return taken;
}

/// The `released` entries `takeForReload` may need for a table.
pub fn releasedCapacity(table: *const Table) usize {
    return table.players.len * (table.stride + table.orphan_stride);
}

/// The new table's handles never match an old one that is not carried: each slot starts one generation past the old
/// slot's. Call it before anything plays on the new tree.
pub fn inheritGenerations(t: *Tree, old: *const Tree) void {
    const n = @min(t.clips.players.len, old.clips.players.len);
    for (t.clips.players[0..n], old.clips.players[0..n]) |*p, o| p.generation = o.generation +% 1;
}

/// Plays a carried clip on the new tree on `base` (the node with the old root's path) at the same time, speed and state,
/// without events, under the same handle when its slot is free. A clip that had moved on with `then` replays the chain
/// up to it, each earlier clip at its end. False when the node has no clip of that name.
pub fn carryTo(t: *Tree, c: Carried, base: Id) bool {
    const table = &t.clips;
    const root = t.slot(base) orelse return false;
    const doc = rootDocument(t, root) orelse return false;
    const d = t.model.documents[doc];
    const played = d.first_clip + (clipId(d, c.name) orelse return false);
    const now = d.first_clip + (clipId(d, c.now) orelse return false);
    const first = d.first_clip + (clipId(d, c.first) orelse return false);
    // The state's category, borrowed from the new model.
    const category: ?[]const u8 = if (c.category) |name|
        canonicalCategory(t.model, t.nodes[root].state_doc, name) orelse return false
    else
        null;
    // Replaying the state selections may have started this clip already.
    for (table.players, 0..) |p, slot| {
        if (p.live and p.base == base and p.played == played and sameCategory(p.category, category)) {
            restoreAll(t, slot);
            free(table, slot);
        }
    }
    const same = c.handle.slot < table.players.len and !table.players[c.handle.slot].live;
    const slot = if (same) c.handle.slot else claimSlot(t, base, played, category) catch return false;
    start(t, slot, doc, base, played, first, .{ .speed = c.speed });
    const p = &table.players[slot];
    if (same) p.generation = c.handle.generation;
    p.category = category;
    releaseCarried(t, slot, c.released);
    var hops: usize = 0;
    while (p.clip != now) : (hops += 1) {
        const next = t.model.clips[p.clip].then;
        if (next == uib.no_index or hops == t.model.clips.len) {
            restoreAll(t, slot);
            free(table, slot);
            return false;
        }
        p.time = t.model.clips[p.clip].length;
        apply(t, slot);
        chainTo(t, slot, next);
        releaseCarried(t, slot, c.released);
    }
    p.passes = c.passes;
    p.status = c.status;
    p.pinned = c.pinned;
    p.time = std.math.clamp(c.time, 0, t.model.clips[p.clip].length);
    p.key = moveKey(t.model.clips[p.clip].keys.of(uib.ClipKey, t.model.clip_keys), 0, p.time);
    apply(t, slot);
    return true;
}

/// Marks the values a carried clip had lost to other writers as not owned.
fn releaseCarried(t: *Tree, slot: usize, released: []const Released) void {
    const table = &t.clips;
    const tracks = t.model.clips[table.players[slot].clip].tracks.of(uib.Track, t.model.tracks);
    for (released) |r| {
        for (tracks, table.states(slot)[0..tracks.len]) |track, *s| {
            if (track.node == r.node and track.target == r.target and track.param == r.param) s.owned = false;
        }
        for (table.orphansOf(slot)) |*o| if (o.node == r.node and o.target == r.target and o.param == r.param) {
            o.owned = false;
        };
    }
}

/// Whether a clip a state played is still running its own length (not a `then` clip after it) on `top` or below it,
/// or anywhere when null: the state's show or hide is not over yet.
pub fn stateClipRunning(t: *const Tree, top: ?Index) bool {
    for (t.clips.players) |p| {
        if (!p.live or p.category == null or p.status == .held or p.clip != p.first) continue;
        const at = t.slot(p.base) orelse continue;
        if (top == null or within(t, at, top.?)) return true;
    }
    return false;
}

/// The clip a state of `category` played on node `index`, while it plays, is paused or holds its end. Null when none
/// does.
pub fn stateClip(t: *const Tree, index: Index, category: []const u8) ?Handle {
    const base = t.publicId(index);
    for (t.clips.players, 0..) |p, slot| {
        if (p.live and p.base == base and p.category != null and schema.eql(p.category.?, category)) return t.clips.handleOf(slot);
    }
    return null;
}

/// The document whose clips play on node `index`: the screen's for its root, a component's for an instance or item of
/// it. Null for any other node, and for an instance whose nodes do not line up with the component's own (children
/// were mounted into it from the screen).
pub fn rootDocument(t: *const Tree, index: Index) ?u32 {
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

/// The category spelled with the model's own string, found the way a selection is (the document, then its bases).
fn canonicalCategory(model: uib.Model, origin: ?u32, name: []const u8) ?[]const u8 {
    var at = origin;
    while (at) |doc| {
        const d = model.documents[doc];
        for (d.states) |c| if (schema.eql(c.name, name)) return c.name;
        at = d.base orelse model.nodes[d.root].component;
    }
    return null;
}
