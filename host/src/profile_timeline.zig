//! Fixed storage for the frame thread and single-producer worker lanes.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const data = @import("profile_capture.zig");
const enabled = @import("host_options").profiler;

pub const history_len = 240;
pub const queue_len = 512;
pub const max_events = 512;
pub const max_threads = 32;
pub const max_names = 512;
const max_depth = 64;
pub const max_tracks = 256;
const max_thread_label = 64;
const no_label = std.math.maxInt(u16);
const pages = std.heap.page_allocator;

pub const Config = struct {
    history_frames: usize = 120,
    frame_events: usize = 256,
    lane_count: usize = 16,
    lane_events: usize = queue_len,
    capture_bytes: usize = 8 * 1024 * 1024,

    pub fn validate(c: Config) !void {
        if (c.history_frames == 0 or c.history_frames > history_len or
            c.frame_events == 0 or c.frame_events > max_events or
            c.lane_count == 0 or c.lane_count > max_threads or
            !std.math.isPowerOfTwo(c.lane_events) or c.lane_events > 32768 or
            c.capture_bytes < data.frameByteBound(c.frame_events) or c.capture_bytes > data.max_file_bytes - data.max_tables_bytes)
            return error.InvalidProfilerConfig;
    }
};
const Atomic = std.atomic.Value;

pub fn nowNs() u64 {
    if (!enabled) return 0;
    if (builtin.os.tag == .linux) {
        var time: std.c.timespec = undefined;
        if (std.c.clock_gettime(.MONOTONIC, &time) != 0) unreachable;
        @setRuntimeSafety(false);
        return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
    }
    return sdl.SDL_GetTicksNS();
}

pub const Memory = struct {
    allocs: u64 = 0,
    alloc_bytes: u64 = 0,
    frees: u64 = 0,
    free_bytes: u64 = 0,

    fn add(a: *Memory, b: Memory) void {
        a.allocs +|= b.allocs;
        a.alloc_bytes +|= b.alloc_bytes;
        a.frees +|= b.frees;
        a.free_bytes +|= b.free_bytes;
    }

    inline fn since(a: Memory, b: Memory) Memory {
        return .{
            .allocs = a.allocs -% b.allocs,
            .alloc_bytes = a.alloc_bytes -% b.alloc_bytes,
            .frees = a.frees -% b.frees,
            .free_bytes = a.free_bytes -% b.free_bytes,
        };
    }
};

const Event = data.Event;
const Record = Event;
comptime {
    std.debug.assert(@sizeOf(Record) == 64);
}

const AtomicMemory = struct {
    allocs: Atomic(u64) = .init(0),
    alloc_bytes: Atomic(u64) = .init(0),
    frees: Atomic(u64) = .init(0),
    free_bytes: Atomic(u64) = .init(0),

    fn add(totals: *AtomicMemory, delta: Memory) void {
        inline for (.{ "allocs", "alloc_bytes", "frees", "free_bytes" }) |field| {
            const value = @field(delta, field);
            if (value != 0) _ = @field(totals, field).fetchAdd(value, .monotonic);
        }
    }

    fn drain(totals: *AtomicMemory) Memory {
        var memory: Memory = undefined;
        inline for (.{ "allocs", "alloc_bytes", "frees", "free_bytes" }) |field| {
            @field(memory, field) = @field(totals, field).swap(0, .monotonic);
        }
        return memory;
    }

    fn load(totals: *const AtomicMemory) Memory {
        var memory: Memory = undefined;
        inline for (.{ "allocs", "alloc_bytes", "frees", "free_bytes" }) |field| {
            @field(memory, field) = @field(totals, field).load(.monotonic);
        }
        return memory;
    }
};

const Lane = struct {
    state: Atomic(enum(u8) { free, reserved, live, retired }) = .init(.free),
    consumed: Atomic(u32) = .init(0),
    published: Atomic(u32) = .init(0),
    dropped: Atomic(u32) = .init(0),
    seen_dropped: u32 = 0,
    memory: AtomicMemory = .{},
    seen_memory: Memory = .{},
    records: []Record = &.{},
    record_mask: u32 = 0,
};

const Label = struct {
    text: Atomic(?*const []const u8) = .init(null),
    live: Atomic(u64) = .init(0),
    /// Successful allocations and frees under the tag since the process started: `collect` reports each frame's delta.
    allocs: Atomic(u64) = .init(0),
    frees: Atomic(u64) = .init(0),
};

/// What `collect` saw of each label's `allocs` and `frees` last, to take the next frame's delta. Frame thread only.
const SeenCounts = struct { allocs: u64 = 0, frees: u64 = 0 };
var seen_counts: [if (enabled) max_names else 0]SeenCounts = @splat(.{});

/// Allocation tags a frame keeps in `Frame.tags` (the captured events carry every tag).
pub const max_tags = 16;
pub const TagCounts = struct { id: u16 = 0, live_bytes: u64 = 0, allocs: u64 = 0, frees: u64 = 0 };

const Cached = struct { ptr: ?[*]const u8 = null, len: usize = 0, id: u16 = 0 };
const Snapshot = struct { memory: Memory = .{}, serial: u64 = 0 };
const Producer = struct {
    ring: ?*Lane = null,
    track: u8 = 0,
    registration: u32 = 0,
    serial: u64 = 0,
    binding: enum { unbound, bound, released } = .unbound,
    last_lane_scan: ?u32 = null,
    pending_label: [max_thread_label]u8 = @splat(0),
    pending_label_len: u8 = 0,
    main: bool = false,
    active: bool = false,
    head: u32 = 0,
    dropped: u32 = 0,
    depth: u8 = 0,
    memory: Memory = .{},
    frame_memory: Memory = .{},
    snapshots: [max_depth]Snapshot = @splat(.{}),
    cache: [64]Cached = @splat(.{}),

    inline fn drop(p: *Producer, count: u32) void {
        p.dropped +%= count;
        p.ring.?.dropped.store(p.dropped, .monotonic);
    }

    inline fn resetDepth(p: *Producer) void {
        if (p.depth == 0) return;
        p.drop(p.depth);
        p.depth = 0;
    }

    inline fn push(p: *Producer, record: Record) void {
        const ring = p.ring.?;
        const mask = ring.record_mask;
        if (p.head -% ring.consumed.load(.acquire) > mask) {
            p.drop(1);
            return;
        }
        ring.records[p.head & mask] = record;
        p.head +%= 1;
        ring.published.store(p.head, .release);
    }

    inline fn labelId(p: *Producer, text: []const u8) ?u16 {
        const index = (@intFromPtr(text.ptr) >> 2) % p.cache.len;
        const entry = &p.cache[index];
        if (entry.ptr == text.ptr and entry.len == text.len and text.len != 0) return entry.id;
        const id = intern(text) orelse {
            if (p.ring == null) {
                _ = lost.fetchAdd(1, .monotonic);
            } else {
                p.drop(1);
            }
            return null;
        };
        entry.* = .{ .ptr = text.ptr, .len = text.len, .id = id };
        return id;
    }
};

var lanes: [if (enabled) max_threads else 0]Lane = @splat(.{});
var labels: [if (enabled) max_names else 0]Label = @splat(.{});
const LabelSlot = struct {
    claimed: Atomic(bool) = .init(false),
    text: []const u8 = "",
};
var label_slots: [if (enabled) max_names + max_threads else 0]LabelSlot = @splat(.{});
var tagged: [if (enabled) max_names / 64 else 0]Atomic(u64) = @splat(.init(0));
var registration_count: if (enabled) Atomic(u32) else void = if (enabled) .init(0) else {};
var orphan_memory: if (enabled) AtomicMemory else void = if (enabled) .{} else {};
var lost: if (enabled) Atomic(u32) else void = if (enabled) .init(0) else {};
var free_generation: if (enabled) Atomic(u32) else void = if (enabled) .init(0) else {};
var lane_count: if (enabled) Atomic(usize) else void = if (enabled) .init((Config{}).lane_count) else {};
var lane_events: if (enabled) Atomic(usize) else void = if (enabled) .init((Config{}).lane_events) else {};
threadlocal var producer: if (enabled) Producer else void = if (enabled) .{} else {};

const Track = struct { label: [max_thread_label]u8 = @splat(0), len: u8 = 0, slot: u8 = 0 };
var tracks: [if (enabled) max_tracks - max_threads else 0]Track = @splat(.{});
var tracks_len: usize = 0;
var tracks_lock: Atomic(bool) = .init(false);

pub fn registerThread(text: []const u8) void {
    if (enabled) register(&producer, text);
}

pub fn unregisterThread() void {
    if (enabled and !producer.main) release(&producer);
}

fn release(p: *Producer) void {
    if (p.ring) |ring| {
        p.resetDepth();
        ring.state.store(.retired, .release);
    }
    p.* = .{ .binding = .released };
}

pub fn workerIdle() void {
    if (enabled and !producer.main) producer.resetDepth();
}

fn register(p: *Producer, text: []const u8) void {
    if (p.binding == .bound) return;
    p.binding = .unbound;
    const label = if (text.len > 0 and text.len <= max_thread_label and std.unicode.utf8ValidateSlice(text)) text else "worker";
    if (scanLanes(p, label, free_generation.load(.acquire))) return;
    @memcpy(p.pending_label[0..label.len], label);
    p.pending_label_len = @intCast(label.len);
}

inline fn retryRegistration(p: *Producer) void {
    if (p.binding != .unbound) return;
    const generation = free_generation.load(.acquire);
    if (p.last_lane_scan == generation) return;
    const label = if (p.pending_label_len == 0) "worker" else p.pending_label[0..p.pending_label_len];
    _ = scanLanes(p, label, generation);
}

fn scanLanes(p: *Producer, label: []const u8, generation: u32) bool {
    for (1..lane_count.load(.monotonic)) |i| {
        if (bindLane(p, i, label, lane_events.load(.monotonic))) return true;
    }
    // A lane freed during the scan must still trigger the next implicit retry.
    p.last_lane_scan = generation;
    return false;
}

fn bindLane(p: *Producer, index: usize, text: []const u8, capacity: usize) bool {
    const ring = &lanes[index];
    if (ring.state.load(.monotonic) != .free or
        ring.state.cmpxchgStrong(.free, .reserved, .acquire, .monotonic) != null) return false;

    resizeLane(ring, capacity) catch {
        ring.state.store(.free, .release);
        return false;
    };
    const track = if (index == 0) 0 else trackId(@intCast(index), text);
    ring.consumed.store(0, .monotonic);
    ring.published.store(0, .monotonic);
    ring.dropped.store(0, .monotonic);
    ring.seen_dropped = 0;
    ring.memory = .{};
    ring.seen_memory = .{};
    p.ring = ring;
    p.track = track;
    p.registration = registration_count.fetchAdd(1, .monotonic) +% 1;
    p.binding = .bound;
    ring.state.store(.live, .release);
    return true;
}

fn resizeLane(ring: *Lane, capacity: usize) !void {
    if (ring.records.len == capacity) return;
    const records = try pages.alloc(Record, capacity);
    pages.free(ring.records);
    ring.records = records;
    ring.record_mask = @intCast(capacity - 1);
}

// Tracks are immutable once published so a reused ring cannot relabel buffered history or captures.
fn trackId(slot: u8, label: []const u8) u8 {
    if (std.mem.eql(u8, label, "worker")) return slot;
    while (tracks_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer tracks_lock.store(false, .release);
    for (tracks[0..tracks_len], 0..) |*track, id| {
        if (track.slot == slot and std.mem.eql(u8, track.label[0..track.len], label)) return @intCast(max_threads + id);
    }
    if (tracks_len == tracks.len) return slot;
    const id = tracks_len;
    const track = &tracks[id];
    track.slot = slot;
    track.len = @intCast(label.len);
    @memcpy(track.label[0..label.len], label);
    tracks_len += 1;
    return @intCast(max_threads + id);
}

pub fn threadName(id: usize) []const u8 {
    if (id < max_threads) return if (id == 0) "main" else "worker";
    const track = &tracks[id - max_threads];
    return track.label[0..track.len];
}

fn intern(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 240 or !std.unicode.utf8ValidateSlice(text)) return null;
    const first = std.hash.Fnv1a_32.hash(text) % max_names;
    var reserved: ?*LabelSlot = null;
    // A competing producer may publish the same label before we do.
    defer if (reserved) |candidate| candidate.claimed.store(false, .release);
    for (0..max_names) |probe| {
        const i = (first + probe) % max_names;
        const slot = &labels[i].text;
        const published = slot.load(.acquire) orelse claim: {
            if (reserved == null) reserved = reserveLabel(text) orelse return null;
            if (slot.cmpxchgStrong(null, &reserved.?.text, .acq_rel, .acquire)) |other| break :claim other.?;
            reserved = null;
            return @intCast(i);
        };
        if (std.mem.eql(u8, published.*, text)) return @intCast(i);
    }
    return null;
}

fn reserveLabel(text: []const u8) ?*LabelSlot {
    for (&label_slots) |*slot| {
        if (slot.claimed.load(.monotonic)) continue;
        if (slot.claimed.cmpxchgStrong(false, true, .acq_rel, .monotonic) != null) continue;
        slot.text = text;
        return slot;
    }
    return null;
}

pub fn name(id: u16) []const u8 {
    return labels[id].text.load(.acquire).?.*;
}

/// Whether `id` has been an allocation tag: some counted allocation has used it.
pub fn isTagged(id: u16) bool {
    if (!enabled) return false;
    return tagged[id / 64].load(.acquire) & (@as(u64, 1) << @as(u6, @truncate(id))) != 0;
}

pub fn findName(text: []const u8) ?u16 {
    if (!enabled) return null;
    const first = std.hash.Fnv1a_32.hash(text) % max_names;
    for (0..max_names) |probe| {
        const i = (first + probe) % max_names;
        const published = labels[i].text.load(.acquire) orelse return null;
        if (std.mem.eql(u8, published.*, text)) return @intCast(i);
    }
    return null;
}

pub fn prepareMain() void {
    if (!enabled or producer.main) return;
    prepareMainWith(.{}) catch {
        // The flat profiler still works if the OS cannot reserve timeline storage.
        producer.main = true;
        producer.binding = .bound;
    };
}

pub fn prepareMainWith(config: Config) !void {
    if (!enabled) return;
    const resize_history = history.len != config.history_frames or collecting.events.len != config.frame_events;
    const frames: []Frame = if (resize_history) try pages.alloc(Frame, config.history_frames) else &.{};
    errdefer pages.free(frames);
    const events: []Event = if (resize_history) try pages.alloc(Event, (config.history_frames + 1) * config.frame_events) else &.{};
    errdefer pages.free(events);

    const main = &lanes[0];
    if (producer.ring != main) {
        var next: Producer = .{};
        if (!bindLane(&next, 0, "main", config.lane_events)) return error.ProfilerLaneUnavailable;
        if (producer.ring != null) release(&producer);
        producer = next;
    } else if (main.records.len != config.lane_events) {
        try resizeLane(main, config.lane_events);
        main.published.store(0, .monotonic);
        main.consumed.store(0, .monotonic);
        producer.head = 0;
    }
    if (resize_history) {
        for (frames, 1..) |*frame, i| frame.* = .{
            .events = events[i * config.frame_events ..][0..config.frame_events],
        };
        pages.free(history);
        pages.free(history_events);
        history = frames;
        history_events = events;
        collecting = .{ .events = events[0..config.frame_events] };
    }
    lane_count.store(config.lane_count, .monotonic);
    lane_events.store(config.lane_events, .monotonic);
    producer.main = true;
}

// Only the frame thread calls this, after the other producers and capture writer have stopped.
pub fn deinitMain() void {
    if (!enabled) return;
    producer = .{};
    for (&lanes) |*ring| {
        pages.free(ring.records);
        ring.* = .{};
    }
    lost.store(0, .monotonic);
    free_generation.store(0, .monotonic);
    orphan_memory = .{};
    @memset(&tagged, .init(0));
    @memset(&labels, .{});
    @memset(&seen_counts, .{});
    @memset(&label_slots, .{});
    tracks_len = 0;
    pages.free(history);
    pages.free(history_events);
    history = &.{};
    history_events = &.{};
    collecting = .{};
    lane_count.store((Config{}).lane_count, .monotonic);
    lane_events.store((Config{}).lane_events, .monotonic);
}

pub fn beginMain() void {
    prepareMain();
    producer.resetDepth();
    producer.active = true;
}

pub fn mainThread() bool {
    return producer.main;
}

pub fn mainActive() bool {
    return producer.main and producer.active;
}

pub fn endMain() void {
    producer.active = false;
}

/// Drop the abandoned frame's main-lane events without advancing its allocation baseline.
pub fn discardMain() void {
    endMain();
    if (producer.ring) |ring| ring.consumed.store(ring.published.load(.acquire), .release);
}

inline fn current() ?*Producer {
    retryRegistration(&producer);
    if (producer.ring == null) {
        _ = lost.fetchAdd(1, .monotonic);
        return null;
    }
    if (producer.main and !producer.active) return null;
    return &producer;
}

pub const Span = struct {
    start_ns: u64 = 0,
    serial: u64 = 0,
    registration: u32 = 0,
    id: u16 = no_label,
    depth: u8 = 0,

    pub fn valid(span: Span) bool {
        return span.serial != 0;
    }

    pub fn labelId(span: Span) ?u16 {
        return if (span.id == no_label) null else span.id;
    }
};

pub const Zone = if (enabled) struct {
    span: Span,

    pub inline fn end(z: Zone) void {
        _ = endSpan(z.span);
    }
} else struct {
    pub inline fn end(_: Zone) void {}
};

/// Standalone audio builds share the timeline without importing the GPU profiler.
pub inline fn zone(comptime label: []const u8) Zone {
    if (!enabled) return .{};
    return .{ .span = begin(label) };
}

pub inline fn begin(text: []const u8) Span {
    const p = current() orelse return .{};
    return beginZone(p, p.labelId(text) orelse return .{});
}

inline fn beginZone(p: *Producer, id: u16) Span {
    if (p.depth == max_depth) {
        if (p.main) {
            p.drop(1);
            return .{ .id = id };
        }
        p.resetDepth();
    }
    const depth = p.depth;
    p.serial +%= 1;
    p.snapshots[depth] = .{ .memory = p.memory, .serial = p.serial };
    p.depth +%= 1;
    return .{ .start_ns = nowNs(), .id = id, .depth = depth, .registration = p.registration, .serial = p.serial };
}

pub inline fn endSpan(s: Span) ?u64 {
    if (!s.valid()) return null;
    return finishZone(&producer, s);
}

inline fn finishZone(p: *Producer, s: Span) ?u64 {
    if (p.ring == null or p.registration != s.registration or s.depth >= p.depth or
        p.snapshots[s.depth].serial != s.serial) return null;

    const now = nowNs();
    const leaked = p.depth -% s.depth -% 1;
    if (leaked != 0) p.drop(leaked);
    p.depth = s.depth;
    const memory = p.memory.since(p.snapshots[s.depth].memory);
    p.push(.{
        .start_ns = s.start_ns,
        .end_ns = now,
        .name = s.id,
        .thread = p.track,
        .depth = s.depth,
        .allocs = memory.allocs,
        .alloc_bytes = memory.alloc_bytes,
        .frees = memory.frees,
        .free_bytes = memory.free_bytes,
    });
    return now -| s.start_ns;
}

pub const AudioStage = enum { callback, render, mix, inserts, stream_decode };

/// The audio callback uses a mixer-owned producer. Dynamic TLS on some platforms can allocate on first access.
pub const AudioRecorder = if (enabled) struct {
    producer: Producer = .{},
    names: [std.enums.values(AudioStage).len]?u16 = @splat(null),

    pub fn init() AudioRecorder {
        var recorder: AudioRecorder = .{};
        register(&recorder.producer, "audio");
        if (recorder.producer.ring != null) {
            inline for (std.enums.values(AudioStage), &recorder.names) |stage, *id| {
                id.* = recorder.producer.labelId("host.audio." ++ @tagName(stage));
            }
        }
        return recorder;
    }

    pub fn deinit(recorder: *AudioRecorder) void {
        release(&recorder.producer);
    }

    pub inline fn zone(recorder: *AudioRecorder, stage: AudioStage) AudioZone {
        const p = &recorder.producer;
        if (p.ring == null) {
            if (stage == .callback) _ = lost.fetchAdd(1, .monotonic);
            return .{};
        }
        if (stage == .callback) p.resetDepth();
        const id = recorder.names[@backingInt(stage)] orelse return .{};
        return .{ .owner = p, .span = beginZone(p, id) };
    }
} else struct {
    pub fn init() AudioRecorder {
        return .{};
    }

    pub fn deinit(_: *AudioRecorder) void {}

    pub inline fn zone(_: *AudioRecorder, _: AudioStage) AudioZone {
        return .{};
    }
};

const AudioZone = if (enabled) struct {
    owner: ?*Producer = null,
    span: Span = .{},

    pub inline fn end(z: AudioZone) void {
        if (z.owner) |p| _ = finishZone(p, z.span);
    }
} else struct {
    pub inline fn end(_: AudioZone) void {}
};

pub fn point(text: []const u8, kind: @FieldType(Event, "kind"), value: f64) void {
    const p = current() orelse return;
    const id = p.labelId(text) orelse return;
    const now = nowNs();
    p.push(.{ .start_ns = now, .end_ns = now, .name = id, .thread = p.track, .kind = kind, .value = value });
}

pub fn allocation(text: []const u8, delta: Memory) void {
    const p = &producer;
    retryRegistration(p);
    if (p.labelId(text)) |id| {
        const slot = &labels[id];
        // One more atomic add per operation; the counts are per tag, so an allocation can be traced to its owner.
        if (delta.allocs != 0) _ = slot.allocs.fetchAdd(delta.allocs, .monotonic);
        if (delta.frees != 0) _ = slot.frees.fetchAdd(delta.frees, .monotonic);
        if (delta.alloc_bytes >= delta.free_bytes) {
            _ = slot.live.fetchAdd(delta.alloc_bytes - delta.free_bytes, .monotonic);
        } else {
            _ = slot.live.fetchSub(delta.free_bytes - delta.alloc_bytes, .monotonic);
        }
        const bit = @as(u64, 1) << @as(u6, @truncate(id));
        const word = &tagged[id / 64];
        if (word.load(.monotonic) & bit == 0) _ = word.fetchOr(bit, .release);
    }
    p.memory.add(delta);
    if (!p.main) {
        if (p.ring) |ring| ring.memory.add(delta) else orphan_memory.add(delta);
    }
}

pub const Frame = struct {
    len: usize = 0,
    events: []Event = &.{},
    memory: Memory = .{},
    dropped: u32 = 0,
    /// The allocation tags seen so far, ascending by label id (a hash slot of the name, so which tags overflow is arbitrary but stable), with this
    /// frame's allocation and free counts (the first `max_tags`; `tags_dropped` counts the rest; the `live_bytes` events
    /// carry all of them).
    tag_count: u8 = 0,
    /// Tags past `max_tags` that this frame's `tags` table could not hold.
    tags_dropped: u8 = 0,
    tags: [max_tags]TagCounts = @splat(.{}),

    pub fn slice(f: *const Frame) []const Event {
        return f.events[0..f.len];
    }

    /// Appends a lane event while leaving `reserve` slots for the tag events appended after the lanes drain.
    fn appendLane(f: *Frame, event: Event, reserve: usize) void {
        if (f.len + reserve >= f.events.len) {
            f.dropped +|= 1;
            return;
        }
        f.append(event);
    }

    fn append(f: *Frame, event: Event) void {
        if (f.len == f.events.len) {
            f.dropped +|= 1;
            return;
        }
        f.events[f.len] = event;
        f.len += 1;
    }
};

var history: []Frame = &.{};
var history_events: []Event = &.{};
var collecting: if (enabled) Frame else void = if (enabled) .{} else {};
const empty_frame: Frame = .{};

pub fn recent(index: u64) *const Frame {
    return if (history.len == 0) &empty_frame else &history[index % history.len];
}

pub fn keep(index: u64) void {
    if (history.len == 0) return;
    const f = &history[index % history.len];
    f.len = collecting.len;
    @memcpy(f.events[0..f.len], collecting.slice());
}

pub fn collect(start: u64, now: u64) *const Frame {
    const f = &collecting;
    f.len = 0;
    f.memory = producer.memory.since(producer.frame_memory);
    producer.frame_memory = producer.memory;
    f.memory.add(orphan_memory.drain());
    f.dropped = lost.swap(0, .monotonic);
    f.tag_count = 0;
    f.tags_dropped = 0;
    const main_lane = producer.ring;
    // The tag events come after the lanes drain but must survive a zone overflow (a spike frame is the one worth reading):
    // their slots, at most half the frame's events, are held back from the zones.
    var tag_events: usize = 0;
    if (main_lane != null) for (&tagged) |*word| {
        tag_events += @popCount(word.load(.acquire));
    };
    const reserve = @min(tag_events, f.events.len / 2);
    var freed_lane = false;
    for (&lanes) |*ring| {
        const state = ring.state.load(.acquire);
        if (state != .live and state != .retired) continue;
        const upto = ring.published.load(.acquire);
        const previous = ring.consumed.load(.monotonic);
        var tail = previous;
        if (tail != upto) {
            const mask = ring.record_mask;
            while (tail != upto) : (tail +%= 1) {
                const event = ring.records[tail & mask];
                if (event.end_ns > now) break;
                if (main_lane != ring or event.end_ns >= start) f.appendLane(event, reserve);
            }
            ring.consumed.store(tail, .release);
        }
        if (main_lane != ring) {
            const memory = ring.memory.load();
            f.memory.add(memory.since(ring.seen_memory));
            ring.seen_memory = memory;
        }
        const dropped = ring.dropped.load(.monotonic);
        f.dropped +|= dropped -% ring.seen_dropped;
        ring.seen_dropped = dropped;
        if (state == .retired and tail == upto) {
            ring.state.store(.free, .release);
            freed_lane = true;
        }
    }
    if (freed_lane) _ = free_generation.fetchAdd(1, .release);
    if (main_lane != null) for (&tagged, 0..) |*word, group| {
        var bits = word.load(.acquire);
        while (bits != 0) : (bits &= bits - 1) {
            const id = group * 64 + @ctz(bits);
            const slot = &labels[id];
            const live = slot.live.load(.monotonic);
            const allocs = slot.allocs.load(.monotonic);
            const frees = slot.frees.load(.monotonic);
            const seen = &seen_counts[id];
            const counts: TagCounts = .{ .id = @intCast(id), .live_bytes = live, .allocs = allocs -% seen.allocs, .frees = frees -% seen.frees };
            seen.* = .{ .allocs = allocs, .frees = frees };
            if (f.tag_count < max_tags) {
                f.tags[f.tag_count] = counts;
                f.tag_count += 1;
            } else {
                f.tags_dropped +|= 1;
            }
            f.append(.{
                .kind = .live_bytes,
                .name = @intCast(id),
                .thread = producer.track,
                .start_ns = now,
                .end_ns = now,
                .value = @floatFromInt(live),
                .allocs = counts.allocs,
                .frees = counts.frees,
            });
        }
    };
    return f;
}

test "concurrent thread ring drain stays ordered through wraparound" {
    if (!enabled) return error.SkipZigTest;
    prepareMain();
    defer deinitMain();
    const batches = 24;
    const batch_size = 192;
    const Worker = struct {
        start: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(usize) = .init(0),

        fn run(worker: *@This()) void {
            registerThread("concurrent-worker");
            defer unregisterThread();
            for (0..batches) |batch_index| {
                while (worker.start.load(.acquire) <= batch_index) std.atomic.spinLoopHint();
                for (0..batch_size) |i| point("concurrent-index", .plot, @floatFromInt(batch_index * batch_size + i));
                worker.done.store(batch_index + 1, .release);
            }
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    defer thread.join();
    var received: usize = 0;
    var ordered = true;
    for (0..batches) |batch_index| {
        worker.start.store(batch_index + 1, .release);
        while (true) {
            const done = worker.done.load(.acquire) > batch_index;
            beginMain();
            const end_ns = nowNs();
            endMain();
            const frame = collect(end_ns, end_ns);
            for (frame.slice()) |event| {
                if (!std.mem.eql(u8, name(event.name), "concurrent-index")) continue;
                ordered = ordered and event.kind == .plot and
                    event.value == @as(f64, @floatFromInt(received)) and
                    std.mem.eql(u8, "concurrent-worker", threadName(event.thread));
                received += 1;
            }
            if (done) break;
        }
    }
    try std.testing.expect(ordered);
    try std.testing.expectEqual(batches * batch_size, received);
}

test "worker nesting recovers from 200 leaked outer zones" {
    if (!enabled) return error.SkipZigTest;
    try prepareMainWith(.{ .frame_events = max_events });
    defer deinitMain();
    const Worker = struct {
        fn run() void {
            registerThread("leaky-worker");
            defer unregisterThread();
            for (0..200) |_| {
                _ = zone("leak");
                zone("still-recording").end();
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    const frame = collect(0, nowNs());
    try std.testing.expectEqual(@as(usize, 200), frame.slice().len);
    try std.testing.expectEqual(@as(u32, 200), frame.dropped);
}

test "audio callback resets 200 leaked outer zones" {
    if (!enabled) return error.SkipZigTest;
    prepareMain();
    defer deinitMain();
    var audio = AudioRecorder.init();
    defer audio.deinit();
    const Callback = struct {
        fn run(recorder: *AudioRecorder) void {
            for (0..200) |_| {
                _ = recorder.zone(.callback);
                recorder.zone(.mix).end();
            }
            recorder.zone(.callback).end();
        }
    };
    const thread = try std.Thread.spawn(.{}, Callback.run, .{&audio});
    thread.join();
    const frame = collect(0, nowNs());
    try std.testing.expectEqual(@as(usize, 201), frame.slice().len);
    try std.testing.expectEqual(@as(u32, 200), frame.dropped);
    for (frame.slice()[0..200]) |event| try std.testing.expectEqual(@as(u8, 1), event.depth);
    try std.testing.expectEqual(@as(u8, 0), frame.slice()[200].depth);
}

test "50 worker lifetimes can free after unregister without reacquiring a lane" {
    if (!enabled) return error.SkipZigTest;
    try prepareMainWith(.{ .lane_count = 3 });
    defer deinitMain();
    const Worker = struct {
        fn run() void {
            registerThread("short-lived");
            zone("job").end();
            allocation("lifetime-memory", .{ .allocs = 1, .alloc_bytes = 8 });
            unregisterThread();
            allocation("lifetime-memory", .{ .frees = 1, .free_bytes = 8 });
        }
    };
    for (0..50) |_| {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{});
        thread.join();
        const frame = collect(0, nowNs());
        try std.testing.expectEqual(@as(usize, 2), frame.slice().len);
        try std.testing.expectEqualStrings("job", name(frame.slice()[0].name));
        try std.testing.expectEqualDeep(Memory{ .allocs = 1, .alloc_bytes = 8, .frees = 1, .free_bytes = 8 }, frame.memory);
        for (lanes[1..3]) |*lane| try std.testing.expectEqual(.free, lane.state.load(.monotonic));
    }
}

test "laneless worker allocations count and implicit retry keeps its registered name" {
    if (!enabled) return error.SkipZigTest;
    try prepareMainWith(.{ .lane_count = 2 });
    defer deinitMain();
    var holder = AudioRecorder.init();
    const Worker = struct {
        phase: Atomic(u8) = .init(0),

        fn run(w: *@This()) void {
            var label = "retry-worker".*;
            registerThread(&label);
            @memset(&label, 'x');
            allocation("orphan", .{ .allocs = 2, .alloc_bytes = 18 });
            allocation("orphan", .{ .frees = 1, .free_bytes = 9 });
            w.phase.store(1, .release);
            while (w.phase.load(.acquire) != 2) std.atomic.spinLoopHint();
            defer unregisterThread();
            zone("rebound").end();
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (worker.phase.load(.acquire) != 1) std.atomic.spinLoopHint();
    holder.deinit();
    const memory = collect(0, nowNs()).memory;
    worker.phase.store(2, .release);
    thread.join();
    const next = collect(0, nowNs());
    try std.testing.expectEqualDeep(Memory{ .allocs = 2, .alloc_bytes = 18, .frees = 1, .free_bytes = 9 }, memory);
    try std.testing.expectEqualDeep(Memory{}, next.memory);
    try std.testing.expectEqual(@as(usize, 2), next.slice().len);
    try std.testing.expectEqualStrings("rebound", name(next.slice()[0].name));
    try std.testing.expectEqualStrings("retry-worker", threadName(next.slice()[0].thread));
}

test "concurrent worker lane recycling preserves allocation totals" {
    if (!enabled) return error.SkipZigTest;
    try prepareMainWith(.{ .lane_count = 3 });
    defer deinitMain();
    const jobs = 200;
    const Workers = struct {
        done: Atomic(usize) = .init(0),

        fn run(workers: *@This()) void {
            defer _ = workers.done.fetchAdd(1, .release);
            for (0..jobs) |_| {
                const deadline = nowNs() + 5 * std.time.ns_per_s;
                while (producer.ring == null) {
                    registerThread("recycling-worker");
                    if (nowNs() >= deadline) return;
                    std.atomic.spinLoopHint();
                }
                allocation("recycling", .{ .allocs = 1, .alloc_bytes = 8 });
                zone("recycling-job").end();
                unregisterThread();
                allocation("recycling", .{ .frees = 1, .free_bytes = 8 });
            }
        }
    };
    var workers: Workers = .{};
    var threads: [3]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    var spawn_error: ?std.Thread.SpawnError = null;
    for (&threads) |*thread| {
        thread.* = std.Thread.spawn(.{}, Workers.run, .{&workers}) catch |err| {
            spawn_error = err;
            break;
        };
        spawned += 1;
    }
    var memory: Memory = .{};
    var zones: usize = 0;
    while (true) {
        const done = workers.done.load(.acquire) == spawned;
        const frame = collect(0, nowNs());
        memory.add(frame.memory);
        for (frame.slice()) |event| {
            if (event.kind == .zone) zones += 1;
        }
        if (done) break;
    }
    if (spawn_error) |err| return err;
    try std.testing.expectEqual(jobs * threads.len, zones);
    try std.testing.expectEqualDeep(Memory{
        .allocs = jobs * threads.len,
        .alloc_bytes = jobs * threads.len * 8,
        .frees = jobs * threads.len,
        .free_bytes = jobs * threads.len * 8,
    }, memory);
}
