//! Fixed storage for the frame thread and single-producer worker lanes.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const data = @import("profile_capture.zig");
const enabled = @import("host_options").profiler;

pub const history_len = 240;
pub const queue_len = 1024;
pub const max_events = 512;
pub const max_threads = 32;
pub const max_names = 512;
const max_depth = 64;
const no_lane = std.math.maxInt(u8);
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
            .allocs = a.allocs - b.allocs,
            .alloc_bytes = a.alloc_bytes - b.alloc_bytes,
            .frees = a.frees - b.frees,
            .free_bytes = a.free_bytes - b.free_bytes,
        };
    }
};

const Record = struct {
    event: data.Event,
    memory_only: bool = false,
};
const Event = data.Event;

const Lane = struct {
    announced: Atomic(bool) = .init(false),
    label: [64]u8 = undefined,
    label_len: u8 = 0,
    consumed: Atomic(u32) = .init(0),
    published: Atomic(u32) = .init(0),
    dropped: Atomic(u32) = .init(0),
    seen_dropped: u32 = 0,
    records: [queue_len]Record = undefined,
};

const Label = struct {
    text: Atomic(?*const []const u8) = .init(null),
    live: Atomic(u64) = .init(0),
};

const Cached = struct { text: []const u8 = "", id: u16 = 0 };
const Producer = struct {
    id: u8 = no_lane,
    registered: bool = false,
    main: bool = false,
    active: bool = false,
    head: u32 = 0,
    dropped: u32 = 0,
    depth: u8 = 0,
    memory: Memory = .{},
    frame_memory: Memory = .{},
    snapshots: [max_depth]Memory = undefined,
    cache: [64]Cached = @splat(.{}),

    inline fn lane(p: *const Producer) *Lane {
        return &lanes[p.id];
    }

    inline fn drop(p: *Producer) void {
        p.dropped +%= 1;
        p.lane().dropped.store(p.dropped, .monotonic);
    }

    inline fn push(p: *Producer, record: Record) void {
        const ring = p.lane();
        if (p.head -% ring.consumed.load(.acquire) == queue_len) {
            p.drop();
            return;
        }
        ring.records[p.head % queue_len] = record;
        p.head +%= 1;
        ring.published.store(p.head, .release);
    }

    inline fn labelId(p: *Producer, text: []const u8) ?u16 {
        const index = (@intFromPtr(text.ptr) >> 2) % p.cache.len;
        const entry = &p.cache[index];
        if (entry.text.ptr == text.ptr and entry.text.len == text.len and text.len != 0) return entry.id;
        const id = intern(text) orelse {
            if (p.id == no_lane) {
                _ = lost.fetchAdd(1, .monotonic);
            } else {
                p.drop();
            }
            return null;
        };
        entry.* = .{ .text = text, .id = id };
        return id;
    }
};

var lanes: [if (enabled) max_threads else 0]Lane = @splat(.{});
var labels: [if (enabled) max_names else 0]Label = @splat(.{});
const LabelSlot = struct {
    claimed: Atomic(bool) = .init(false),
    text: []const u8 = undefined,
};
var label_slots: [if (enabled) max_names + max_threads else 0]LabelSlot = @splat(.{});
var tagged: [if (enabled) max_names / 64 else 0]Atomic(u64) = @splat(.init(0));
var next_lane: if (enabled) Atomic(u32) else void = if (enabled) .init(1) else {};
var lost: if (enabled) Atomic(u32) else void = if (enabled) .init(0) else {};
threadlocal var producer: if (enabled) Producer else void = if (enabled) .{} else {};

pub fn registerThread(text: []const u8) void {
    if (enabled) register(&producer, text);
}

fn register(p: *Producer, text: []const u8) void {
    if (p.registered) return;
    p.registered = true;
    const index = next_lane.fetchAdd(1, .monotonic);
    if (index >= max_threads) {
        _ = lost.fetchAdd(1, .monotonic);
        return;
    }
    bindLane(p, index, text);
}

fn bindLane(p: *Producer, index: u32, text: []const u8) void {
    const ring = &lanes[index];
    const label = if (text.len > 0 and text.len <= ring.label.len and std.unicode.utf8ValidateSlice(text)) text else "worker";
    @memcpy(ring.label[0..label.len], label);
    ring.label_len = @intCast(label.len);
    p.id = @intCast(index);
    p.registered = true;
    p.head = 0;
    p.dropped = 0;
    p.depth = 0;
    ring.announced.store(true, .release);
}

pub fn threadName(id: usize) []const u8 {
    const ring = &lanes[id];
    return ring.label[0..ring.label_len];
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

pub fn prepareMain() void {
    if (!enabled or producer.main) return;
    // Keep one slot available for the frame thread even if workers registered first.
    if (producer.id == no_lane) {
        if (!lanes[0].announced.load(.acquire)) bindLane(&producer, 0, "main") else registerThread("main");
    }
    producer.main = true;
}

pub fn beginMain() void {
    prepareMain();
    producer.frame_memory = producer.memory;
    producer.active = true;
}

pub fn mainActive() bool {
    return producer.main and producer.active;
}

pub fn endMain() void {
    producer.active = false;
}

inline fn current() ?*Producer {
    if (!producer.registered) registerThread("worker");
    if (producer.id == no_lane) {
        _ = lost.fetchAdd(1, .monotonic);
        return null;
    }
    if (producer.main and !producer.active) return null;
    return &producer;
}

pub const Span = struct {
    start_ns: u64 = 0,
    id: u16 = 0,
    depth: u8 = 0,
    lane: u8 = no_lane,

    pub fn valid(span: Span) bool {
        return span.lane != no_lane;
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
        p.drop();
        return .{};
    }
    const depth = p.depth;
    p.snapshots[depth] = p.memory;
    p.depth += 1;
    return .{ .start_ns = nowNs(), .id = id, .depth = depth, .lane = p.id };
}

pub inline fn endSpan(s: Span) ?u64 {
    if (!s.valid()) return null;
    return finishZone(&producer, s);
}

inline fn finishZone(p: *Producer, s: Span) ?u64 {
    if (!s.valid()) return null;
    if (p.id != s.lane or p.depth != s.depth + 1) {
        if (p.id != no_lane) p.drop();
        return null;
    }
    const now = nowNs();
    p.depth = s.depth;
    const memory = p.memory.since(p.snapshots[s.depth]);
    p.push(.{ .event = .{
        .start_ns = s.start_ns,
        .end_ns = now,
        .name = s.id,
        .thread = s.lane,
        .depth = s.depth,
        .allocs = memory.allocs,
        .alloc_bytes = memory.alloc_bytes,
        .frees = memory.frees,
        .free_bytes = memory.free_bytes,
    } });
    return if (p.main and p.active) now -| s.start_ns else null;
}

pub const AudioStage = enum { callback, render, mix, inserts, stream_decode };

/// The audio callback uses a mixer-owned producer. Dynamic TLS on some platforms can allocate on first access.
pub const AudioRecorder = if (enabled) struct {
    producer: Producer = .{},
    names: [std.enums.values(AudioStage).len]?u16 = @splat(null),

    pub fn init() AudioRecorder {
        var recorder: AudioRecorder = .{};
        register(&recorder.producer, "audio");
        if (recorder.producer.id != no_lane) {
            inline for (std.enums.values(AudioStage), &recorder.names) |stage, *id| {
                id.* = recorder.producer.labelId("host.audio." ++ @tagName(stage));
            }
        }
        return recorder;
    }

    pub inline fn zone(recorder: *AudioRecorder, stage: AudioStage) AudioZone {
        const p = &recorder.producer;
        const id = recorder.names[@backingInt(stage)] orelse return .{};
        return .{ .owner = p, .span = beginZone(p, id) };
    }
} else struct {
    pub fn init() AudioRecorder {
        return .{};
    }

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
    p.push(.{ .event = .{ .start_ns = now, .end_ns = now, .name = id, .thread = p.id, .kind = kind, .value = value } });
}

pub fn allocation(text: []const u8, delta: Memory) void {
    if (!producer.registered) registerThread("worker");
    const p = &producer;
    if (p.labelId(text)) |id| {
        const slot = &labels[id];
        if (delta.alloc_bytes >= delta.free_bytes) {
            _ = slot.live.fetchAdd(delta.alloc_bytes - delta.free_bytes, .monotonic);
        } else {
            _ = slot.live.fetchSub(delta.free_bytes - delta.alloc_bytes, .monotonic);
        }
        const bit = @as(u64, 1) << @as(u6, @truncate(id));
        const word = &tagged[id / 64];
        if (word.load(.monotonic) & bit == 0) _ = word.fetchOr(bit, .release);
    }
    if (p.main) {
        if (p.active) p.memory.add(delta);
        return;
    }
    _ = current() orelse return;
    p.memory.add(delta);
    const now = nowNs();
    p.push(.{ .memory_only = true, .event = .{
        .start_ns = now,
        .end_ns = now,
        .name = 0,
        .thread = p.id,
        .allocs = delta.allocs,
        .alloc_bytes = delta.alloc_bytes,
        .frees = delta.frees,
        .free_bytes = delta.free_bytes,
    } });
}

pub const Frame = struct {
    len: usize = 0,
    events: [max_events]Event = undefined,
    memory: Memory = .{},
    dropped: u32 = 0,

    pub fn slice(f: *const Frame) []const Event {
        return f.events[0..f.len];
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

var history: [if (enabled) history_len else 0]Frame = undefined;
var collecting: if (enabled) Frame else void = if (enabled) .{} else {};

pub fn recent(index: u64) *const Frame {
    return &history[index % history_len];
}

pub fn keep(index: u64) void {
    const f = &history[index % history_len];
    f.len = collecting.len;
    @memcpy(f.events[0..f.len], collecting.slice());
}

pub fn collect(start: u64, now: u64) *const Frame {
    const f = &collecting;
    f.len = 0;
    f.memory = producer.memory.since(producer.frame_memory);
    f.dropped = lost.swap(0, .monotonic);
    const count = @min(next_lane.load(.monotonic), max_threads);
    const main_lane: ?*Lane = if (producer.id == no_lane) null else producer.lane();
    for (lanes[0..count]) |*ring| {
        if (!ring.announced.load(.acquire)) continue;
        const upto = ring.published.load(.acquire);
        const previous = ring.consumed.load(.monotonic);
        var tail = previous;
        while (tail != upto) : (tail +%= 1) {
            const entry = &ring.records[tail % queue_len];
            const event = entry.event;
            if (event.end_ns > now) break;
            if (entry.memory_only) {
                f.memory.add(.{
                    .allocs = event.allocs,
                    .alloc_bytes = event.alloc_bytes,
                    .frees = event.frees,
                    .free_bytes = event.free_bytes,
                });
            } else if (main_lane != ring or event.end_ns >= start) f.append(event);
        }
        if (tail != previous) ring.consumed.store(tail, .release);
        const dropped = ring.dropped.load(.monotonic);
        f.dropped +|= dropped -% ring.seen_dropped;
        ring.seen_dropped = dropped;
    }
    if (main_lane != null) for (&tagged, 0..) |*word, group| {
        var bits = word.load(.acquire);
        while (bits != 0) : (bits &= bits - 1) {
            const id = group * 64 + @ctz(bits);
            f.append(.{
                .kind = .live_bytes,
                .name = @intCast(id),
                .thread = producer.id,
                .start_ns = now,
                .end_ns = now,
                .value = @floatFromInt(labels[id].live.load(.monotonic)),
            });
        }
    };
    return f;
}

test "concurrent thread ring drain stays ordered through wraparound" {
    if (!enabled) return error.SkipZigTest;
    prepareMain();
    const batches = 24;
    const batch_size = 192;
    const Worker = struct {
        start: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(usize) = .init(0),

        fn run(worker: *@This()) void {
            registerThread("concurrent-worker");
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
