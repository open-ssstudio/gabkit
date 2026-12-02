const std = @import("std");
const hwc = @import("hw_counters.zig");

const base_counter_names = [_][]const u8{
    "frame_ns",                   "cpu_ns",            "gpu_ns",      "fence_wait_ns", "setup_ns",        "prepare_ns",     "staging_ns",      "acquire_ns",       "encode_ns",                "submit_ns",
    "ticks",                      "draws",             "vertices",    "quads",         "instances",       "uploads",        "upload_bytes",    "textures_created", "texture_bytes_created",    "texture_bytes_resident",
    "atlas_pages",                "material_switches", "post_passes", "light_passes",  "lights",          "lights_dropped", "command_buffers", "submits",          "violations",               "presents",
    "allocs",                     "alloc_bytes",       "frees",       "free_bytes",    "alloc_violation", "zones_dropped",  "gpu_sync",        "gpu_split",        "shadow_occluders_dropped", "shadow_segments_dropped",
    "light_contributors_skipped",
    "present_wait_ns",
};

/// Added in version 4: the frame's hardware counter deltas in `hw_counters.Event` order (`hw_` plus the event name),
/// then a flags word: bit 0 counters were read, bit 1 a group was multiplexed and scaled, bits 2.. the events that
/// were counted completely (bit 2 + the `Event` index). An event outside the mask is stored as 0 and means
/// "unavailable", not zero; a version 2 or 3 file has none.
pub const hw_counter_names = blk: {
    var names: [hwc.event_count + 1][]const u8 = undefined;
    for (std.enums.values(hwc.Event), 0..) |e, i| names[i] = "hw_" ++ @tagName(e);
    names[hwc.event_count] = "hw_flags";
    break :blk names;
};
pub const base_counter_count = base_counter_names.len;
pub const counter_names = base_counter_names ++ hw_counter_names;
pub const hw_flags_index = base_counter_count + hwc.event_count;
pub const hw_flag_valid: u64 = 1;
pub const hw_flag_multiplexed: u64 = 2;
pub const hw_flag_mask_shift = 2;

/// True when counter `i` carries a real value in `frame`: always for the base counters, for a hardware event only
/// when the frame counted it completely. `hw_flags` is not a value and never aggregates.
pub fn counterApplies(frame: *const Frame, i: usize) bool {
    if (i < base_counter_count) return true;
    if (i >= hw_flags_index) return false;
    const flags = frame.counters[hw_flags_index];
    return flags & hw_flag_valid != 0 and (flags >> hw_flag_mask_shift) & (@as(u64, 1) << @intCast(i - base_counter_count)) != 0;
}

/// Render stages with per-frame hardware counters (version 5). The file stores the names, so a later version only appends
/// here; `profiler.stage(.name)` is the recording call. Several calls in a frame (one per scene, one per sort) are summed.
pub const Stage = enum(u8) {
    @"drawer.prepare",
    @"drawer.staging",
    @"drawer.encode",
    @"drawer.submit",
    @"scene3d.add",
    @"scene3d.vat",
    @"scene3d.sort",
    @"scene3d.shadow_cascade",
    @"scene3d.shadow_local",
    @"scene3d.encode_shadow",
    @"scene3d.encode_colour",
    @"scene3d.encode_ao",
};
pub const stage_count = std.enums.values(Stage).len;
pub const stage_names = blk: {
    var names: [stage_count][]const u8 = undefined;
    for (std.enums.values(Stage), 0..) |s, i| names[i] = @tagName(s);
    break :blk names;
};
const all_event_bits: u16 = (1 << hwc.event_count) - 1;

/// One stage's counters in one frame (version 5): how many times the stage ran (`calls`, at least 1), how many of those
/// calls were counted (`hw_calls`, at most `calls`: a call is not counted when the scope stack is full or a hybrid CPU
/// ran no counted interval), the events complete in every counted call (`mask`, bit = `hw_counters.Event` index) and
/// the counted calls' summed values. A value outside the mask is 0 and means "unavailable"; the sums cover the whole
/// stage only when `hw_calls == calls`. A stage that did not run has no record.
pub const ScopeRecord = struct {
    /// Index into `Profile.scope_names`.
    scope: u8,
    calls: u32,
    hw_calls: u32,
    mask: u16,
    counts: hwc.Counts = hwc.no_counts,
};

/// Counters stored per capture version: `{2: 41, 3: 42, 4: 52, 5: 52, 6: 52}`. A file reads with the counters after its count at
/// zero; a newer version extends `countersInVersion` and `counter_names` together. Every other version is `VersionMismatch`.
const v2_counter_count = 41;
const v3_counter_count = 42;
const v4_counter_count = 52;
comptime {
    std.debug.assert(base_counter_count == v3_counter_count);
    std.debug.assert(counter_names.len == v4_counter_count);
}

fn countersInVersion(file_version: u16) ?usize {
    return switch (file_version) {
        2 => v2_counter_count,
        3 => v3_counter_count,
        4, 5, 6 => v4_counter_count,
        else => null,
    };
}

/// The timeline zone around a blocking present call (swapchain acquire, presenting submit). Summaries list it last and
/// flag it as a wait: it is idle time until the display releases a frame, not cost.
pub const present_wait_zone = "host.present.wait";

pub const max_file_bytes = 64 * 1024 * 1024;
/// The stage count and the stage names, as the version 5 header holds them.
const stage_table_bytes = blk: {
    var n: usize = 2;
    for (stage_names) |name| n += 2 + name.len;
    break :blk n;
};
pub const max_tables_bytes = 16 + 256 * (2 + 64) + 512 * (2 + 240) + stage_table_bytes;
pub fn frameByteBound(events: usize) usize {
    return (3 + counter_names.len) * 10 + events * (5 + 8 + 6 * 10) + 10 + stage_count * (1 + 10 + 10 + 10 + hwc.event_count * 10);
}
const truncated_flag: u16 = 1;

fn counterIndex(comptime name: []const u8) usize {
    inline for (counter_names, 0..) |counter, i| {
        if (comptime std.mem.eql(u8, name, counter)) return i;
    }
    @compileError("unknown counter: " ++ name);
}

pub const EventKind = enum(u8) { zone = 0, mark = 1, plot = 2, live_bytes = 3 };

pub const Event = struct {
    start_ns: u64,
    end_ns: u64 = 0,
    name: u16,
    thread: u8 = 0,
    depth: u8 = 0,
    kind: EventKind = .zone,
    value: f64 = 0,
    allocs: u64 = 0,
    alloc_bytes: u64 = 0,
    frees: u64 = 0,
    free_bytes: u64 = 0,
};

/// The frames a capture holds, `first` to `last` inclusive; null for an empty capture.
pub fn captureRange(profile: *const Profile) ?FrameRange {
    if (profile.frames.len == 0) return null;
    var range: FrameRange = .{ .first = profile.frames[0].index, .last = profile.frames[0].index };
    for (profile.frames[1..]) |frame| {
        range.first = @min(range.first, frame.index);
        range.last = @max(range.last, frame.index);
    }
    return range;
}

/// `error.FrameRangeOutOfRange` when `range` selects no frame of `profile`. A range that only partly overlaps the capture
/// selects the frames it covers.
pub fn checkRange(profile: *const Profile, range: FrameRange) error{FrameRangeOutOfRange}!void {
    const held = captureRange(profile) orelse return error.FrameRangeOutOfRange;
    if (range.last < held.first or range.first > held.last) return error.FrameRangeOutOfRange;
}

pub const Frame = struct {
    index: u64,
    start_ns: u64,
    counters: [counter_names.len]u64,
    events: []const Event,
    /// Version 5: the render stages counted in the frame, by ascending `scope`.
    scopes: []const ScopeRecord = &.{},
};

pub const Profile = struct {
    threads: []const []const u8,
    names: []const []const u8,
    frames: []Frame,
    truncated: bool = false,
    /// The capture version the file was written with: version 2 `cpu_ns` includes the present wait, versions 3 and up
    /// exclude it. Version 4 and up carry hardware counters, version 5 also the per-stage ones, version 6 per-tag allocation
    /// counts in the `live_bytes` events.
    version: u16 = current_version,
    /// Version 5: the stage names `Frame.scopes` index. Empty for older files.
    scope_names: []const []const u8 = &.{},

    pub fn deinit(self: *Profile, a: std.mem.Allocator) void {
        for (self.threads) |name| a.free(name);
        for (self.names) |name| a.free(name);
        for (self.frames) |frame| {
            a.free(frame.events);
            a.free(frame.scopes);
        }
        for (self.scope_names) |name| a.free(name);
        a.free(self.scope_names);
        a.free(self.threads);
        a.free(self.names);
        a.free(self.frames);
        self.* = undefined;
    }
};

pub const FrameRange = struct { first: u64, last: u64 };

const magic = "GKPF";
/// Version 3 added the `present_wait_ns` counter and made `cpu_ns` exclude it; version 4 added the hardware counters;
/// version 5 the per-stage hardware counters; version 6 keeps the layout and gives each `live_bytes` event its tag's allocation
/// and free counts of the frame in `allocs` and `frees`. Version 2 to 5 files still decode.
const current_version: u16 = 6;
/// First version whose `live_bytes` events carry per-frame allocation counts (`Event.allocs`, `Event.frees`).
const tag_counts_version: u16 = 6;
const fixed_header_len = 16;
const min_stage_record_len = 4; // stage, calls, counted calls and mask
const min_event_len = 19; // kind/thread/depth, name, timestamps, value, and four counters

/// The header follows the tables; frames can be buffered and written as they finish.
pub fn writeHeader(w: *std.Io.Writer, threads: []const []const u8, names: []const []const u8, frame_count: usize) std.Io.Writer.Error!void {
    return writeHeaderWithFlag(w, threads, names, frame_count, false);
}

pub fn writeHeaderWithFlag(w: *std.Io.Writer, threads: []const []const u8, names: []const []const u8, frame_count: usize, truncated: bool) std.Io.Writer.Error!void {
    return writeHeaderVersion(w, current_version, threads, names, frame_count, truncated);
}

/// `writeHeaderWithFlag` for an older layout (versions 2 to 4 have no stage table): tests use it to build old files.
fn writeHeaderVersion(w: *std.Io.Writer, version: u16, threads: []const []const u8, names: []const []const u8, frame_count: usize, truncated: bool) std.Io.Writer.Error!void {
    std.debug.assert(threads.len <= @as(usize, std.math.maxInt(u8) + 1));
    std.debug.assert(names.len <= std.math.maxInt(u16));
    std.debug.assert(frame_count <= std.math.maxInt(u32));
    try w.writeAll(magic);
    try writeFixedInt(w, u16, version);
    try writeFixedInt(w, u16, if (truncated) truncated_flag else 0);
    try writeFixedInt(w, u16, @intCast(threads.len));
    try writeFixedInt(w, u16, @intCast(names.len));
    try writeFixedInt(w, u32, @intCast(frame_count));
    if (version >= 5) try writeFixedInt(w, u16, stage_count);
    for (threads) |name| try writeString(w, name);
    for (names) |name| try writeString(w, name);
    if (version >= 5) for (stage_names) |name| try writeString(w, name);
}

/// Writes one self-contained frame into the caller's preallocated output buffer.
pub fn writeFrame(w: *std.Io.Writer, frame: Frame) std.Io.Writer.Error!void {
    try writeFrameCounters(w, frame, counter_names.len);
    try writeVarint(w, frame.scopes.len);
    for (frame.scopes) |record| {
        try w.writeByte(record.scope);
        try writeVarint(w, record.calls);
        try writeVarint(w, record.hw_calls);
        try writeVarint(w, record.mask);
        for (record.counts, 0..) |value, e| if (record.mask & (@as(u16, 1) << @intCast(e)) != 0) try writeVarint(w, value);
    }
}

/// A frame up to its events with only the first `stored` counters: tests use it to build an older version's layout.
fn writeFrameCounters(w: *std.Io.Writer, frame: Frame, stored: usize) std.Io.Writer.Error!void {
    try writeVarint(w, frame.index);
    try writeVarint(w, frame.start_ns);
    for (frame.counters[0..stored]) |value| try writeVarint(w, value);
    try writeVarint(w, frame.events.len);
    for (frame.events) |event| {
        try w.writeByte(@backingInt(event.kind));
        try w.writeByte(event.thread);
        try w.writeByte(event.depth);
        try writeFixedInt(w, u16, event.name);
        try writeVarint(w, event.start_ns);
        try writeVarint(w, event.end_ns);
        try writeFixedInt(w, u64, @bitCast(event.value));
        try writeVarint(w, event.allocs);
        try writeVarint(w, event.alloc_bytes);
        try writeVarint(w, event.frees);
        try writeVarint(w, event.free_bytes);
    }
}

/// Decodes and validates the complete file before exposing any frame or event indices.
pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Profile {
    if (bytes.len < fixed_header_len or !std.mem.eql(u8, bytes[0..4], magic)) return error.CorruptData;
    var r: Reader = .{ .bytes = bytes, .pos = 4 };
    const file_version = try r.fixedInt(u16);
    const file_counters = countersInVersion(file_version) orelse return error.VersionMismatch;
    const flags = try r.fixedInt(u16);
    if (flags & ~truncated_flag != 0) return error.CorruptData;
    const thread_count = try r.fixedInt(u16);
    const name_count = try r.fixedInt(u16);
    const frame_count: usize = try r.fixedInt(u32);
    const scope_count: usize = if (file_version >= 5) try r.fixedInt(u16) else 0;

    if (thread_count > @as(u16, std.math.maxInt(u8) + 1) or scope_count > @as(usize, std.math.maxInt(u8) + 1)) return error.CorruptData;
    if (@as(usize, thread_count) + name_count + scope_count > r.remaining() / 2) return error.CorruptData;
    const threads = try a.alloc([]const u8, thread_count);
    errdefer a.free(threads);
    var parsed_threads: usize = 0;
    errdefer for (threads[0..parsed_threads]) |name| a.free(name);
    for (threads) |*name| {
        name.* = try r.string(a);
        parsed_threads += 1;
    }
    const names = try a.alloc([]const u8, name_count);
    errdefer a.free(names);
    var parsed_names: usize = 0;
    errdefer for (names[0..parsed_names]) |name| a.free(name);
    for (names) |*name| {
        name.* = try r.string(a);
        parsed_names += 1;
    }
    const scope_names = try a.alloc([]const u8, scope_count);
    errdefer a.free(scope_names);
    var parsed_scopes: usize = 0;
    errdefer for (scope_names[0..parsed_scopes]) |name| a.free(name);
    for (scope_names, 0..) |*name, i| {
        name.* = try r.string(a);
        parsed_scopes += 1;
        if (name.len == 0) return error.CorruptData;
        for (scope_names[0..i]) |earlier| if (std.mem.eql(u8, earlier, name.*)) return error.CorruptData;
    }

    // Index, start, counters, event count (and from version 5 the scope record count) each take at least one byte.
    if (frame_count > r.remaining() / (3 + file_counters + @intFromBool(file_version >= 5))) return error.CorruptData;
    const frames = try a.alloc(Frame, frame_count);
    errdefer a.free(frames);
    var parsed_frames: usize = 0;
    errdefer for (frames[0..parsed_frames]) |frame| {
        a.free(frame.events);
        a.free(frame.scopes);
    };
    for (frames) |*frame| {
        frame.index = try r.varint();
        frame.start_ns = try r.varint();
        frame.counters = @splat(0);
        for (frame.counters[0..file_counters]) |*counter| counter.* = try r.varint();
        const event_count_u64 = try r.varint();
        const event_count = std.math.cast(usize, event_count_u64) orelse return error.CorruptData;
        if (event_count > r.remaining() / min_event_len) return error.CorruptData;
        const events = try a.alloc(Event, event_count);
        errdefer a.free(events);
        for (events) |*event| {
            event.kind = std.enums.fromInt(EventKind, try r.byte()) orelse return error.CorruptData;
            event.thread = try r.byte();
            event.depth = try r.byte();
            event.name = try r.fixedInt(u16);
            event.start_ns = try r.varint();
            event.end_ns = try r.varint();
            event.value = @bitCast(try r.fixedInt(u64));
            event.allocs = try r.varint();
            event.alloc_bytes = try r.varint();
            event.frees = try r.varint();
            event.free_bytes = try r.varint();
            if (event.thread >= threads.len or event.name >= names.len or !std.math.isFinite(event.value)) return error.CorruptData;
            if (event.kind == .zone and event.end_ns < event.start_ns) return error.CorruptData;
        }
        frame.events = events;
        frame.scopes = &.{};
        if (file_version >= 5) {
            const record_count = std.math.cast(usize, try r.varint()) orelse return error.CorruptData;
            if (record_count > scope_count or record_count > r.remaining() / min_stage_record_len) return error.CorruptData;
            const records = try a.alloc(ScopeRecord, record_count);
            errdefer a.free(records);
            var previous: ?u8 = null;
            for (records) |*record| {
                record.scope = try r.byte();
                if (record.scope >= scope_count or (previous != null and record.scope <= previous.?)) return error.CorruptData;
                previous = record.scope;
                record.calls = std.math.cast(u32, try r.varint()) orelse return error.CorruptData;
                record.hw_calls = std.math.cast(u32, try r.varint()) orelse return error.CorruptData;
                if (record.calls == 0 or record.hw_calls > record.calls) return error.CorruptData;
                record.mask = std.math.cast(u16, try r.varint()) orelse return error.CorruptData;
                if (record.mask & ~all_event_bits != 0 or (record.hw_calls == 0 and record.mask != 0)) return error.CorruptData;
                record.counts = hwc.no_counts;
                for (&record.counts, 0..) |*value, e| if (record.mask & (@as(u16, 1) << @intCast(e)) != 0) {
                    value.* = try r.varint();
                };
            }
            frame.scopes = records;
        }
        parsed_frames += 1;
    }
    if (r.remaining() != 0) return error.CorruptData;
    return .{ .threads = threads, .names = names, .frames = frames, .truncated = flags & truncated_flag != 0, .version = file_version, .scope_names = scope_names };
}

fn writeString(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(value.len <= std.math.maxInt(u16));
    try writeFixedInt(w, u16, @intCast(value.len));
    try w.writeAll(value);
}

fn writeFixedInt(w: *std.Io.Writer, comptime T: type, value: T) std.Io.Writer.Error!void {
    try w.writeInt(T, value, .little);
}

fn writeVarint(w: *std.Io.Writer, value_: anytype) std.Io.Writer.Error!void {
    try w.writeUleb128(value_);
}

const Reader = struct {
    bytes: []const u8,
    pos: usize,

    fn remaining(r: Reader) usize {
        return r.bytes.len - r.pos;
    }

    fn take(r: *Reader, count: usize) ![]const u8 {
        if (count > r.remaining()) return error.CorruptData;
        const result = r.bytes[r.pos .. r.pos + count];
        r.pos += count;
        return result;
    }

    fn byte(r: *Reader) !u8 {
        return (try r.take(1))[0];
    }

    fn fixedInt(r: *Reader, comptime T: type) !T {
        var bytes: [@sizeOf(T)]u8 = undefined;
        @memcpy(&bytes, try r.take(@sizeOf(T)));
        return std.mem.readInt(T, &bytes, .little);
    }

    fn varint(r: *Reader) !u64 {
        var value: u64 = 0;
        for (0..10) |i| {
            const byte_ = try r.byte();
            if (i == 9 and byte_ > 1) return error.CorruptData;
            value |= @as(u64, byte_ & 0x7f) << @intCast(i * 7);
            if (byte_ & 0x80 == 0) return value;
        }
        return error.CorruptData;
    }

    fn string(r: *Reader, a: std.mem.Allocator) ![]const u8 {
        const len = try r.fixedInt(u16);
        const source = try r.take(len);
        if (!std.unicode.utf8ValidateSlice(source)) return error.CorruptData;
        return try a.dupe(u8, source);
    }
};

/// Writes Chrome/Perfetto's trace-event JSON. Input timestamps are monotonic nanoseconds; output timestamps are µs.
pub fn writeChromeTrace(profile: *const Profile, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const origin_ns = timeOrigin(profile);
    try w.writeAll("{\"traceEvents\":[");
    var first = true;
    try writeMetadata(w, &first, "process_name", 0, "gk-prof");
    try w.writeAll(",");
    first = false;
    try w.print("{{\"name\":\"gk-prof_time_origin\",\"ph\":\"M\",\"pid\":1,\"tid\":0,\"args\":{{\"origin_ns\":{d},\"units\":\"monotonic_ns\"}}}}", .{origin_ns});
    for (profile.threads, 0..) |thread, tid| {
        try w.writeAll(",");
        try w.writeAll("{\"name\":\"thread_name\",\"ph\":\"M\",\"pid\":1,\"tid\":");
        try w.print("{d},\"args\":{{\"name\":", .{tid});
        try writeJsonString(w, thread);
        try w.writeAll("}}");
    }
    for (profile.frames) |frame| for (frame.events) |event| {
        try w.writeAll(",{");
        try w.writeAll("\"name\":");
        try writeJsonString(w, profile.names[event.name]);
        try w.writeAll(",\"cat\":");
        try writeJsonString(w, @tagName(event.kind));
        try w.writeAll(",\"pid\":1,\"tid\":");
        try w.print("{d},\"ts\":{d:.3}", .{ event.thread, nsToUs(event.start_ns -| origin_ns) });
        switch (event.kind) {
            .zone => {
                try w.print(",\"ph\":\"X\",\"dur\":{d:.3},\"args\":{{\"depth\":{d}", .{ nsToUs(event.end_ns - event.start_ns), event.depth });
                if (event.allocs != 0) try w.print(",\"allocs\":{d}", .{event.allocs});
                if (event.alloc_bytes != 0) try w.print(",\"alloc_bytes\":{d}", .{event.alloc_bytes});
                if (event.frees != 0) try w.print(",\"frees\":{d}", .{event.frees});
                if (event.free_bytes != 0) try w.print(",\"free_bytes\":{d}", .{event.free_bytes});
                try w.writeAll("}}");
            },
            .mark => try w.writeAll(",\"ph\":\"i\",\"s\":\"t\"}"),
            .plot => try w.print(",\"ph\":\"C\",\"args\":{{\"value\":{d}}}}}", .{event.value}),
            .live_bytes => try w.print(",\"ph\":\"C\",\"args\":{{\"live_bytes\":{d}}}}}", .{event.value}),
        }
    };
    try w.writeAll("]}\n");
}

fn writeMetadata(w: *std.Io.Writer, first: *bool, name: []const u8, tid: u8, value: []const u8) std.Io.Writer.Error!void {
    if (!first.*) try w.writeAll(",");
    first.* = false;
    try w.writeAll("{\"name\":");
    try writeJsonString(w, name);
    try w.print(",\"ph\":\"M\",\"pid\":1,\"tid\":{d},\"args\":{{\"name\":", .{tid});
    try writeJsonString(w, value);
    try w.writeAll("}}");
}

fn writeJsonString(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    return std.json.Stringify.encodeJsonString(value, .{}, w);
}

fn timeOrigin(profile: *const Profile) u64 {
    var origin: ?u64 = null;
    for (profile.frames) |frame| {
        origin = if (origin) |old| @min(old, frame.start_ns) else frame.start_ns;
        for (frame.events) |event| origin = if (origin) |old| @min(old, event.start_ns) else event.start_ns;
    }
    return origin orelse 0;
}

fn nsToUs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000.0;
}

pub const DiffEntry = struct {
    name: []const u8,
    /// Null only for a hardware counter the side never counted (see `available`).
    baseline: ?f64,
    candidate: ?f64,
    delta: ?f64,
    percent: ?f64,
    impact: f128,
    /// False for a hardware counter that one side lacks, such as any capture without hardware counters (versions 2 and 3):
    /// there is no delta, not a delta of zero.
    available: bool = true,
    /// The per-frame medians behind a counter or tag row (`baseline` and `candidate` are the means). `impact` then orders by
    /// the median change and `tie` by the mean change. Rows without a median leave `has_p50` false.
    has_p50: bool = false,
    p50_baseline: ?f64 = null,
    p50_candidate: ?f64 = null,
    p50_delta: ?f64 = null,
    p50_percent: ?f64 = null,
    tie: f128 = 0,
};

/// A stage's median per-frame value of one hardware event, baseline against candidate (`DiffEntry.baseline` and `candidate`
/// are medians over the frames that counted the event).
pub const ScopeDiff = struct {
    entry: DiffEntry,
    event: []const u8,
    baseline_frames: usize,
    candidate_frames: usize,
};

/// The events `gk-prof diff` compares per stage.
const diff_scope_events = [_]hwc.Event{ .instructions, .cycles };

pub const DiffReport = struct {
    /// True when exactly one capture is version 2 and the other side's `cpu_ns` was raised by `present_wait_ns` to the
    /// version 2 meaning (the whole callback span). Versions 3 and 4 share one meaning and never normalise.
    cpu_normalised: bool = false,
    zones: []DiffEntry,
    counters: []DiffEntry,
    plots: []DiffEntry,
    live_bytes: []DiffEntry,
    scope_hw: []ScopeDiff,
    /// Per allocation tag, the frame's allocation and free counts (`name` is `TAG/allocs` or `TAG/frees`); a side older than
    /// version 6 has none, so such a row is not available.
    tag_allocs: []DiffEntry,
};

/// Aggregates both captures, then sorts each result set by absolute change in descending order.
pub fn compare(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile) !DiffReport {
    var old_zones = std.StringHashMap(u128).init(a);
    defer old_zones.deinit();
    var new_zones = std.StringHashMap(u128).init(a);
    defer new_zones.deinit();
    try addZoneTotals(&old_zones, baseline);
    try addZoneTotals(&new_zones, candidate);

    var zones: std.ArrayList(DiffEntry) = .empty;
    var it = old_zones.iterator();
    while (it.next()) |item| {
        const name = item.key_ptr.*;
        const old = item.value_ptr.*;
        const new = new_zones.get(name) orelse 0;
        try zones.append(a, makeDiff(name, perFrame(old, baseline.frames.len), perFrame(new, candidate.frames.len)));
    }
    it = new_zones.iterator();
    while (it.next()) |item| {
        if (old_zones.contains(item.key_ptr.*)) continue;
        try zones.append(a, makeDiff(item.key_ptr.*, 0, perFrame(item.value_ptr.*, candidate.frames.len)));
    }
    std.mem.sort(DiffEntry, zones.items, {}, diffImpactLess);

    // Version 2 `cpu_ns` is the callback span; versions 3 and 4 exclude the present wait. When exactly one side is version 2,
    // compare on the old meaning, where `cpu_ns + present_wait_ns` is exactly the version 2 span.
    const normalise = (baseline.version == 2) != (candidate.version == 2);
    const old_counters = sumCounters(baseline, normalise);
    const new_counters = sumCounters(candidate, normalise);
    var counters: std.ArrayList(DiffEntry) = .empty;
    for (counter_names, 0..) |name, i| {
        if (i == hw_flags_index) continue;
        const old_values = try counterValues(a, baseline, i, normalise);
        const new_values = try counterValues(a, candidate, i, normalise);
        if (i < base_counter_count) {
            try counters.append(a, withMedians(makeDiff(name, perFrame(old_counters[i], baseline.frames.len), perFrame(new_counters[i], candidate.frames.len)), old_values, new_values, continuousCounter(i)));
            continue;
        }
        // A hardware event is compared per frame that counted it. A side with no such frame (every version 2 and 3
        // capture, or a PMU without the event) has no value: the row is not available, never a change to or from zero.
        const old_frames = countFrames(baseline, i);
        const new_frames = countFrames(candidate, i);
        if (old_frames == 0 or new_frames == 0) {
            try counters.append(a, .{
                .name = name,
                .baseline = if (old_frames == 0) null else perFrame(old_counters[i], old_frames),
                .candidate = if (new_frames == 0) null else perFrame(new_counters[i], new_frames),
                .delta = null,
                .percent = null,
                .impact = 0,
                .available = false,
            });
            continue;
        }
        try counters.append(a, withMedians(makeDiff(name, perFrame(old_counters[i], old_frames), perFrame(new_counters[i], new_frames)), old_values, new_values, true));
    }
    std.mem.sort(DiffEntry, counters.items, {}, diffImpactLess);
    return .{
        .cpu_normalised = normalise,
        .zones = try zones.toOwnedSlice(a),
        .counters = try counters.toOwnedSlice(a),
        .plots = try namedDiffs(a, baseline, candidate, .plot),
        .live_bytes = try namedDiffs(a, baseline, candidate, .live_bytes),
        .scope_hw = try scopeDiffs(a, baseline, candidate),
        .tag_allocs = try tagDiffs(a, baseline, candidate),
    };
}

/// Counter `i`'s value in every frame of `profile` that has it, ascending (`legacy_cpu` as in `sumCounters`).
fn counterValues(a: std.mem.Allocator, profile: *const Profile, i: usize, legacy_cpu: bool) ![]u64 {
    var values: std.ArrayList(u64) = .empty;
    const cpu = counterIndex("cpu_ns");
    const wait = counterIndex("present_wait_ns");
    for (profile.frames) |*frame| {
        if (!counterApplies(frame, i)) continue;
        const raised = if (i == cpu and legacy_cpu and profile.version >= 3) frame.counters[wait] else 0;
        try values.append(a, frame.counters[i] +| raised);
    }
    std.mem.sort(u64, values.items, {}, std.sort.asc(u64));
    return values.items;
}

/// Whether counter `i` is a continuous measure (a time or a hardware count), whose diff ranks by the median delta. The rest
/// are event counts (allocs, frees, uploads, textures_created, draws, ...), sizes and flags: mostly 0 with sparse spikes, so
/// their median hides the change and they rank by the mean delta.
fn continuousCounter(i: usize) bool {
    return i >= base_counter_count or std.mem.endsWith(u8, counter_names[i], "_ns");
}

/// `entry` (a mean comparison) with the comparison of the per-frame medians of `old` and `new` (ascending, either may be
/// empty) added as the `p50` fields. With `lead_median` the row ranks by the median delta, the mean breaking ties, unless
/// both medians are 0 (the mean then ranks it); without it the mean ranks.
fn withMedians(entry: DiffEntry, old: []const u64, new: []const u64, lead_median: bool) DiffEntry {
    var row = entry;
    if (old.len == 0 or new.len == 0) return row;
    const median_row = makeDiff(entry.name, median(old), median(new));
    row.has_p50 = true;
    row.p50_baseline = median_row.baseline;
    row.p50_candidate = median_row.candidate;
    row.p50_delta = median_row.delta;
    row.p50_percent = median_row.percent;
    if (lead_median and (median_row.baseline.? != 0 or median_row.candidate.? != 0)) {
        row.tie = entry.impact;
        row.impact = median_row.impact;
    }
    return row;
}

/// Per frame allocation and free counts of one tag, ascending, from the `live_bytes` events of a version 6 capture.
const TagValues = struct { name: []const u8, allocs: []u64, frees: []u64 };

fn tagValues(a: std.mem.Allocator, profile: *const Profile) ![]TagValues {
    if (profile.version < tag_counts_version) return &.{};
    const positions = try a.alloc(usize, profile.frames.len);
    for (positions, 0..) |*position, i| position.* = i;
    const samples = try namedSamples(a, profile, positions, .live_bytes);
    var out: std.ArrayList(TagValues) = .empty;
    var i: usize = 0;
    while (i < samples.len) {
        const start = i;
        while (i < samples.len and std.mem.eql(u8, samples[i].name, samples[start].name)) i += 1;
        const allocs = try a.alloc(u64, i - start);
        const frees = try a.alloc(u64, i - start);
        for (samples[start..i], allocs, frees) |sample, *alloc, *free| {
            alloc.* = sample.allocs;
            free.* = sample.frees;
        }
        std.mem.sort(u64, allocs, {}, std.sort.asc(u64));
        std.mem.sort(u64, frees, {}, std.sort.asc(u64));
        try out.append(a, .{ .name = samples[start].name, .allocs = allocs, .frees = frees });
    }
    return out.items;
}

fn meanOf(values: []const u64) f64 {
    var sum: u128 = 0;
    for (values) |v| sum += v;
    return perFrame(sum, values.len);
}

fn findTag(tags: []const TagValues, name: []const u8) ?TagValues {
    for (tags) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

/// Per tag and kind (allocs, frees), the per-frame mean and median over the frames that sampled the tag. A tag only one side
/// has, or a side without per-tag counts (before version 6), is a row that is not available.
fn tagDiffs(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile) ![]DiffEntry {
    const old = try tagValues(a, baseline);
    const new = try tagValues(a, candidate);
    var rows: std.ArrayList(DiffEntry) = .empty;
    for ([_][]const TagValues{ old, new }, 0..) |side, side_index| {
        for (side) |tag| {
            if (side_index == 1 and findTag(old, tag.name) != null) continue;
            const other = findTag(if (side_index == 0) new else old, tag.name);
            for ([_][]const u8{ "allocs", "frees" }) |kind| {
                const mine = if (kind[0] == 'a') tag.allocs else tag.frees;
                const theirs: []const u64 = if (other) |o| (if (kind[0] == 'a') o.allocs else o.frees) else &.{};
                const base_values = if (side_index == 0) mine else theirs;
                const cand_values = if (side_index == 0) theirs else mine;
                const row_name = try std.fmt.allocPrint(a, "{s}/{s}", .{ tag.name, kind });
                if (base_values.len != 0 and cand_values.len != 0) {
                    try rows.append(a, withMedians(makeDiff(row_name, meanOf(base_values), meanOf(cand_values)), base_values, cand_values, false));
                } else {
                    try rows.append(a, .{
                        .name = row_name,
                        .baseline = if (base_values.len != 0) meanOf(base_values) else null,
                        .candidate = if (cand_values.len != 0) meanOf(cand_values) else null,
                        .delta = null,
                        .percent = null,
                        .impact = 0,
                        .available = false,
                    });
                }
            }
        }
    }
    std.mem.sort(DiffEntry, rows.items, {}, diffImpactLess);
    return rows.items;
}

/// Values of one hardware event of the stage `scope` over `selected` frames (all when null) that counted it completely,
/// ascending. A frame without the stage, an old file or an event outside the mask contributes nothing.
fn stageValues(a: std.mem.Allocator, profile: *const Profile, selected: ?[]const usize, scope: usize, event: usize) ![]u64 {
    var values: std.ArrayList(u64) = .empty;
    const n = if (selected) |positions| positions.len else profile.frames.len;
    for (0..n) |k| {
        const frame = &profile.frames[if (selected) |positions| positions[k] else k];
        for (frame.scopes) |record| {
            // Only a stage whose every call was counted has a whole-stage value.
            if (record.scope == scope and record.hw_calls == record.calls and record.mask & (@as(u16, 1) << @intCast(event)) != 0) try values.append(a, record.counts[event]);
        }
    }
    std.mem.sort(u64, values.items, {}, std.sort.asc(u64));
    return values.items;
}

/// Median of ascending `values`; the mean of the two middle ones for an even count.
fn median(values: []const u64) f64 {
    const mid = values.len / 2;
    if (values.len % 2 == 1) return @floatFromInt(values[mid]);
    return (@as(f64, @floatFromInt(values[mid - 1])) + @as(f64, @floatFromInt(values[mid]))) / 2;
}

fn scopeIndex(profile: *const Profile, name: []const u8) ?usize {
    for (profile.scope_names, 0..) |candidate, i| if (std.mem.eql(u8, candidate, name)) return i;
    return null;
}

/// Per-stage medians of `diff_scope_events`, matched by stage name. A stage or event only one side counted (an older file,
/// a PMU without the event) is a row with `available` false, never a change to or from zero; one neither counted has no row.
fn scopeDiffs(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile) ![]ScopeDiff {
    var rows: std.ArrayList(ScopeDiff) = .empty;
    for ([_]*const Profile{ baseline, candidate }, 0..) |side, side_index| {
        for (side.scope_names) |name| {
            // A name both sides have is handled from the baseline.
            if (side_index == 1 and scopeIndex(baseline, name) != null) continue;
            for (diff_scope_events) |event| {
                const e = @intFromEnum(event);
                const old = if (scopeIndex(baseline, name)) |i| try stageValues(a, baseline, null, i, e) else &.{};
                const new = if (scopeIndex(candidate, name)) |i| try stageValues(a, candidate, null, i, e) else &.{};
                if (old.len == 0 and new.len == 0) continue;
                var entry: DiffEntry = if (old.len != 0 and new.len != 0)
                    makeDiff(name, median(old), median(new))
                else
                    .{ .name = name, .baseline = null, .candidate = null, .delta = null, .percent = null, .impact = 0, .available = false };
                if (!entry.available) {
                    if (old.len != 0) entry.baseline = median(old);
                    if (new.len != 0) entry.candidate = median(new);
                }
                try rows.append(a, .{ .entry = entry, .event = @tagName(event), .baseline_frames = old.len, .candidate_frames = new.len });
            }
        }
    }
    std.mem.sort(ScopeDiff, rows.items, {}, struct {
        fn less(_: void, l: ScopeDiff, r: ScopeDiff) bool {
            if (l.entry.impact != r.entry.impact) return l.entry.impact > r.entry.impact;
            if (!std.mem.eql(u8, l.entry.name, r.entry.name)) return std.mem.lessThan(u8, l.entry.name, r.entry.name);
            return std.mem.lessThan(u8, l.event, r.event);
        }
    }.less);
    return rows.items;
}

fn addZoneTotals(map: *std.StringHashMap(u128), profile: *const Profile) !void {
    for (profile.frames) |frame| for (frame.events) |event| {
        if (event.kind != .zone) continue;
        const name = profile.names[event.name];
        const old = map.get(name) orelse 0;
        try map.put(name, old + (event.end_ns - event.start_ns));
    };
}

/// Per-counter sums, each hardware event over the frames that counted it. With `legacy_cpu`, a version 3 or 4 profile's
/// `cpu_ns` includes its present wait (the version 2 meaning).
fn sumCounters(profile: *const Profile, legacy_cpu: bool) [counter_names.len]u128 {
    var totals: [counter_names.len]u128 = @splat(0);
    for (profile.frames) |*frame| {
        for (frame.counters, 0..) |value, i| {
            if (counterApplies(frame, i)) totals[i] += value;
        }
        if (legacy_cpu and profile.version >= 3) totals[counterIndex("cpu_ns")] += frame.counters[counterIndex("present_wait_ns")];
    }
    return totals;
}

const NamedSample = struct { name: []const u8, frame: usize, value: f64, allocs: u64 = 0, frees: u64 = 0 };

fn namedSamples(a: std.mem.Allocator, profile: *const Profile, frame_positions: []const usize, kind: EventKind) ![]NamedSample {
    var samples: std.ArrayList(NamedSample) = .empty;
    for (frame_positions, 0..) |frame_pos, selected_pos| {
        var latest = std.StringHashMap(Event).init(a);
        defer latest.deinit();
        for (profile.frames[frame_pos].events) |event| {
            if (event.kind != kind) continue;
            const name = profile.names[event.name];
            if (latest.getPtr(name)) |old| {
                if (event.start_ns >= old.start_ns) old.* = event;
            } else {
                try latest.put(name, event);
            }
        }
        var it = latest.iterator();
        while (it.next()) |entry| try samples.append(a, .{
            .name = entry.key_ptr.*,
            .frame = selected_pos,
            .value = entry.value_ptr.value,
            .allocs = entry.value_ptr.allocs,
            .frees = entry.value_ptr.frees,
        });
    }
    std.mem.sort(NamedSample, samples.items, {}, namedSampleLess);
    return samples.toOwnedSlice(a);
}

fn namedSampleLess(_: void, left: NamedSample, right: NamedSample) bool {
    const name_order = std.mem.order(u8, left.name, right.name);
    if (name_order != .eq) return name_order == .lt;
    return left.frame < right.frame;
}

fn namedMeans(a: std.mem.Allocator, profile: *const Profile, kind: EventKind) !std.StringHashMap(f64) {
    const positions = try a.alloc(usize, profile.frames.len);
    for (positions, 0..) |*position, i| position.* = i;
    const samples = try namedSamples(a, profile, positions, kind);
    var means = std.StringHashMap(f64).init(a);
    errdefer means.deinit();
    var i: usize = 0;
    while (i < samples.len) {
        const name = samples[i].name;
        var sum: f128 = 0;
        var count: usize = 0;
        while (i < samples.len and std.mem.eql(u8, samples[i].name, name)) : (i += 1) {
            sum += @as(f128, samples[i].value);
            count += 1;
        }
        const mean = sum / @as(f128, @floatFromInt(count));
        try means.put(name, finiteF64(mean) orelse return error.UnrepresentableSampleMean);
    }
    return means;
}

fn namedDiffs(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile, kind: EventKind) ![]DiffEntry {
    var old = try namedMeans(a, baseline, kind);
    defer old.deinit();
    var new = try namedMeans(a, candidate, kind);
    defer new.deinit();
    var rows: std.ArrayList(DiffEntry) = .empty;
    var it = old.iterator();
    while (it.next()) |entry| try rows.append(a, makeDiff(entry.key_ptr.*, entry.value_ptr.*, new.get(entry.key_ptr.*) orelse 0));
    it = new.iterator();
    while (it.next()) |entry| {
        if (old.contains(entry.key_ptr.*)) continue;
        try rows.append(a, makeDiff(entry.key_ptr.*, 0, entry.value_ptr.*));
    }
    std.mem.sort(DiffEntry, rows.items, {}, diffImpactLess);
    return rows.toOwnedSlice(a);
}

/// Frames of `profile` that carry a real value for counter `i`.
fn countFrames(profile: *const Profile, i: usize) usize {
    var n: usize = 0;
    for (profile.frames) |*frame| n += @intFromBool(counterApplies(frame, i));
    return n;
}

fn perFrame(total: u128, frame_count: usize) f64 {
    if (frame_count == 0) return 0;
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(frame_count));
}

fn finiteF64(value: f128) ?f64 {
    const limit: f128 = std.math.floatMax(f64);
    if (!std.math.isFinite(value) or value > limit or value < -limit) return null;
    const narrowed: f64 = @floatCast(value);
    return if (std.math.isFinite(narrowed)) narrowed else null;
}

fn makeDiff(name: []const u8, old: f64, new: f64) DiffEntry {
    const old_wide: f128 = old;
    const delta_wide: f128 = @as(f128, new) - old_wide;
    const percent_wide: ?f128 = if (old == 0) null else delta_wide / old_wide * 100.0;
    return .{
        .name = name,
        .baseline = old,
        .candidate = new,
        .delta = finiteF64(delta_wide),
        .percent = if (percent_wide) |percent| finiteF64(percent) else null,
        .impact = @abs(delta_wide),
    };
}

fn diffImpactLess(_: void, left: DiffEntry, right: DiffEntry) bool {
    if (left.impact != right.impact) return left.impact > right.impact;
    if (left.tie != right.tie) return left.tie > right.tie;
    return std.mem.lessThan(u8, left.name, right.name);
}

pub fn writeDiff(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile, w: *std.Io.Writer) !void {
    const report = try compare(a, baseline, candidate);
    try w.writeAll("{\"ok\":true,\"command\":\"diff\",\"normalization\":\"per_frame_mean\",\"baseline_frames\":");
    try w.print("{d},\"candidate_frames\":{d},\"baseline_version\":{d},\"candidate_version\":{d}", .{ baseline.frames.len, candidate.frames.len, baseline.version, candidate.version });
    if (report.cpu_normalised) try w.writeAll(",\"note\":\"one capture is version 2: cpu_ns is compared as the callback span (cpu_ns + present_wait_ns, the version 2 meaning)\"");
    try w.writeAll(",\"zones\":");
    try writeDiffEntries(report.zones, w);
    try w.writeAll(",\"counters\":");
    try writeDiffEntries(report.counters, w);
    try w.writeAll(",\"plots\":");
    try writeDiffEntries(report.plots, w);
    try w.writeAll(",\"live_bytes\":");
    try writeDiffEntries(report.live_bytes, w);
    try w.writeAll(",\"tag_allocs\":");
    try writeDiffEntries(report.tag_allocs, w);
    try w.writeAll(",\"scope_hw\":[");
    for (report.scope_hw, 0..) |row, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, row.entry.name);
        try w.print(",\"event\":\"{s}\",\"baseline\":", .{row.event});
        try writeOptional(w, row.entry.baseline);
        try w.writeAll(",\"candidate\":");
        try writeOptional(w, row.entry.candidate);
        try w.writeAll(",\"delta\":");
        try writeOptional(w, row.entry.delta);
        try w.writeAll(",\"percent\":");
        try writeOptional(w, row.entry.percent);
        try w.print(",\"baseline_frames\":{d},\"candidate_frames\":{d}", .{ row.baseline_frames, row.candidate_frames });
        if (!row.entry.available) try w.writeAll(",\"available\":false");
        try w.writeByte('}');
    }
    try w.writeAll("]}\n");
}

fn writeDiffEntries(rows: []const DiffEntry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (rows, 0..) |row, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, row.name);
        if (row.has_p50) {
            try w.writeAll(",\"baseline_p50\":");
            try writeOptional(w, row.p50_baseline);
            try w.writeAll(",\"candidate_p50\":");
            try writeOptional(w, row.p50_candidate);
            try w.writeAll(",\"delta_p50\":");
            try writeOptional(w, row.p50_delta);
            try w.writeAll(",\"percent_p50\":");
            try writeOptional(w, row.p50_percent);
        }
        try w.writeAll(",\"baseline\":");
        try writeOptional(w, row.baseline);
        try w.writeAll(",\"candidate\":");
        try writeOptional(w, row.candidate);
        try w.writeAll(",\"delta\":");
        if (row.delta) |delta| try w.print("{d}", .{delta}) else try w.writeAll("null");
        try w.writeAll(",\"percent\":");
        if (row.percent) |percent| try w.print("{d}", .{percent}) else try w.writeAll("null");
        if (!row.available) try w.writeAll(",\"available\":false");
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeOptional(w: *std.Io.Writer, value: ?f64) std.Io.Writer.Error!void {
    if (value) |v| try w.print("{d}", .{v}) else try w.writeAll("null");
}

const Occurrence = struct { name: u16, frame: usize, total: u128, self: u128, work: u128 };
const ZoneSample = struct { total: u128, self: u128 };
const ZoneStat = struct { name: u16, total: u128 = 0, self: u128 = 0, work: u128 = 0, sample_start: usize = 0, sample_len: usize = 0 };

/// Writes inclusive/exclusive zone distributions, worst frames, allocation totals, and every counter.
pub fn writeSummary(a: std.mem.Allocator, profile: *const Profile, range: ?FrameRange, w: *std.Io.Writer) !void {
    if (range) |r| try checkRange(profile, r);
    var selected: std.ArrayList(usize) = .empty;
    for (profile.frames, 0..) |frame, i| {
        if (range) |r| if (frame.index < r.first or frame.index > r.last) continue;
        try selected.append(a, i);
    }

    const frame_offsets = try a.alloc(usize, profile.frames.len + 1);
    frame_offsets[0] = 0;
    for (profile.frames, 0..) |frame, i| frame_offsets[i + 1] = frame_offsets[i] + frame.events.len;
    const all_events = try a.alloc(Event, frame_offsets[profile.frames.len]);
    for (profile.frames, 0..) |frame, i| {
        @memcpy(all_events[frame_offsets[i]..frame_offsets[i + 1]], frame.events);
    }
    const self_ns = try zoneSelfTimes(a, all_events);

    var wait_name: ?u16 = null;
    for (profile.names, 0..) |name, id| {
        if (std.mem.eql(u8, name, present_wait_zone)) wait_name = @intCast(id);
    }
    const waited_ns = try a.alloc(u64, all_events.len);
    if (wait_name) |id| {
        const order = try a.alloc(usize, all_events.len);
        zoneWaitedInto(all_events, id, waited_ns, order);
    } else @memset(waited_ns, 0);
    var occurrences: std.ArrayList(Occurrence) = .empty;
    for (selected.items, 0..) |frame_pos, selected_pos| {
        const frame = profile.frames[frame_pos];
        for (frame.events, 0..) |event, event_pos| {
            if (event.kind != .zone) continue;
            const total = event.end_ns - event.start_ns;
            // Work is inclusive time minus the present waits inside the zone; the wait zone itself is not work.
            const waited = waited_ns[frame_offsets[frame_pos] + event_pos];
            try occurrences.append(a, .{
                .name = event.name,
                .frame = selected_pos,
                .total = total,
                .self = self_ns[frame_offsets[frame_pos] + event_pos],
                .work = if (wait_name != null and event.name == wait_name.?) 0 else total -| waited,
            });
        }
    }
    std.mem.sort(Occurrence, occurrences.items, {}, occurrenceLess);
    var samples: std.ArrayList(ZoneSample) = .empty;
    var zones: std.ArrayList(ZoneStat) = .empty;
    var i: usize = 0;
    while (i < occurrences.items.len) {
        const name = occurrences.items[i].name;
        var stat: ZoneStat = .{ .name = name, .sample_start = samples.items.len };
        while (i < occurrences.items.len and occurrences.items[i].name == name) {
            const frame = occurrences.items[i].frame;
            var total: u128 = 0;
            var self: u128 = 0;
            while (i < occurrences.items.len and occurrences.items[i].name == name and occurrences.items[i].frame == frame) : (i += 1) {
                total += occurrences.items[i].total;
                self += occurrences.items[i].self;
                stat.work += occurrences.items[i].work;
            }
            stat.total += total;
            stat.self += self;
            try samples.append(a, .{ .total = total, .self = self });
            stat.sample_len += 1;
        }
        try zones.append(a, stat);
    }

    const zones_by_total = try a.dupe(ZoneStat, zones.items);
    const zones_by_self = try a.dupe(ZoneStat, zones.items);
    std.mem.sort(ZoneStat, zones_by_total, {}, zoneTotalLess);
    std.mem.sort(ZoneStat, zones_by_self, {}, zoneSelfLess);
    waitLast(profile, zones_by_total);
    waitLast(profile, zones_by_self);

    try w.writeAll("{\"ok\":true,\"command\":\"summary\",\"frame_count\":");
    try w.print("{d},\"version\":{d},\"truncated\":{},\"frame_range\":", .{ selected.items.len, profile.version, profile.truncated });
    if (range) |r| try w.print("{{\"first\":{d},\"last\":{d}}}", .{ r.first, r.last }) else try w.writeAll("null");
    try w.writeAll(",\"capture_range\":");
    if (captureRange(profile)) |held| try w.print("{{\"first\":{d},\"last\":{d}}}", .{ held.first, held.last }) else try w.writeAll("null");
    try w.writeAll(",\"zones_by_total\":");
    try writeZoneRows(a, profile, samples.items, zones_by_total, selected.items.len, w);
    try w.writeAll(",\"zones_by_self\":");
    try writeZoneRows(a, profile, samples.items, zones_by_self, selected.items.len, w);

    var spikes = try a.dupe(usize, selected.items);
    std.mem.sort(usize, spikes, profile, spikeLess);
    try w.writeAll(",\"spikes\":[");
    for (spikes[0..@min(spikes.len, 10)], 0..) |frame_pos, spike_index| {
        if (spike_index != 0) try w.writeByte(',');
        const frame = profile.frames[frame_pos];
        try w.print("{{\"frame\":{d},\"frame_ns\":{d}}}", .{ frame.index, frame.counters[counterIndex("frame_ns")] });
    }

    const totals = sumSelectedCounters(profile, selected.items);
    try w.print("],\"allocations\":{{\"allocs\":{d},\"alloc_bytes\":{d},\"frees\":{d},\"free_bytes\":{d},\"alloc_violation\":{d}}},\"counters\":[", .{
        totals[counterIndex("allocs")],     totals[counterIndex("alloc_bytes")],     totals[counterIndex("frees")],
        totals[counterIndex("free_bytes")], totals[counterIndex("alloc_violation")],
    });
    var first_counter = true;
    for (counter_names, 0..) |name, counter_index| {
        if (counter_index == hw_flags_index) continue;
        var maximum: u64 = 0;
        var last: u64 = 0;
        var counted: usize = 0;
        var values: std.ArrayList(u64) = .empty;
        for (selected.items) |frame_pos| {
            const frame = &profile.frames[frame_pos];
            if (!counterApplies(frame, counter_index)) continue;
            const value = frame.counters[counter_index];
            maximum = @max(maximum, value);
            last = value;
            counted += 1;
            try values.append(a, value);
        }
        std.mem.sort(u64, values.items, {}, std.sort.asc(u64));
        if (!first_counter) try w.writeByte(',');
        first_counter = false;
        try w.writeAll("{\"name\":");
        try writeJsonString(w, name);
        // A hardware event no selected frame counted has no value at all: null, never zero.
        if (counted == 0 and counter_index >= base_counter_count) {
            try w.writeAll(",\"sum\":null,\"max\":null,\"last\":null,\"avg\":null,\"p50\":null");
        } else {
            try w.print(",\"sum\":{d},\"max\":{d},\"last\":{d},\"avg\":", .{ totals[counter_index], maximum, last });
            if (counted == 0) try w.writeAll("null") else try w.print("{d}", .{perFrame(totals[counter_index], counted)});
            try w.writeAll(",\"p50\":");
            if (counted == 0) try w.writeAll("null") else try w.print("{d}", .{median(values.items)});
        }
        if (counter_index >= base_counter_count) try w.print(",\"frames\":{d}", .{counted});
        try w.writeByte('}');
    }
    const plots = try namedSamples(a, profile, selected.items, .plot);
    const live_bytes = try namedSamples(a, profile, selected.items, .live_bytes);
    try w.writeAll("],\"plots\":");
    try writeNamedSeries(a, plots, "name", w);
    try w.writeAll(",\"live_bytes\":");
    try writeNamedSeries(a, live_bytes, "tag", w);
    try w.writeAll(",\"tag_allocs\":");
    const tag_samples: []const NamedSample = if (profile.version >= tag_counts_version) live_bytes else &.{};
    try writeTagSummary(a, tag_samples, w);
    try w.writeAll(",\"scope_hw\":");
    try writeScopeSummary(a, profile, selected.items, w);
    try w.writeAll("}\n");
}

/// Per allocation tag, the distribution of the frame's allocation and free counts over the selected frames that sampled the
/// tag: `[{"tag","sample_count","allocs":{"sum","p50","p95","max"},"frees":{...}}]`. Empty for a file before version 6.
fn writeTagSummary(a: std.mem.Allocator, samples: []const NamedSample, w: *std.Io.Writer) !void {
    try w.writeByte('[');
    var i: usize = 0;
    var first = true;
    while (i < samples.len) {
        const start = i;
        while (i < samples.len and std.mem.eql(u8, samples[i].name, samples[start].name)) i += 1;
        const group = samples[start..i];
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"tag\":");
        try writeJsonString(w, group[0].name);
        try w.print(",\"sample_count\":{d}", .{group.len});
        const values = try a.alloc(u64, group.len);
        for ([_][]const u8{ "allocs", "frees" }) |kind| {
            var sum: u128 = 0;
            for (group, values) |sample, *value| {
                value.* = if (kind[0] == 'a') sample.allocs else sample.frees;
                sum += value.*;
            }
            std.mem.sort(u64, values, {}, std.sort.asc(u64));
            try w.print(",\"{s}\":{{\"sum\":{d},\"p50\":{d},\"p95\":{d},\"max\":{d}}}", .{ kind, sum, median(values), values[percentileRank(values.len, 95)], values[values.len - 1] });
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// Per stage and event, the distribution over the selected frames that counted it: `[{"name","events":{"instructions":
/// {"frames","p50","p95","max"}, ...}}]`. Stages and events nothing counted are left out (all of them for a file before version 5).
fn writeScopeSummary(a: std.mem.Allocator, profile: *const Profile, selected: []const usize, w: *std.Io.Writer) !void {
    try w.writeByte('[');
    var first_scope = true;
    for (profile.scope_names, 0..) |name, scope| {
        var wrote_name = false;
        for (std.enums.values(hwc.Event)) |event| {
            const values = try stageValues(a, profile, selected, scope, @intFromEnum(event));
            if (values.len == 0) continue;
            if (!wrote_name) {
                if (!first_scope) try w.writeByte(',');
                first_scope = false;
                wrote_name = true;
                try w.writeAll("{\"name\":");
                try writeJsonString(w, name);
                try w.writeAll(",\"events\":{");
            } else try w.writeByte(',');
            try w.print("\"{s}\":{{\"frames\":{d},\"p50\":{d},\"p95\":{d},\"max\":{d}}}", .{ @tagName(event), values.len, median(values), values[percentileRank(values.len, 95)], values[values.len - 1] });
        }
        if (wrote_name) try w.writeAll("}}");
    }
    try w.writeByte(']');
}

/// Moves the present wait zone behind every cost zone, keeping the rest in order.
fn waitLast(profile: *const Profile, zones: []ZoneStat) void {
    for (zones, 0..) |zone, i| {
        if (!std.mem.eql(u8, profile.names[zone.name], present_wait_zone)) continue;
        std.mem.rotate(ZoneStat, zones[i..], 1);
        return;
    }
}

fn occurrenceLess(_: void, left: Occurrence, right: Occurrence) bool {
    if (left.name != right.name) return left.name < right.name;
    return left.frame < right.frame;
}

/// By work (inclusive time without the present waits inside the zone), so a zone that only blocks does not rank high.
fn zoneTotalLess(_: void, left: ZoneStat, right: ZoneStat) bool {
    if (left.work != right.work) return left.work > right.work;
    if (left.total != right.total) return left.total > right.total;
    if (left.self != right.self) return left.self > right.self;
    return left.name < right.name;
}

fn zoneSelfLess(_: void, left: ZoneStat, right: ZoneStat) bool {
    if (left.self != right.self) return left.self > right.self;
    if (left.total != right.total) return left.total > right.total;
    return left.name < right.name;
}

fn writeZoneRows(a: std.mem.Allocator, profile: *const Profile, samples: []const ZoneSample, zones: []const ZoneStat, frame_count: usize, w: *std.Io.Writer) !void {
    try w.writeByte('[');
    for (zones[0..@min(zones.len, 20)], 0..) |zone, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, profile.names[zone.name]);
        if (std.mem.eql(u8, profile.names[zone.name], present_wait_zone)) try w.writeAll(",\"wait\":true");
        try w.print(",\"inclusive_total_ns\":{d},\"work_total_ns\":{d},\"self_total_ns\":{d},\"inclusive_p50_ns\":{d},\"inclusive_p95_ns\":{d},\"inclusive_max_ns\":{d},\"self_p50_ns\":{d},\"self_p95_ns\":{d},\"self_max_ns\":{d}}}", .{
            zone.total,
            zone.work,
            zone.self,
            try percentile(a, samples, zone, frame_count, .total, 50),
            try percentile(a, samples, zone, frame_count, .total, 95),
            try percentile(a, samples, zone, frame_count, .total, 100),
            try percentile(a, samples, zone, frame_count, .self, 50),
            try percentile(a, samples, zone, frame_count, .self, 95),
            try percentile(a, samples, zone, frame_count, .self, 100),
        });
    }
    try w.writeByte(']');
}

fn writeNamedSeries(a: std.mem.Allocator, samples: []const NamedSample, key: []const u8, w: *std.Io.Writer) !void {
    try w.writeByte('[');
    var i: usize = 0;
    var first = true;
    while (i < samples.len) {
        const name = samples[i].name;
        const start = i;
        var sum: f128 = 0;
        while (i < samples.len and std.mem.eql(u8, samples[i].name, name)) : (i += 1) sum += @as(f128, samples[i].value);
        const values = try a.alloc(f64, i - start);
        for (values, samples[start..i]) |*value, sample| value.* = sample.value;
        std.mem.sort(f64, values, {}, std.sort.asc(f64));
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeByte('{');
        try writeJsonString(w, key);
        try w.writeByte(':');
        try writeJsonString(w, name);
        try w.print(",\"sample_count\":{d},\"avg\":", .{values.len});
        if (finiteF64(sum / @as(f128, @floatFromInt(values.len)))) |average| try w.print("{d}", .{average}) else try w.writeAll("null");
        try w.print(",\"p50\":{d},\"p95\":{d},\"max\":{d},\"last\":{d}}}", .{
            values[percentileRank(values.len, 50)],
            values[percentileRank(values.len, 95)],
            values[values.len - 1],
            samples[i - 1].value,
        });
    }
    try w.writeByte(']');
}

fn percentileRank(count: usize, percentile_: u8) usize {
    return @intCast((@as(u128, count) * percentile_ + 99) / 100 - 1);
}

fn percentile(a: std.mem.Allocator, samples: []const ZoneSample, zone: ZoneStat, frame_count: usize, field: enum { total, self }, percentile_: u8) !u128 {
    if (zone.sample_len == 0) return 0;
    const values = try a.alloc(u128, zone.sample_len);
    for (values, samples[zone.sample_start .. zone.sample_start + zone.sample_len]) |*out, sample| out.* = if (field == .total) sample.total else sample.self;
    std.mem.sort(u128, values, {}, std.sort.asc(u128));
    const rank: usize = @intCast((@as(u128, frame_count) * percentile_ + 99) / 100 - 1);
    const missing = frame_count - zone.sample_len;
    if (rank < missing) return 0;
    return values[rank - missing];
}

const ZoneOrderContext = struct {
    events: []const Event,

    fn less(ctx: ZoneOrderContext, left: usize, right: usize) bool {
        const a = ctx.events[left];
        const b = ctx.events[right];
        if (a.thread != b.thread) return a.thread < b.thread;
        if (a.start_ns != b.start_ns) return a.start_ns < b.start_ns;
        if (a.end_ns != b.end_ns) return a.end_ns > b.end_ns;
        return a.depth < b.depth;
    }
};

/// Computes a zone's exclusive duration by removing each contained direct child on the same thread.
fn zoneSelfTimes(a: std.mem.Allocator, events: []const Event) ![]u64 {
    const self_ns = try a.alloc(u64, events.len);
    errdefer a.free(self_ns);
    const order = try a.alloc(usize, events.len);
    defer a.free(order);
    zoneSelfTimesInto(events, self_ns, order);
    return self_ns;
}

/// Allocation-free version for a caller with bounded frame storage.
pub fn zoneSelfTimesInto(events: []const Event, self_ns: []u64, order: []usize) void {
    @memset(self_ns[0..events.len], 0);
    var len: usize = 0;
    for (events, 0..) |event, i| if (event.kind == .zone) {
        order[len] = i;
        len += 1;
        self_ns[i] = event.end_ns - event.start_ns;
    };
    std.mem.sort(usize, order[0..len], ZoneOrderContext{ .events = events }, ZoneOrderContext.less);
    var active: [256]?usize = @splat(null);
    var thread: ?u8 = null;
    for (order[0..len]) |event_pos| {
        const event = events[event_pos];
        if (thread == null or thread.? != event.thread) {
            @memset(active[0..], null);
            thread = event.thread;
        }
        const depth: usize = event.depth;
        @memset(active[depth..], null);
        if (depth > 0) {
            if (active[depth - 1]) |parent_pos| {
                const parent = events[parent_pos];
                if (parent.start_ns <= event.start_ns and parent.end_ns >= event.end_ns) {
                    const duration = event.end_ns - event.start_ns;
                    self_ns[parent_pos] = self_ns[parent_pos] -| duration;
                } else {
                    @memset(active[0..depth], null);
                }
            }
        }
        active[depth] = event_pos;
    }
}

/// For each zone, the time of the `wait_name` zones (leaves) it contains on its thread, found in one depth-stack pass.
/// Allocation-free: `waited` and `order` hold at least `events.len` entries.
pub fn zoneWaitedInto(events: []const Event, wait_name: u16, waited: []u64, order: []usize) void {
    @memset(waited[0..events.len], 0);
    var len: usize = 0;
    for (events, 0..) |event, i| if (event.kind == .zone) {
        order[len] = i;
        len += 1;
    };
    std.mem.sort(usize, order[0..len], ZoneOrderContext{ .events = events }, ZoneOrderContext.less);
    var active: [256]?usize = @splat(null);
    var thread: ?u8 = null;
    for (order[0..len]) |event_pos| {
        const event = events[event_pos];
        if (thread == null or thread.? != event.thread) {
            @memset(active[0..], null);
            thread = event.thread;
        }
        const depth: usize = event.depth;
        @memset(active[depth..], null);
        if (event.name == wait_name) {
            for (active[0..depth]) |maybe| {
                const ancestor_pos = maybe orelse continue;
                const ancestor = events[ancestor_pos];
                if (ancestor.start_ns <= event.start_ns and ancestor.end_ns >= event.end_ns) waited[ancestor_pos] += event.end_ns - event.start_ns;
            }
        }
        active[depth] = event_pos;
    }
}

fn spikeLess(profile: *const Profile, left: usize, right: usize) bool {
    const left_value = profile.frames[left].counters[counterIndex("frame_ns")];
    const right_value = profile.frames[right].counters[counterIndex("frame_ns")];
    if (left_value != right_value) return left_value > right_value;
    return profile.frames[left].index < profile.frames[right].index;
}

fn sumSelectedCounters(profile: *const Profile, selected: []const usize) [counter_names.len]u128 {
    var totals: [counter_names.len]u128 = @splat(0);
    for (selected) |frame_pos| {
        const frame = &profile.frames[frame_pos];
        for (frame.counters, 0..) |value, counter_index| {
            if (counterApplies(frame, counter_index)) totals[counter_index] += value;
        }
    }
    return totals;
}

test "chrome export round trips capture frames and emits trace event types" {
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{ "frame", "work", "tick", "heap" };
    var counters: [counter_names.len]u64 = @splat(0);
    counters[0] = 20_000;
    counters[1] = 17_000;
    counters[30] = 1;
    counters[31] = 64;
    const events = [_]Event{
        .{ .start_ns = 1_000, .end_ns = 11_000, .name = 0, .depth = 0 },
        .{ .start_ns = 2_000, .end_ns = 5_000, .name = 1, .depth = 1 },
        .{ .start_ns = 3_000, .name = 2, .kind = .mark },
        .{ .start_ns = 4_000, .name = 2, .kind = .plot, .value = 7.5 },
        .{ .start_ns = 5_000, .name = 3, .kind = .live_bytes, .value = 64 },
    };
    const frame: Frame = .{ .index = 1, .start_ns = 1_000, .counters = counters, .events = &events };

    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &threads, &names, 1);
    try writeFrame(&encoded.writer, frame);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const profile = try decode(arena.allocator(), encoded.written());
    try std.testing.expectEqual(@as(usize, 1), profile.frames.len);
    try std.testing.expectEqual(@as(usize, 5), profile.frames[0].events.len);

    var trace: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer trace.deinit();
    try writeChromeTrace(&profile, &trace.writer);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), trace.written(), .{});
    const list = parsed.object.get("traceEvents").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), list.len);
    try std.testing.expectEqualStrings("X", list[3].object.get("ph").?.string);
    try std.testing.expectEqualStrings("i", list[5].object.get("ph").?.string);
    try std.testing.expectEqualStrings("C", list[6].object.get("ph").?.string);
    try std.testing.expectEqualStrings("C", list[7].object.get("ph").?.string);
    try std.testing.expectEqual(@as(i64, 1_000), list[1].object.get("args").?.object.get("origin_ns").?.integer);
}

test "profile decoding rejects truncation before allocating frame contents" {
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"work"};
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &threads, &names, 1);
    const counters: [counter_names.len]u64 = @splat(0);
    try writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 0, .counters = counters, .events = &.{} });
    try std.testing.expectError(error.CorruptData, decode(std.testing.allocator, encoded.written()[0 .. encoded.written().len - 1]));
}

test "summary reports exclusive child time and allocation counters" {
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{ "root", "child", "health", "heap" };
    const first_counters: [counter_names.len]u64 = @splat(0);
    var second_counters: [counter_names.len]u64 = @splat(0);
    second_counters[0] = 10_000;
    second_counters[30] = 2;
    second_counters[31] = 96;
    const first_events = [_]Event{
        .{ .start_ns = 2_000, .end_ns = 5_000, .name = 1, .depth = 1 },
    };
    const second_events = [_]Event{
        .{ .start_ns = 1_000, .end_ns = 11_000, .name = 0, .depth = 0 },
        .{ .start_ns = 7_000, .name = 2, .kind = .plot, .value = 3 },
        .{ .start_ns = 8_000, .name = 2, .kind = .plot, .value = 4 },
        .{ .start_ns = 8_500, .name = 3, .kind = .live_bytes, .value = 100 },
        .{ .start_ns = 8_600, .name = 3, .kind = .live_bytes, .value = 120 },
    };
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &threads, &names, 2);
    try writeFrame(&encoded.writer, .{ .index = 1, .start_ns = 1_000, .counters = first_counters, .events = &first_events });
    try writeFrame(&encoded.writer, .{ .index = 2, .start_ns = 5_000, .counters = second_counters, .events = &second_events });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const profile = try decode(arena.allocator(), encoded.written());
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeSummary(arena.allocator(), &profile, .{ .first = 2, .last = 2 }, &output.writer);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), output.written(), .{});
    try std.testing.expectEqualStrings("summary", json.object.get("command").?.string);
    const zones = json.object.get("zones_by_total").?.array.items;
    try std.testing.expectEqualStrings("root", zones[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 10_000), jsonNumber(zones[0].object.get("inclusive_total_ns").?));
    try std.testing.expectEqual(@as(f64, 7_000), jsonNumber(zones[0].object.get("self_total_ns").?));
    const allocations = json.object.get("allocations").?.object;
    try std.testing.expectEqual(@as(f64, 2), jsonNumber(allocations.get("allocs").?));
    const plots = json.object.get("plots").?.array.items;
    try std.testing.expectEqualStrings("health", plots[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 4), jsonNumber(plots[0].object.get("last").?));
    const live_bytes = json.object.get("live_bytes").?.array.items;
    try std.testing.expectEqualStrings("heap", live_bytes[0].object.get("tag").?.string);
    try std.testing.expectEqual(@as(f64, 120), jsonNumber(live_bytes[0].object.get("last").?));
}

test "diff computes signed deltas and percentages from matching names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const base = try testProfile(arena.allocator(), 100, 10, 1);
    const candidate = try testProfile(arena.allocator(), 130, 15, 2);
    const report = try compare(arena.allocator(), &base, &candidate);
    try std.testing.expectEqual(@as(usize, 1), report.zones.len);
    try std.testing.expectEqual(@as(f64, 30), report.zones[0].delta.?);
    try std.testing.expectEqual(@as(f64, 30), report.zones[0].percent.?);
    const uploads = for (report.counters) |counter| {
        if (std.mem.eql(u8, counter.name, "uploads")) break counter;
    } else return error.MissingUploads;
    try std.testing.expectEqual(@as(f64, 5), uploads.delta.?);
    try std.testing.expectEqual(@as(f64, 50), uploads.percent.?);
    try std.testing.expectEqual(@as(f64, 30), report.plots[0].delta.?);
    try std.testing.expectEqual(@as(f64, 30), report.plots[0].percent.?);
    try std.testing.expectEqual(@as(f64, 50), report.live_bytes[0].delta.?);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeDiff(arena.allocator(), &base, &candidate, &output.writer);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), output.written(), .{});
    try std.testing.expectEqualStrings("per_frame_mean", json.object.get("normalization").?.string);
    const zones = json.object.get("zones").?.array.items;
    try std.testing.expectEqual(@as(f64, 30), jsonNumber(zones[0].object.get("delta").?));
    const counters = json.object.get("counters").?.array.items;
    const json_uploads = for (counters) |counter| {
        if (std.mem.eql(u8, counter.object.get("name").?.string, "uploads")) break counter;
    } else return error.MissingUploads;
    try std.testing.expectEqual(@as(f64, 50), jsonNumber(json_uploads.object.get("percent").?));
    const plots = json.object.get("plots").?.array.items;
    try std.testing.expectEqualStrings("fps", plots[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 30), jsonNumber(plots[0].object.get("delta").?));
    const live_bytes = json.object.get("live_bytes").?.array.items;
    try std.testing.expectEqualStrings("heap", live_bytes[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 50), jsonNumber(live_bytes[0].object.get("delta").?));
}

test "finite extreme plot samples never make summary or diff JSON invalid" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"magnitude"};
    const counters: [counter_names.len]u64 = @splat(0);
    const max_value = std.math.floatMax(f64);
    const high_events = [_]Event{.{ .start_ns = 1, .name = 0, .kind = .plot, .value = max_value }};
    const low_events = [_]Event{.{ .start_ns = 1, .name = 0, .kind = .plot, .value = -max_value }};
    const high_frames = [_]Frame{
        .{ .index = 0, .start_ns = 0, .counters = counters, .events = &high_events },
        .{ .index = 1, .start_ns = 2, .counters = counters, .events = &high_events },
    };
    const low_frames = [_]Frame{
        .{ .index = 0, .start_ns = 0, .counters = counters, .events = &low_events },
        .{ .index = 1, .start_ns = 2, .counters = counters, .events = &low_events },
    };
    const high: Profile = .{ .threads = &threads, .names = &names, .frames = @constCast(&high_frames) };
    const low: Profile = .{ .threads = &threads, .names = &names, .frames = @constCast(&low_frames) };
    var summary_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer summary_output.deinit();
    try writeSummary(arena.allocator(), &high, null, &summary_output.writer);
    const summary = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), summary_output.written(), .{});
    const plot = summary.object.get("plots").?.array.items[0].object;
    try std.testing.expectEqual(max_value, jsonNumber(plot.get("avg").?));

    var diff_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diff_output.deinit();
    try writeDiff(arena.allocator(), &high, &low, &diff_output.writer);
    const diff = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), diff_output.written(), .{});
    const plot_diff = diff.object.get("plots").?.array.items[0].object;
    try std.testing.expect(plot_diff.get("delta").? == .null);
    try std.testing.expectEqual(@as(f64, -200), jsonNumber(plot_diff.get("percent").?));

    const tiny_events = [_]Event{.{ .start_ns = 1, .name = 0, .kind = .plot, .value = std.math.floatTrueMin(f64) }};
    const tiny_frames = [_]Frame{.{ .index = 0, .start_ns = 0, .counters = counters, .events = &tiny_events }};
    const tiny: Profile = .{ .threads = &threads, .names = &names, .frames = @constCast(&tiny_frames) };
    var percent_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer percent_output.deinit();
    try writeDiff(arena.allocator(), &tiny, &high, &percent_output.writer);
    const percent_json = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), percent_output.written(), .{});
    const percent_diff = percent_json.object.get("plots").?.array.items[0].object;
    try std.testing.expect(percent_diff.get("percent").? == .null);
}

fn jsonNumber(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |number| std.fmt.parseFloat(f64, number) catch unreachable,
        else => unreachable,
    };
}

fn testProfile(allocator: std.mem.Allocator, duration: u64, uploads: u64, frame_count: usize) !Profile {
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{ "work", "fps", "heap" };
    var counters: [counter_names.len]u64 = @splat(0);
    counters[15] = uploads;
    const events = [_]Event{
        .{ .start_ns = 1_000, .end_ns = 1_000 + duration, .name = 0 },
        .{ .start_ns = 2_000, .name = 1, .kind = .plot, .value = @floatFromInt(duration) },
        .{ .start_ns = 3_000, .name = 2, .kind = .live_bytes, .value = @floatFromInt(uploads * 10) },
    };
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &threads, &names, frame_count);
    for (0..frame_count) |index| try writeFrame(&encoded.writer, .{
        .index = index,
        .start_ns = 1_000 + index * 1_000,
        .counters = counters,
        .events = &events,
    });
    return decode(allocator, encoded.written());
}

test "the capture format is version 6 and still reads versions 2 to 5" {
    var header: [fixed_header_len]u8 = @splat(0);
    @memcpy(header[0..4], magic);
    header[4] = 1;
    try std.testing.expectError(error.VersionMismatch, decode(std.testing.allocator, &header));
    header[4] = current_version + 1;
    try std.testing.expectEqual(@as(u8, 7), header[4]);
    try std.testing.expectError(error.VersionMismatch, decode(std.testing.allocator, &header));

    // A version 2 file: no tables, one frame of 41 counters (each its index + 1) and no events.
    var v2: [fixed_header_len + 2 + v2_counter_count + 1]u8 = @splat(0);
    @memcpy(v2[0..4], magic);
    v2[4] = 2;
    v2[12] = 1; // frame count
    v2[fixed_header_len + 1] = 5; // start_ns, after the index byte
    for (0..v2_counter_count) |i| v2[fixed_header_len + 2 + i] = @intCast(i + 1);
    var old = try decode(std.testing.allocator, &v2);
    defer old.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 2), old.frames[0].counters[counterIndex("cpu_ns")]);
    try std.testing.expectEqual(@as(u64, v2_counter_count), old.frames[0].counters[counterIndex("light_contributors_skipped")]);
    try std.testing.expectEqual(@as(u64, 0), old.frames[0].counters[counterIndex("present_wait_ns")]);
    try std.testing.expectEqual(@as(u16, 2), old.version);

    // A version 6 file round trips the present wait, the hardware counters and their flags.
    var counters: [counter_names.len]u64 = @splat(0);
    counters[counterIndex("present_wait_ns")] = 14_500_000;
    for (base_counter_count..hw_flags_index) |i| counters[i] = 1_000 + i;
    counters[hw_flags_index] = hw_flag_valid | all_hw_mask;
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &.{}, &.{}, 1);
    try writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 0, .counters = counters, .events = &.{} });
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, encoded.written()[4..6], .little));
    var current = try decode(std.testing.allocator, encoded.written());
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 6), current.version);
    try std.testing.expectEqual(stage_count, current.scope_names.len);
    try std.testing.expectEqualStrings("drawer.prepare", current.scope_names[0]);
    try std.testing.expectEqualSlices(u64, &counters, &current.frames[0].counters);
    for (base_counter_count..hw_flags_index) |i| try std.testing.expect(counterApplies(&current.frames[0], i));

    // A version 3 file: 42 counters, the present wait last. The hardware counters read as zero and are not available.
    var v3: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer v3.deinit();
    try writeHeaderVersion(&v3.writer, 3, &.{}, &.{}, 1, false);
    try writeFrameCounters(&v3.writer, .{ .index = 0, .start_ns = 0, .counters = counters, .events = &.{} }, v3_counter_count);
    var middle = try decode(std.testing.allocator, v3.written());
    defer middle.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 3), middle.version);
    try std.testing.expectEqual(@as(u64, 14_500_000), middle.frames[0].counters[counterIndex("present_wait_ns")]);
    for (base_counter_count..counter_names.len) |i| {
        try std.testing.expectEqual(@as(u64, 0), middle.frames[0].counters[i]);
        try std.testing.expect(!counterApplies(&middle.frames[0], i));
    }

    // A forged version 3 file with the 51-counter layout an unshipped branch once wrote: rejected, never read.
    var forged: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer forged.deinit();
    try writeHeaderVersion(&forged.writer, 3, &.{}, &.{}, 1, false);
    var forged_counters: [counter_names.len]u64 = @splat(0);
    for (0..base_counter_count - 1) |i| forged_counters[i] = counters[i];
    for (base_counter_count - 1..51) |i| forged_counters[i] = 1_000_000 + i;
    try writeFrameCounters(&forged.writer, .{ .index = 0, .start_ns = 0, .counters = forged_counters, .events = &.{} }, 51);
    try std.testing.expectError(error.CorruptData, decode(std.testing.allocator, forged.written()));
}

test "diff normalises cpu_ns only against version 2 and marks missing hardware counters not available" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"x"};
    var counters: [counter_names.len]u64 = @splat(0);
    counters[counterIndex("cpu_ns")] = 6_000;
    counters[counterIndex("present_wait_ns")] = 4_000;
    for (base_counter_count..hw_flags_index) |i| counters[i] = 500;
    counters[hw_flags_index] = hw_flag_valid | all_hw_mask;
    const frame: Frame = .{ .index = 0, .start_ns = 0, .counters = counters, .events = &.{} };

    var v4_bytes: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&v4_bytes.writer, &threads, &names, 1);
    try writeFrame(&v4_bytes.writer, frame);
    const v4 = try decode(a, v4_bytes.written());
    var v3_bytes: std.Io.Writer.Allocating = .init(a);
    try writeHeaderVersion(&v3_bytes.writer, 3, &threads, &names, 1, false);
    try writeFrameCounters(&v3_bytes.writer, frame, v3_counter_count);
    const v3 = try decode(a, v3_bytes.written());

    // Versions 3 and 4 share the cpu_ns meaning: no normalisation, no cpu change.
    const report = try compare(a, &v3, &v4);
    try std.testing.expect(!report.cpu_normalised);
    var hw_rows: usize = 0;
    for (report.counters) |row| {
        if (std.mem.eql(u8, row.name, "cpu_ns")) try std.testing.expectEqual(@as(?f64, 0), row.delta);
        try std.testing.expect(!std.mem.eql(u8, row.name, "hw_flags"));
        if (!std.mem.startsWith(u8, row.name, "hw_")) continue;
        hw_rows += 1;
        try std.testing.expect(!row.available);
        try std.testing.expectEqual(@as(?f64, null), row.baseline);
        try std.testing.expectEqual(@as(?f64, 500), row.candidate);
        try std.testing.expectEqual(@as(?f64, null), row.delta);
    }
    try std.testing.expectEqual(@as(usize, hwc.event_count), hw_rows);
    var out: std.Io.Writer.Allocating = .init(a);
    try writeDiff(a, &v3, &v4, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"name\":\"hw_cycles\",\"baseline\":null,\"candidate\":500,\"delta\":null,\"percent\":null,\"available\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"note\":") == null);
}

test "a summary lists the present wait zone last and flags it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{ present_wait_zone, "work" };
    const counters: [counter_names.len]u64 = @splat(0);
    const events = [_]Event{
        .{ .start_ns = 1_000, .end_ns = 9_000, .name = 0 },
        .{ .start_ns = 9_000, .end_ns = 9_500, .name = 1 },
    };
    var encoded: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&encoded.writer, &threads, &names, 1);
    try writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 1_000, .counters = counters, .events = &events });
    const profile = try decode(a, encoded.written());
    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &profile, null, &out.writer);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    for ([_][]const u8{ "zones_by_total", "zones_by_self" }) |key| {
        const rows = json.object.get(key).?.array.items;
        try std.testing.expectEqualStrings("work", rows[0].object.get("name").?.string);
        try std.testing.expect(rows[0].object.get("wait") == null);
        try std.testing.expectEqualStrings(present_wait_zone, rows[1].object.get("name").?.string);
        try std.testing.expect(rows[1].object.get("wait").?.bool);
    }
}

test "a summary ranks zones by work, without the present waits inside them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{ present_wait_zone, "submit", "encode" };
    const counters: [counter_names.len]u64 = @splat(0);
    // submit is 10 us of which 9 us is the wait; encode is 4 us of real work.
    const events = [_]Event{
        .{ .start_ns = 1_000, .end_ns = 11_000, .name = 1 },
        .{ .start_ns = 2_000, .end_ns = 11_000, .name = 0, .depth = 1 },
        .{ .start_ns = 12_000, .end_ns = 16_000, .name = 2 },
    };
    var encoded: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&encoded.writer, &threads, &names, 1);
    try writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 1_000, .counters = counters, .events = &events });
    const profile = try decode(a, encoded.written());
    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &profile, null, &out.writer);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    try std.testing.expectEqual(@as(i64, 6), json.object.get("version").?.integer);
    const rows = json.object.get("zones_by_total").?.array.items;
    try std.testing.expectEqualStrings("encode", rows[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 4_000), rows[0].object.get("work_total_ns").?.integer);
    try std.testing.expectEqualStrings("submit", rows[1].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 10_000), rows[1].object.get("inclusive_total_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 1_000), rows[1].object.get("work_total_ns").?.integer);
    try std.testing.expectEqualStrings(present_wait_zone, rows[2].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 0), rows[2].object.get("work_total_ns").?.integer);
}

fn hwTestFrame(index: u64, flags: u64, counts: [hwc.event_count]u64) Frame {
    var counters: [counter_names.len]u64 = @splat(0);
    counters[0] = 16_000_000;
    counters[base_counter_count..][0..hwc.event_count].* = counts;
    counters[hw_flags_index] = flags;
    return .{ .index = index, .start_ns = index * 1_000, .counters = counters, .events = &.{} };
}

const all_hw_mask: u64 = ((1 << hwc.event_count) - 1) << hw_flag_mask_shift;

test "version 6 hardware counters and flags round trip unchanged" {
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"x"};
    const full: [hwc.event_count]u64 = .{ 1_000_000, 2_500_000, 300_000, 3_000, 40_000, 5_000, 600, 700_000, 7_000 };
    const flags_full = hw_flag_valid | hw_flag_multiplexed | all_hw_mask;
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &threads, &names, 1);
    try writeFrame(&encoded.writer, hwTestFrame(7, flags_full, full));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const profile = try decode(arena.allocator(), encoded.written());
    try std.testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, encoded.written()[4..6], .little));
    try std.testing.expectEqual(@as(usize, 1), profile.frames.len);
    const got = profile.frames[0].counters;
    try std.testing.expectEqualSlices(u64, &full, got[base_counter_count..][0..hwc.event_count]);
    try std.testing.expectEqual(flags_full, got[hw_flags_index]);
    try std.testing.expectEqual(@as(u64, 3), got[hw_flags_index] & 3);
    for (base_counter_count..hw_flags_index) |i| try std.testing.expect(counterApplies(&profile.frames[0], i));
    try std.testing.expect(!counterApplies(&profile.frames[0], hw_flags_index));
}

fn stageTestFrame(index: u64, records: []const ScopeRecord) Frame {
    var frame = hwTestFrame(index, hw_flag_valid | all_hw_mask, @splat(1));
    frame.scopes = records;
    return frame;
}

/// A stage record counting instructions (and cycles when `cycles` is set) once.
fn stageRecord(stage: Stage, instructions: u64, cycles: ?u64) ScopeRecord {
    var record: ScopeRecord = .{ .scope = @intFromEnum(stage), .calls = 1, .hw_calls = 1, .mask = hwc.bit(.instructions) };
    record.counts[@intFromEnum(hwc.Event.instructions)] = instructions;
    if (cycles) |c| {
        record.mask |= hwc.bit(.cycles);
        record.counts[@intFromEnum(hwc.Event.cycles)] = c;
    }
    return record;
}

test "version 5 per-stage counters round trip, summarize and diff by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"x"};

    var base: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&base.writer, &threads, &names, 3);
    // Medians over the counted frames: prepare 200 (the 3rd frame counted nothing), sort 50 and 70.
    try writeFrame(&base.writer, stageTestFrame(1, &.{ stageRecord(.@"drawer.prepare", 100, 400), stageRecord(.@"scene3d.sort", 50, null) }));
    try writeFrame(&base.writer, stageTestFrame(2, &.{ stageRecord(.@"drawer.prepare", 300, 800), stageRecord(.@"scene3d.sort", 70, null) }));
    try writeFrame(&base.writer, stageTestFrame(3, &.{}));
    const baseline = try decode(a, base.written());
    try std.testing.expectEqual(@as(usize, 2), baseline.frames[0].scopes.len);
    try std.testing.expectEqual(@as(u32, 1), baseline.frames[1].scopes[0].calls);
    try std.testing.expectEqual(@as(u64, 300), baseline.frames[1].scopes[0].counts[@intFromEnum(hwc.Event.instructions)]);
    try std.testing.expectEqual(@as(u64, 0), baseline.frames[1].scopes[0].counts[@intFromEnum(hwc.Event.llc_miss)]);
    try std.testing.expectEqual(@as(usize, 0), baseline.frames[2].scopes.len);

    var cand: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&cand.writer, &threads, &names, 2);
    try writeFrame(&cand.writer, stageTestFrame(1, &.{stageRecord(.@"drawer.prepare", 150, 500)}));
    try writeFrame(&cand.writer, stageTestFrame(2, &.{stageRecord(.@"drawer.prepare", 250, 700)}));
    const candidate = try decode(a, cand.written());

    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &baseline, null, &out.writer);
    var json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    const rows = json.object.get("scope_hw").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("drawer.prepare", rows[0].object.get("name").?.string);
    const instructions = rows[0].object.get("events").?.object.get("instructions").?.object;
    try std.testing.expectEqual(@as(f64, 2), jsonNumber(instructions.get("frames").?));
    try std.testing.expectEqual(@as(f64, 200), jsonNumber(instructions.get("p50").?));
    try std.testing.expectEqual(@as(f64, 300), jsonNumber(instructions.get("max").?));
    // The sort counted no cycles, so it has no cycles entry.
    try std.testing.expect(rows[1].object.get("events").?.object.get("cycles") == null);

    // Diff: prepare moved from a median of 200 to 200 (same), cycles 600 to 600; the sort only the baseline has is not available.
    out.clearRetainingCapacity();
    try writeDiff(a, &baseline, &candidate, &out.writer);
    json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    var seen_prepare = false;
    var seen_sort = false;
    for (json.object.get("scope_hw").?.array.items) |row| {
        const name = row.object.get("name").?.string;
        const event = row.object.get("event").?.string;
        if (std.mem.eql(u8, name, "drawer.prepare") and std.mem.eql(u8, event, "instructions")) {
            seen_prepare = true;
            try std.testing.expectEqual(@as(f64, 200), jsonNumber(row.object.get("baseline").?));
            try std.testing.expectEqual(@as(f64, 200), jsonNumber(row.object.get("candidate").?));
            try std.testing.expectEqual(@as(f64, 0), jsonNumber(row.object.get("delta").?));
        }
        if (std.mem.eql(u8, name, "scene3d.sort")) {
            seen_sort = true;
            try std.testing.expect(row.object.get("available").?.bool == false);
            try std.testing.expect(row.object.get("candidate").? == .null);
            try std.testing.expectEqual(@as(f64, 60), jsonNumber(row.object.get("baseline").?));
        }
    }
    try std.testing.expect(seen_prepare and seen_sort);

    // Against a capture with no stage counters (any file before version 5) every stage row is not available.
    var old: std.Io.Writer.Allocating = .init(a);
    try writeHeaderVersion(&old.writer, 4, &threads, &names, 1, false);
    try writeFrameCounters(&old.writer, hwTestFrame(1, hw_flag_valid | all_hw_mask, @splat(1)), v4_counter_count);
    const v4 = try decode(a, old.written());
    try std.testing.expectEqual(@as(u16, 4), v4.version);
    try std.testing.expectEqual(@as(usize, 0), v4.scope_names.len);
    const report = try compare(a, &v4, &baseline);
    try std.testing.expect(report.scope_hw.len != 0);
    for (report.scope_hw) |row| {
        try std.testing.expect(!row.entry.available);
        try std.testing.expectEqual(@as(?f64, null), row.entry.delta);
    }
    out.clearRetainingCapacity();
    try writeSummary(a, &v4, null, &out.writer);
    json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    try std.testing.expectEqual(@as(usize, 0), json.object.get("scope_hw").?.array.items.len);
}

test "a corrupt stage record is rejected" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = [_]ScopeRecord{ stageRecord(.@"drawer.prepare", 1, null), stageRecord(.@"drawer.encode", 1, null) };
    const cases = [_][]const ScopeRecord{
        // Out of order, a repeated stage, a stage past the table, an event bit past the last event.
        &.{ good[1], good[0] },
        &.{ good[0], good[0] },
        &.{.{ .scope = stage_count, .calls = 1, .hw_calls = 1, .mask = 0 }},
        &.{.{ .scope = 0, .calls = 1, .hw_calls = 1, .mask = 1 << hwc.event_count }},
        // A stage that never ran, more counted calls than calls, a mask without a counted call.
        &.{.{ .scope = 0, .calls = 0, .hw_calls = 0, .mask = 0 }},
        &.{.{ .scope = 0, .calls = 1, .hw_calls = 2, .mask = 0 }},
        &.{.{ .scope = 0, .calls = 1, .hw_calls = 0, .mask = 1 }},
    };
    for (cases) |records| {
        var bytes: std.Io.Writer.Allocating = .init(a);
        try writeHeader(&bytes.writer, &.{}, &.{}, 1);
        var frame = hwTestFrame(1, 0, @splat(0));
        frame.scopes = records;
        try writeFrame(&bytes.writer, frame);
        try std.testing.expectError(error.CorruptData, decode(a, bytes.written()));
    }
    var ok: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&ok.writer, &.{}, &.{}, 1);
    var frame = hwTestFrame(1, 0, @splat(0));
    frame.scopes = &good;
    try writeFrame(&ok.writer, frame);
    _ = try decode(a, ok.written());
}

/// A one-frame file whose frame ends with `tail` in place of its stage records (the frame's own record count included).
fn stageTailFile(a: std.mem.Allocator, tail: []const u8) ![]u8 {
    var bytes: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&bytes.writer, &.{}, &.{}, 1);
    try writeFrameCounters(&bytes.writer, hwTestFrame(1, 0, @splat(0)), v4_counter_count);
    try bytes.writer.writeAll(tail);
    return bytes.written();
}

test "corrupt stage input fails as CorruptData: truncation, counts, names and a hostile record count" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every proper prefix of a good file (the name table, a stage record, the middle of a varint) is rejected.
    var good: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&good.writer, &.{"main"}, &.{"x"}, 1);
    var frame = hwTestFrame(1, hw_flag_valid | all_hw_mask, @splat(1));
    frame.scopes = &.{ stageRecord(.@"drawer.prepare", 1 << 40, 7), stageRecord(.@"scene3d.sort", 3, null) };
    try writeFrame(&good.writer, frame);
    _ = try decode(a, good.written());
    for (0..good.written().len) |len| try std.testing.expectError(error.CorruptData, decode(a, good.written()[0..len]));

    // More records than the table has stages, and a count the rest of the file cannot hold (the allocation guard).
    try std.testing.expectError(error.CorruptData, decode(a, try stageTailFile(a, &.{ 13, 0, 1, 1, 0 })));
    try std.testing.expectError(error.CorruptData, decode(a, try stageTailFile(a, &.{ 12, 0, 1, 1, 0 })));
    // A call count past u32, then past u32 for the counted calls.
    try std.testing.expectError(error.CorruptData, decode(a, try stageTailFile(a, &.{ 1, 0, 0x80, 0x80, 0x80, 0x80, 0x10, 1, 0 })));
    try std.testing.expectError(error.CorruptData, decode(a, try stageTailFile(a, &.{ 1, 0, 1, 0x80, 0x80, 0x80, 0x80, 0x10, 0 })));
    // The same bytes with in-range counts are a good file.
    _ = try decode(a, try stageTailFile(a, &.{ 1, 0, 1, 1, 0 }));

    // A stage table past 256 entries, an empty name and a repeated name.
    const bytes = try a.dupe(u8, good.written());
    std.mem.writeInt(u16, bytes[16..18], 257, .little);
    try std.testing.expectError(error.CorruptData, decode(a, bytes));
    var named: std.Io.Writer.Allocating = .init(a);
    try writeHeaderVersion(&named.writer, 5, &.{}, &.{}, 0, false);
    const table_start = 18 + 0;
    try std.testing.expectEqual(stage_count, std.mem.readInt(u16, named.written()[16..18], .little));
    const first_name_len = std.mem.readInt(u16, named.written()[table_start..][0..2], .little);
    const copy = try a.dupe(u8, named.written());
    // The second name becomes a copy of the first (both are 14 bytes, so the table does not shift), then
    // the first name becomes empty.
    const second_len = std.mem.readInt(u16, copy[table_start + 2 + first_name_len ..][0..2], .little);
    try std.testing.expect(second_len >= first_name_len);
    @memcpy(copy[table_start + 2 + first_name_len + 2 ..][0..first_name_len], named.written()[table_start + 2 ..][0..first_name_len]);
    std.mem.writeInt(u16, copy[table_start + 2 + first_name_len ..][0..2], first_name_len, .little);
    try std.testing.expectError(error.CorruptData, decode(a, copy));
    const empty = try a.dupe(u8, named.written());
    std.mem.writeInt(u16, empty[table_start..][0..2], 0, .little);
    try std.testing.expectError(error.CorruptData, decode(a, empty));
}

test "a stage with an uncounted call has no whole-stage value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var partial = stageRecord(.@"scene3d.vat", 100, null);
    partial.calls = 3;
    partial.hw_calls = 2;
    var bytes: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&bytes.writer, &.{}, &.{}, 2);
    try writeFrame(&bytes.writer, stageTestFrame(1, &.{partial}));
    try writeFrame(&bytes.writer, stageTestFrame(2, &.{stageRecord(.@"scene3d.vat", 40, null)}));
    const profile = try decode(a, bytes.written());
    try std.testing.expectEqual(@as(u32, 3), profile.frames[0].scopes[0].calls);
    try std.testing.expectEqual(@as(u32, 2), profile.frames[0].scopes[0].hw_calls);
    const values = try stageValues(a, &profile, null, @intFromEnum(Stage.@"scene3d.vat"), @intFromEnum(hwc.Event.instructions));
    try std.testing.expectEqualSlices(u64, &.{40}, values);
}

test "the largest header fits max_tables_bytes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = try a.alloc([]const u8, 256);
    const thread_name: [64]u8 = @splat('t');
    @memset(threads, &thread_name);
    const names = try a.alloc([]const u8, 512);
    const event_name: [240]u8 = @splat('n');
    @memset(names, &event_name);
    var bytes: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&bytes.writer, threads, names, 0);
    try std.testing.expect(bytes.written().len <= max_tables_bytes);
    // The bound is tight to the stage table: it was short by exactly that table before it was counted.
    try std.testing.expectEqual(max_tables_bytes, bytes.written().len);
}

test "summary and diff aggregate hardware counters only over frames that have them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"x"};
    const l1d_miss = @intFromEnum(hwc.Event.l1d_miss);
    const cycles = @intFromEnum(hwc.Event.cycles);
    const mask_without_l1d_miss = all_hw_mask & ~(@as(u64, 1) << @intCast(hw_flag_mask_shift + l1d_miss));
    var with_all: [hwc.event_count]u64 = @splat(10);
    with_all[cycles] = 400;
    with_all[l1d_miss] = 8;
    var without_miss = with_all;
    without_miss[cycles] = 200;
    without_miss[l1d_miss] = 0;

    var v4: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&v4.writer, &threads, &names, 3);
    try writeFrame(&v4.writer, hwTestFrame(1, hw_flag_valid | all_hw_mask, with_all));
    try writeFrame(&v4.writer, hwTestFrame(2, hw_flag_valid | mask_without_l1d_miss, without_miss));
    try writeFrame(&v4.writer, hwTestFrame(3, 0, @splat(0)));
    const candidate = try decode(a, v4.written());

    // A capture without hardware counters, as every version 2 and 3 file decodes.
    var v2: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&v2.writer, &threads, &names, 1);
    try writeFrame(&v2.writer, hwTestFrame(1, 0, @splat(0)));
    const baseline = try decode(a, v2.written());

    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &candidate, .{ .first = 1, .last = 3 }, &out.writer);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    var seen_miss = false;
    var seen_cycles = false;
    for (json.object.get("counters").?.array.items) |counter| {
        const name = counter.object.get("name").?.string;
        try std.testing.expect(!std.mem.eql(u8, name, "hw_flags"));
        if (std.mem.eql(u8, name, "hw_l1d_miss")) {
            seen_miss = true;
            try std.testing.expectEqual(@as(f64, 1), jsonNumber(counter.object.get("frames").?));
            try std.testing.expectEqual(@as(f64, 8), jsonNumber(counter.object.get("avg").?));
        }
        if (std.mem.eql(u8, name, "hw_cycles")) {
            seen_cycles = true;
            try std.testing.expectEqual(@as(f64, 2), jsonNumber(counter.object.get("frames").?));
            try std.testing.expectEqual(@as(f64, 300), jsonNumber(counter.object.get("avg").?));
        }
    }
    try std.testing.expect(seen_miss and seen_cycles);

    // Against a capture without hardware counters: every hardware row is not available, never a change from zero.
    const report = try compare(a, &baseline, &candidate);
    for (report.counters) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "hw_")) continue;
        try std.testing.expect(!entry.available);
        try std.testing.expectEqual(@as(?f64, null), entry.baseline);
        try std.testing.expectEqual(@as(?f64, null), entry.delta);
    }
    // Hardware counters on both sides: per counted frame, so the 400 and 200 cycle frames average 300.
    const same = try compare(a, &candidate, &candidate);
    const found = for (same.counters) |entry| {
        if (std.mem.eql(u8, entry.name, "hw_cycles")) break entry;
    } else return error.MissingCycles;
    try std.testing.expectEqual(@as(?f64, 300), found.baseline);
    try std.testing.expect(found.available);
    for (same.counters) |entry| try std.testing.expect(!std.mem.eql(u8, entry.name, "hw_flags"));
}

test "diff ranks sparse event counters by the mean and times by the median" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"x"};
    const uploads = counterIndex("uploads");
    const gpu = counterIndex("gpu_ns");
    var base: std.Io.Writer.Allocating = .init(a);
    var cand: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&base.writer, &threads, &names, 10);
    try writeHeader(&cand.writer, &threads, &names, 10);
    for (0..10) |i| {
        var old = hwTestFrame(i + 1, 0, @splat(0));
        var new = hwTestFrame(i + 1, 0, @splat(0));
        old.counters[gpu] = 1000;
        new.counters[gpu] = 1010;
        // One spike frame in 10: the median is 0 on both sides, the mean moves by 100.
        old.counters[uploads] = if (i == 0) 1000 else 0;
        try writeFrame(&base.writer, old);
        try writeFrame(&cand.writer, new);
    }
    const baseline = try decode(a, base.written());
    const candidate = try decode(a, cand.written());
    const report = try compare(a, &baseline, &candidate);
    var uploads_at: ?usize = null;
    var gpu_at: ?usize = null;
    for (report.counters, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, "uploads")) uploads_at = i;
        if (std.mem.eql(u8, entry.name, "gpu_ns")) gpu_at = i;
    }
    try std.testing.expect(uploads_at.? < gpu_at.?);
    try std.testing.expectEqual(@as(?f64, 0), report.counters[uploads_at.?].p50_delta);
    try std.testing.expectEqual(@as(?f64, -100), report.counters[uploads_at.?].delta);
    try std.testing.expectEqual(@as(?f64, 10), report.counters[gpu_at.?].p50_delta);
}

/// A version 6 frame whose heap tag has `allocs` and `frees` in the frame, with `instructions` counted.
fn tagTestFrame(index: u64, instructions: u64, allocs: u64, frees: u64, events: *[1]Event) Frame {
    events.* = .{.{ .start_ns = 1 + index, .end_ns = 1 + index, .name = 0, .kind = .live_bytes, .value = 100, .allocs = allocs, .frees = frees }};
    var frame = hwTestFrame(index, hw_flag_valid | all_hw_mask, @splat(1));
    frame.counters[base_counter_count + @intFromEnum(hwc.Event.instructions)] = instructions;
    frame.events = events;
    return frame;
}

test "per-tag allocation counts round trip, and summary and diff show them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threads = [_][]const u8{"main"};
    const names = [_][]const u8{"heap"};
    var slots: [5][1]Event = undefined;

    var base: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&base.writer, &threads, &names, 3);
    for (0..3) |i| try writeFrame(&base.writer, tagTestFrame(10 + i, 100 * (i + 1), i * 2, i, &slots[i]));
    const baseline = try decode(a, base.written());
    try std.testing.expectEqual(@as(u64, 4), baseline.frames[2].events[0].allocs);
    try std.testing.expectEqual(@as(u64, 2), baseline.frames[2].events[0].frees);

    var cand: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&cand.writer, &threads, &names, 3);
    // Frame totals 150, 250, 10_000 (median 250, mean 3466); the heap allocates 3 per frame.
    const totals = [_]u64{ 150, 250, 10_000 };
    for (0..3) |i| try writeFrame(&cand.writer, tagTestFrame(10 + i, totals[i], 3, 0, &slots[3 + i % 2]));
    const candidate = try decode(a, cand.written());

    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &baseline, null, &out.writer);
    const summary = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    const tag = summary.object.get("tag_allocs").?.array.items[0].object;
    try std.testing.expectEqualStrings("heap", tag.get("tag").?.string);
    try std.testing.expectEqual(@as(f64, 6), jsonNumber(tag.get("allocs").?.object.get("sum").?));
    try std.testing.expectEqual(@as(f64, 2), jsonNumber(tag.get("allocs").?.object.get("p50").?));
    try std.testing.expectEqual(@as(f64, 1), jsonNumber(tag.get("frees").?.object.get("p50").?));
    for (summary.object.get("counters").?.array.items) |counter| {
        if (!std.mem.eql(u8, counter.object.get("name").?.string, "hw_instructions")) continue;
        try std.testing.expectEqual(@as(f64, 200), jsonNumber(counter.object.get("p50").?));
        try std.testing.expectEqual(@as(f64, 200), jsonNumber(counter.object.get("avg").?));
    }

    out.clearRetainingCapacity();
    try writeDiff(a, &baseline, &candidate, &out.writer);
    const diff = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    var seen_instructions = false;
    for (diff.object.get("counters").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("name").?.string, "hw_instructions")) continue;
        seen_instructions = true;
        try std.testing.expectEqual(@as(f64, 50), jsonNumber(row.object.get("delta_p50").?));
        try std.testing.expectEqual(@as(f64, 250), jsonNumber(row.object.get("candidate_p50").?));
        try std.testing.expect(jsonNumber(row.object.get("delta").?) > 3000);
    }
    try std.testing.expect(seen_instructions);
    // The counters lead with the median change: hw_instructions' median moved by 50, so it is ranked by that and not by its mean.
    try std.testing.expectEqualStrings("hw_instructions", (try compare(a, &baseline, &candidate)).counters[0].name);
    var allocs_row: ?std.json.Value = null;
    for (diff.object.get("tag_allocs").?.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("name").?.string, "heap/allocs")) allocs_row = row;
    }
    try std.testing.expectEqual(@as(f64, 1), jsonNumber(allocs_row.?.object.get("delta_p50").?));
    try std.testing.expectEqual(@as(f64, 3), jsonNumber(allocs_row.?.object.get("candidate").?));

    // A version 5 file has no per-tag counts: no summary rows, and diff rows that are not available.
    var v5: std.Io.Writer.Allocating = .init(a);
    try writeHeaderVersion(&v5.writer, 5, &threads, &names, 1, false);
    try writeFrame(&v5.writer, tagTestFrame(10, 1, 9, 9, &slots[0]));
    const old = try decode(a, v5.written());
    try std.testing.expectEqual(@as(u16, 5), old.version);
    out.clearRetainingCapacity();
    try writeSummary(a, &old, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"tag_allocs\":[]") != null);
    const mixed = try compare(a, &old, &candidate);
    try std.testing.expect(mixed.tag_allocs.len == 2);
    for (mixed.tag_allocs) |row| {
        try std.testing.expect(!row.available);
        try std.testing.expectEqual(@as(?f64, null), row.delta);
        try std.testing.expectEqual(@as(?f64, null), row.baseline);
    }
}

test "a summary reports the capture's frame range and rejects a range outside it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var enc: std.Io.Writer.Allocating = .init(a);
    try writeHeader(&enc.writer, &.{"main"}, &.{"x"}, 3);
    for ([_]u64{ 500, 501, 502 }) |index| try writeFrame(&enc.writer, hwTestFrame(index, 0, @splat(0)));
    const profile = try decode(a, enc.written());
    try std.testing.expectEqualDeep(FrameRange{ .first = 500, .last = 502 }, captureRange(&profile).?);

    var out: std.Io.Writer.Allocating = .init(a);
    try writeSummary(a, &profile, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"capture_range\":{\"first\":500,\"last\":502}") != null);
    // A partly overlapping range selects the frames it covers.
    out.clearRetainingCapacity();
    try writeSummary(a, &profile, .{ .first = 0, .last = 501 }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"frame_count\":2,") != null);
    try std.testing.expectError(error.FrameRangeOutOfRange, writeSummary(a, &profile, .{ .first = 0, .last = 499 }, &out.writer));
    try std.testing.expectError(error.FrameRangeOutOfRange, writeSummary(a, &profile, .{ .first = 503, .last = 900 }, &out.writer));
}
