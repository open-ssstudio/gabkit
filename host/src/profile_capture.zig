const std = @import("std");

pub const counter_names = [_][]const u8{
    "frame_ns",                   "cpu_ns",            "gpu_ns",      "fence_wait_ns", "setup_ns",        "prepare_ns",     "staging_ns",      "acquire_ns",       "encode_ns",                "submit_ns",
    "ticks",                      "draws",             "vertices",    "quads",         "instances",       "uploads",        "upload_bytes",    "textures_created", "texture_bytes_created",    "texture_bytes_resident",
    "atlas_pages",                "material_switches", "post_passes", "light_passes",  "lights",          "lights_dropped", "command_buffers", "submits",          "violations",               "presents",
    "allocs",                     "alloc_bytes",       "frees",       "free_bytes",    "alloc_violation", "zones_dropped",  "gpu_sync",        "gpu_split",        "shadow_occluders_dropped", "shadow_segments_dropped",
    "light_contributors_skipped",
    "present_wait_ns",
};

/// Counters stored per capture version: `{2: 41, 3: 42}`. A file reads with the counters after its count at zero; a newer
/// version extends `countersInVersion` and `counter_names` together.
const v2_counter_count = 41;
const v3_counter_count = 42;
comptime {
    std.debug.assert(counter_names.len == v3_counter_count);
}

fn countersInVersion(file_version: u16) ?usize {
    return switch (file_version) {
        2 => v2_counter_count,
        3 => v3_counter_count,
        else => null,
    };
}

/// The timeline zone around a blocking present call (swapchain acquire, presenting submit). Summaries list it last and
/// flag it as a wait: it is idle time until the display releases a frame, not cost.
pub const present_wait_zone = "host.present.wait";

pub const max_file_bytes = 64 * 1024 * 1024;
pub const max_tables_bytes = 16 + 256 * (2 + 64) + 512 * (2 + 240);
pub fn frameByteBound(events: usize) usize {
    return (3 + counter_names.len) * 10 + events * (5 + 8 + 6 * 10);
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

pub const Frame = struct {
    index: u64,
    start_ns: u64,
    counters: [counter_names.len]u64,
    events: []const Event,
};

pub const Profile = struct {
    threads: []const []const u8,
    names: []const []const u8,
    frames: []Frame,
    truncated: bool = false,
    /// The capture version the file was written with: version 2 `cpu_ns` includes the present wait, version 3 excludes it.
    version: u16 = current_version,

    pub fn deinit(self: *Profile, a: std.mem.Allocator) void {
        for (self.threads) |name| a.free(name);
        for (self.names) |name| a.free(name);
        for (self.frames) |frame| a.free(frame.events);
        a.free(self.threads);
        a.free(self.names);
        a.free(self.frames);
        self.* = undefined;
    }
};

pub const FrameRange = struct { first: u64, last: u64 };

const magic = "GKPF";
/// Version 3 added the `present_wait_ns` counter and made `cpu_ns` exclude it. Version 2 files still decode.
const current_version: u16 = 3;
const fixed_header_len = 16;
const min_event_len = 19; // kind/thread/depth, name, timestamps, value, and four counters

/// The header follows the tables; frames can be buffered and written as they finish.
pub fn writeHeader(w: *std.Io.Writer, threads: []const []const u8, names: []const []const u8, frame_count: usize) std.Io.Writer.Error!void {
    return writeHeaderWithFlag(w, threads, names, frame_count, false);
}

pub fn writeHeaderWithFlag(w: *std.Io.Writer, threads: []const []const u8, names: []const []const u8, frame_count: usize, truncated: bool) std.Io.Writer.Error!void {
    std.debug.assert(threads.len <= @as(usize, std.math.maxInt(u8) + 1));
    std.debug.assert(names.len <= std.math.maxInt(u16));
    std.debug.assert(frame_count <= std.math.maxInt(u32));
    try w.writeAll(magic);
    try writeFixedInt(w, u16, current_version);
    try writeFixedInt(w, u16, if (truncated) truncated_flag else 0);
    try writeFixedInt(w, u16, @intCast(threads.len));
    try writeFixedInt(w, u16, @intCast(names.len));
    try writeFixedInt(w, u32, @intCast(frame_count));
    for (threads) |name| try writeString(w, name);
    for (names) |name| try writeString(w, name);
}

/// Writes one self-contained frame into the caller's preallocated output buffer.
pub fn writeFrame(w: *std.Io.Writer, frame: Frame) std.Io.Writer.Error!void {
    try writeVarint(w, frame.index);
    try writeVarint(w, frame.start_ns);
    for (frame.counters) |value| try writeVarint(w, value);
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

    if (thread_count > @as(u16, std.math.maxInt(u8) + 1)) return error.CorruptData;
    if (@as(usize, thread_count) + name_count > r.remaining() / 2) return error.CorruptData;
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

    // Index, start, counters and event count each take at least one byte.
    if (frame_count > r.remaining() / (3 + file_counters)) return error.CorruptData;
    const frames = try a.alloc(Frame, frame_count);
    errdefer a.free(frames);
    var parsed_frames: usize = 0;
    errdefer for (frames[0..parsed_frames]) |frame| a.free(frame.events);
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
        parsed_frames += 1;
    }
    if (r.remaining() != 0) return error.CorruptData;
    return .{ .threads = threads, .names = names, .frames = frames, .truncated = flags & truncated_flag != 0, .version = file_version };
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
    baseline: f64,
    candidate: f64,
    delta: ?f64,
    percent: ?f64,
    impact: f128,
};

pub const DiffReport = struct {
    /// True when the captures' versions differ and the version 3 side's `cpu_ns` was raised by `present_wait_ns` to the
    /// version 2 meaning (the whole callback span).
    cpu_normalised: bool = false,
    zones: []DiffEntry,
    counters: []DiffEntry,
    plots: []DiffEntry,
    live_bytes: []DiffEntry,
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

    // Version 2 `cpu_ns` is the callback span; version 3 excludes the present wait. Across versions compare on the old meaning,
    // where version 3 `cpu_ns + present_wait_ns` is exactly the version 2 span.
    const normalise = baseline.version != candidate.version;
    const old_counters = sumCounters(baseline, normalise);
    const new_counters = sumCounters(candidate, normalise);
    const counters = try a.alloc(DiffEntry, counter_names.len);
    for (counter_names, 0..) |name, i| counters[i] = makeDiff(name, perFrame(old_counters[i], baseline.frames.len), perFrame(new_counters[i], candidate.frames.len));
    std.mem.sort(DiffEntry, counters, {}, diffImpactLess);
    return .{
        .cpu_normalised = normalise,
        .zones = try zones.toOwnedSlice(a),
        .counters = counters,
        .plots = try namedDiffs(a, baseline, candidate, .plot),
        .live_bytes = try namedDiffs(a, baseline, candidate, .live_bytes),
    };
}

fn addZoneTotals(map: *std.StringHashMap(u128), profile: *const Profile) !void {
    for (profile.frames) |frame| for (frame.events) |event| {
        if (event.kind != .zone) continue;
        const name = profile.names[event.name];
        const old = map.get(name) orelse 0;
        try map.put(name, old + (event.end_ns - event.start_ns));
    };
}

/// Per-counter sums. With `legacy_cpu`, a version 3 profile's `cpu_ns` includes its present wait (the version 2 meaning).
fn sumCounters(profile: *const Profile, legacy_cpu: bool) [counter_names.len]u128 {
    var totals: [counter_names.len]u128 = @splat(0);
    for (profile.frames) |frame| {
        for (frame.counters, 0..) |value, i| totals[i] += value;
        if (legacy_cpu and profile.version >= 3) totals[counterIndex("cpu_ns")] += frame.counters[counterIndex("present_wait_ns")];
    }
    return totals;
}

const NamedSample = struct { name: []const u8, frame: usize, value: f64 };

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
    return std.mem.lessThan(u8, left.name, right.name);
}

pub fn writeDiff(a: std.mem.Allocator, baseline: *const Profile, candidate: *const Profile, w: *std.Io.Writer) !void {
    const report = try compare(a, baseline, candidate);
    try w.writeAll("{\"ok\":true,\"command\":\"diff\",\"normalization\":\"per_frame_mean\",\"baseline_frames\":");
    try w.print("{d},\"candidate_frames\":{d},\"baseline_version\":{d},\"candidate_version\":{d}", .{ baseline.frames.len, candidate.frames.len, baseline.version, candidate.version });
    if (report.cpu_normalised) try w.writeAll(",\"note\":\"the capture versions differ: cpu_ns is compared as the callback span (version 3 cpu_ns + present_wait_ns, the version 2 meaning)\"");
    try w.writeAll(",\"zones\":");
    try writeDiffEntries(report.zones, w);
    try w.writeAll(",\"counters\":");
    try writeDiffEntries(report.counters, w);
    try w.writeAll(",\"plots\":");
    try writeDiffEntries(report.plots, w);
    try w.writeAll(",\"live_bytes\":");
    try writeDiffEntries(report.live_bytes, w);
    try w.writeAll("}\n");
}

fn writeDiffEntries(rows: []const DiffEntry, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (rows, 0..) |row, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, row.name);
        try w.print(",\"baseline\":{d},\"candidate\":{d},\"delta\":", .{ row.baseline, row.candidate });
        if (row.delta) |delta| try w.print("{d}", .{delta}) else try w.writeAll("null");
        try w.writeAll(",\"percent\":");
        if (row.percent) |percent| try w.print("{d}", .{percent}) else try w.writeAll("null");
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

const Occurrence = struct { name: u16, frame: usize, total: u128, self: u128, work: u128 };
const ZoneSample = struct { total: u128, self: u128 };
const ZoneStat = struct { name: u16, total: u128 = 0, self: u128 = 0, work: u128 = 0, sample_start: usize = 0, sample_len: usize = 0 };

/// Writes inclusive/exclusive zone distributions, worst frames, allocation totals, and every counter.
pub fn writeSummary(a: std.mem.Allocator, profile: *const Profile, range: ?FrameRange, w: *std.Io.Writer) !void {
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
    for (counter_names, 0..) |name, counter_index| {
        var maximum: u64 = 0;
        var last: u64 = 0;
        for (selected.items) |frame_pos| {
            const value = profile.frames[frame_pos].counters[counter_index];
            maximum = @max(maximum, value);
            last = value;
        }
        if (counter_index != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, name);
        try w.print(",\"sum\":{d},\"max\":{d},\"last\":{d},\"avg\":", .{ totals[counter_index], maximum, last });
        if (selected.items.len == 0) try w.writeAll("null") else try w.print("{d}", .{perFrame(totals[counter_index], selected.items.len)});
        try w.writeByte('}');
    }
    const plots = try namedSamples(a, profile, selected.items, .plot);
    const live_bytes = try namedSamples(a, profile, selected.items, .live_bytes);
    try w.writeAll("],\"plots\":");
    try writeNamedSeries(a, plots, "name", w);
    try w.writeAll(",\"live_bytes\":");
    try writeNamedSeries(a, live_bytes, "tag", w);
    try w.writeAll("}\n");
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
        for (profile.frames[frame_pos].counters, 0..) |value, counter_index| totals[counter_index] += value;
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

test "the capture format is version 3 and still reads version 2" {
    var header: [fixed_header_len]u8 = @splat(0);
    @memcpy(header[0..4], magic);
    header[4] = 1;
    try std.testing.expectError(error.VersionMismatch, decode(std.testing.allocator, &header));
    header[4] = current_version + 1;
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

    // A version 3 file round trips the new counter.
    var counters: [counter_names.len]u64 = @splat(0);
    counters[counterIndex("present_wait_ns")] = 14_500_000;
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHeader(&encoded.writer, &.{}, &.{}, 1);
    try writeFrame(&encoded.writer, .{ .index = 0, .start_ns = 0, .counters = counters, .events = &.{} });
    var current = try decode(std.testing.allocator, encoded.written());
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 14_500_000), current.frames[0].counters[counterIndex("present_wait_ns")]);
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
    try std.testing.expectEqual(@as(i64, 3), json.object.get("version").?.integer);
    const rows = json.object.get("zones_by_total").?.array.items;
    try std.testing.expectEqualStrings("encode", rows[0].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 4_000), rows[0].object.get("work_total_ns").?.integer);
    try std.testing.expectEqualStrings("submit", rows[1].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 10_000), rows[1].object.get("inclusive_total_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 1_000), rows[1].object.get("work_total_ns").?.integer);
    try std.testing.expectEqualStrings(present_wait_zone, rows[2].object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 0), rows[2].object.get("work_total_ns").?.integer);
}
