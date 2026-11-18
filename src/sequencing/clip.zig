//! ClipScheduler: beats in, ordered playback rows out. Pure: no clock, no allocation beyond its own tables. The sim
//! emits beats; the host plays the rows. Every number is a whole sim tick, so the same beats give the same rows.
//!
//! Placement decides each clip's start tick:
//!  - `.at_tick`: starts at the beat's tick (a join: it runs beside whatever else is playing).
//!  - `.append`: starts at the later of the beat's tick and the end of the previous clip in its lane.
//!  - `.after_cause_impact`: starts when the cause clip's impact lands (falls back to the beat's tick if the cause
//!    was never scheduled), but not before the beat's own tick.
//!  - `.barrier`: starts after every clip scheduled so far has ended.
//! Beats are placed in order of (tick, priority high first, lane, submit order); the returned rows are sorted by
//! (start tick, priority high first, lane, submit order).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Placement = enum { at_tick, append, after_cause_impact, barrier };

pub const no_cause: u32 = 0;

pub const Beat = struct {
    /// Unique, nonzero; a child's `cause` names it.
    id: u32,
    cause: u32 = no_cause,
    /// Tick the sim emitted the beat.
    tick: u32,
    priority: u8 = 0,
    lane: u16 = 0,
    placement: Placement = .at_tick,
    /// Clip length in ticks.
    duration: u32 = 0,
    /// Offset of the impact phase inside the clip, clamped to `duration`.
    impact_offset: u32 = 0,
};

pub const Clip = struct {
    beat: u32,
    lane: u16,
    priority: u8,
    start: u32,
    impact: u32,
    end: u32,
};

const Planned = struct {
    beat: Beat,
    seq: u32,
};

pub const ClipScheduler = struct {
    gpa: Allocator,
    pending: std.ArrayList(Planned) = .empty,
    next_seq: u32 = 0,
    /// Next free tick per lane.
    lane_free: std.AutoArrayHashMapUnmanaged(u16, u32) = .empty,
    /// Scheduled clips by beat id, for cause anchoring.
    placed: std.AutoHashMapUnmanaged(u32, Clip) = .empty,
    max_end: u32 = 0,

    pub fn init(gpa: Allocator) ClipScheduler {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *ClipScheduler) void {
        s.pending.deinit(s.gpa);
        s.lane_free.deinit(s.gpa);
        s.placed.deinit(s.gpa);
        s.* = undefined;
    }

    /// Forgets all state, including lane occupancy and known clips.
    pub fn reset(s: *ClipScheduler) void {
        s.pending.clearRetainingCapacity();
        s.lane_free.clearRetainingCapacity();
        s.placed.clearRetainingCapacity();
        s.next_seq = 0;
        s.max_end = 0;
    }

    pub fn submit(s: *ClipScheduler, beat: Beat) Allocator.Error!void {
        std.debug.assert(beat.id != no_cause);
        try s.pending.append(s.gpa, .{ .beat = beat, .seq = s.next_seq });
        s.next_seq += 1;
    }

    /// Places every pending beat and appends the resulting rows to `out`, in playback order. Lane and cause state
    /// carries over to later flushes.
    pub fn flush(s: *ClipScheduler, out: *std.ArrayList(Clip)) Allocator.Error!void {
        const order = struct {
            fn lt(_: void, a: Planned, b: Planned) bool {
                if (a.beat.tick != b.beat.tick) return a.beat.tick < b.beat.tick;
                if (a.beat.priority != b.beat.priority) return a.beat.priority > b.beat.priority;
                if (a.beat.lane != b.beat.lane) return a.beat.lane < b.beat.lane;
                return a.seq < b.seq;
            }
        }.lt;
        std.mem.sort(Planned, s.pending.items, {}, order);

        const first = out.items.len;
        const seqs = try s.gpa.alloc(u32, s.pending.items.len);
        defer s.gpa.free(seqs);
        try out.ensureUnusedCapacity(s.gpa, s.pending.items.len);

        for (s.pending.items, 0..) |p, i| {
            const clip = try s.place(p.beat);
            out.appendAssumeCapacity(clip);
            seqs[i] = p.seq;
        }
        s.pending.clearRetainingCapacity();

        // Sort the new rows by playback order, keeping submit order as the last tiebreak.
        const Row = struct { clip: Clip, seq: u32 };
        const rows = try s.gpa.alloc(Row, out.items.len - first);
        defer s.gpa.free(rows);
        for (out.items[first..], seqs, 0..) |c, q, i| rows[i] = .{ .clip = c, .seq = q };
        std.mem.sort(Row, rows, {}, struct {
            fn lt(_: void, a: Row, b: Row) bool {
                if (a.clip.start != b.clip.start) return a.clip.start < b.clip.start;
                if (a.clip.priority != b.clip.priority) return a.clip.priority > b.clip.priority;
                if (a.clip.lane != b.clip.lane) return a.clip.lane < b.clip.lane;
                return a.seq < b.seq;
            }
        }.lt);
        for (rows, 0..) |r, i| out.items[first + i] = r.clip;
    }

    /// Drops bookkeeping for clips that ended before `tick` (they can no longer anchor children usefully).
    pub fn prune(s: *ClipScheduler, tick: u32) void {
        var it = s.placed.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.end < tick) s.placed.removeByPtr(e.key_ptr);
        }
    }

    fn place(s: *ClipScheduler, b: Beat) Allocator.Error!Clip {
        const lane_end = s.lane_free.get(b.lane) orelse 0;
        const start: u32 = switch (b.placement) {
            .at_tick => b.tick,
            .append => @max(b.tick, lane_end),
            .barrier => @max(b.tick, s.max_end),
            .after_cause_impact => if (s.placed.get(b.cause)) |c| @max(b.tick, c.impact) else b.tick,
        };
        // Saturating: a clip near the end of the u32 tick range is clamped to it rather than wrapping.
        const impact = start +| @min(b.impact_offset, b.duration);
        const end = start +| b.duration;
        const clip: Clip = .{ .beat = b.id, .lane = b.lane, .priority = b.priority, .start = start, .impact = impact, .end = end };
        try s.placed.put(s.gpa, b.id, clip);
        try s.lane_free.put(s.gpa, b.lane, @max(lane_end, end));
        s.max_end = @max(s.max_end, end);
        return clip;
    }
};

fn ids(rows: []const Clip, buf: []u32) []u32 {
    for (rows, 0..) |r, i| buf[i] = r.beat;
    return buf[0..rows.len];
}

test "join ordering by tick, priority, lane, submit order" {
    var s = ClipScheduler.init(std.testing.allocator);
    defer s.deinit();
    var out: std.ArrayList(Clip) = .empty;
    defer out.deinit(std.testing.allocator);

    try s.submit(.{ .id = 1, .tick = 10, .duration = 4 });
    try s.submit(.{ .id = 2, .tick = 5, .duration = 4 });
    try s.submit(.{ .id = 3, .tick = 10, .priority = 9, .lane = 2, .duration = 4 });
    try s.submit(.{ .id = 4, .tick = 10, .priority = 9, .lane = 1, .duration = 4 });
    try s.submit(.{ .id = 5, .tick = 10, .duration = 4 }); // same key as 1: submit order wins
    try s.flush(&out);
    var buf: [8]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 2, 4, 3, 1, 5 }, ids(out.items, &buf));
}

test "append serialises a lane, other lanes stay joined" {
    var s = ClipScheduler.init(std.testing.allocator);
    defer s.deinit();
    var out: std.ArrayList(Clip) = .empty;
    defer out.deinit(std.testing.allocator);

    try s.submit(.{ .id = 1, .tick = 0, .lane = 0, .placement = .append, .duration = 10 });
    try s.submit(.{ .id = 2, .tick = 2, .lane = 0, .placement = .append, .duration = 5 });
    try s.submit(.{ .id = 3, .tick = 3, .lane = 1, .placement = .append, .duration = 5 });
    try s.flush(&out);
    try std.testing.expectEqual(@as(u32, 10), out.items[2].start); // beat 2 waited for beat 1
    try std.testing.expectEqual(@as(u32, 15), out.items[2].end);
    try std.testing.expectEqual(@as(u32, 3), out.items[1].start); // lane 1 not delayed
    try std.testing.expectEqual(@as(u32, 3), out.items[1].beat);
}

test "barrier waits for everything; cause anchoring" {
    var s = ClipScheduler.init(std.testing.allocator);
    defer s.deinit();
    var out: std.ArrayList(Clip) = .empty;
    defer out.deinit(std.testing.allocator);

    try s.submit(.{ .id = 1, .tick = 0, .lane = 0, .duration = 10, .impact_offset = 6 }); // attack
    try s.submit(.{ .id = 2, .tick = 1, .lane = 1, .duration = 20 }); // long unrelated clip
    try s.submit(.{ .id = 3, .tick = 2, .lane = 2, .placement = .after_cause_impact, .cause = 1, .duration = 3 });
    try s.submit(.{ .id = 4, .tick = 3, .lane = 3, .placement = .barrier, .duration = 1 });
    try s.submit(.{ .id = 5, .tick = 4, .lane = 4, .placement = .after_cause_impact, .cause = 99, .duration = 1 });
    try s.flush(&out);
    // Sorted by start: 1@0, 2@1, 5@4 (unknown cause falls back to its tick), 3@6 (cause impact), 4@21 (barrier)
    var buf: [8]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 5, 3, 4 }, ids(out.items, &buf));
    try std.testing.expectEqual(@as(u32, 6), out.items[3].start);
    try std.testing.expectEqual(@as(u32, 21), out.items[4].start);
    try std.testing.expectEqual(@as(u32, 6), out.items[0].impact);
}

test "state carries across flushes; prune and reset" {
    var s = ClipScheduler.init(std.testing.allocator);
    defer s.deinit();
    var out: std.ArrayList(Clip) = .empty;
    defer out.deinit(std.testing.allocator);

    try s.submit(.{ .id = 1, .tick = 0, .lane = 0, .placement = .append, .duration = 10 });
    try s.flush(&out);
    try s.submit(.{ .id = 2, .tick = 1, .lane = 0, .placement = .append, .duration = 2 });
    try s.flush(&out);
    try std.testing.expectEqual(@as(u32, 10), out.items[1].start);
    s.prune(100);
    try std.testing.expectEqual(@as(u32, 0), s.placed.count());
    s.reset();
    try s.submit(.{ .id = 3, .tick = 1, .lane = 0, .placement = .append, .duration = 2 });
    try s.flush(&out);
    try std.testing.expectEqual(@as(u32, 1), out.items[2].start);
}

test "ticks at the u32 edge saturate instead of overflowing" {
    var s = ClipScheduler.init(std.testing.allocator);
    defer s.deinit();
    var out: std.ArrayList(Clip) = .empty;
    defer out.deinit(std.testing.allocator);

    const max = std.math.maxInt(u32);
    try s.submit(.{ .id = 1, .tick = max - 1, .lane = 0, .placement = .append, .duration = 10, .impact_offset = 5 });
    try s.submit(.{ .id = 2, .tick = 0, .lane = 0, .placement = .append, .duration = max, .impact_offset = max });
    try s.submit(.{ .id = 3, .tick = 0, .placement = .barrier, .duration = max });
    try s.flush(&out);
    // Processing order is by tick: beat 2 (tick 0) fills lane 0 to the end of time, so beat 1 starts there.
    for (out.items) |c| {
        try std.testing.expectEqual(@as(u32, max), c.end);
        if (c.beat == 1) {
            try std.testing.expectEqual(@as(u32, max), c.start);
            try std.testing.expectEqual(@as(u32, max), c.impact);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
}
