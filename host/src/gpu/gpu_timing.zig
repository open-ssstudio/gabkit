//! Per-pass GPU timing (GKIT-93, docs/host.md "GPU pass timing"). SDL's GPU API has no timestamp queries, so the SDL Vulkan patch
//! (`third_party/sdl-vulkan`) adds them: the drawer attaches a slot to the frame's command buffer (`begin`), the patch writes a pair of
//! bottom-of-pipe timestamps around every render, compute and copy pass of that buffer, and `collect` reads the slot back once the frame's
//! fence has signalled, never waiting. Passes carry a `Label` the drawer and the 3D renderer set with `label`/`scope`; a pass without
//! one is named by its kind. The results feed a fixed-size rolling store (`Store`: median and p90 per label over `window` frames, no
//! allocation) that `gk-ctl get gpu` and the profiler overlay read.
//!
//! Granularity is the pass: a tiling GPU (Mali, Adreno, Apple) runs a render pass's draws together per tile, so a timestamp inside
//! one says nothing. Metal and iOS link stock SDL, which has none of the patch's exports: every path that reaches them is dead there at
//! compile time.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../../root.zig").sdl;
const hostlog = @import("../log.zig");

const vulkan_possible = !(builtin.os.tag == .ios or builtin.os.tag == .macos);

/// Timing slots the device creates (one query pool each): one per frame slot of the drawer (`drawer.slot_count`).
pub const slots = 3;
/// Largest `Pass` list of one frame: the patch's `GK_TIMING_PAIRS`, the last entry being the shared "other" one on overflow.
pub const max_passes = 64;
/// Frames the rolling statistics cover.
pub const window = 120;

/// What a pass is called. The ids travel through the patch as plain integers; `other` also names the passes past `max_passes - 1`.
pub const Label = enum(u16) {
    /// Overflow past the per-frame cap, and any pass of an unknown kind.
    other,
    /// Passes nobody named, by kind.
    render,
    compute,
    copy,
    /// The frame's copy pass: vertices, paints, instances, atlas pages, 3D buffers, deferred textures.
    upload,
    /// The primary target's 2D pass: UI and sprites.
    ui,
    offscreen,
    /// The 2D pass into the post chain's world target.
    world,
    light2d,
    /// The post composite: grade, tonemap, bloom combine.
    resolve,
    bloom,
    dof,
    /// Game post effects (every stage but `frame`).
    post_fx,
    /// The scaling pass ahead of the `final` effects.
    upscale,
    /// The frame stage: snapshot captures, effects, the copy to the drawable.
    frame_fx,
    scene3d,
    /// `scene3d` with the split mode on (`scene_split`): the opaque draws, then the blended draws and billboards.
    scene3d_opaque,
    scene3d_blended,
    shadow,
    occlusion,
    /// The ambient occlusion's passes: the depth prepass, the view depths, the horizon search, the blur along x, the blur along y, the upsample.
    ao_depth,
    ao_view,
    ao_horizon,
    ao_blur_x,
    ao_blur_y,
    ao_up,
    fog_inject,
    fog_integrate,
    /// Environment effects drawn after a scene's main pass: ground fog, rain, water.
    scene_fx,
    /// The MOTION ground fog's bake (`GroundFogEffect`): its shape, detail and lighting drawn once into a world-space target, inside `scene_fx`'s span.
    fog_shape,
    /// The interaction field's step (`env3d.Field3d`, which the ground fog reads): its copy pass and its simulation passes (the crowd's discs draw inside them).
    field_upload,
    field_sim,
};
pub const label_count = std.enums.values(Label).len;

const no_label: u32 = 0xFFFF;
const other_label: u32 = 0xFFFE;

/// One timed pass as the patch reports it (`GkGpuTimingPass`).
pub const Pass = extern struct {
    label: u16,
    /// 0 render, 1 compute, 2 copy, 3 the shared "other" entry.
    kind: u8,
    reserved: u8 = 0,
    ns: u32,
};

/// The name of a reported pass: its label, else its kind's.
pub fn labelOf(pass: Pass) Label {
    if (pass.label < label_count) return @fromBackingInt(@intCast(pass.label));
    return switch (pass.kind) {
        0 => .render,
        1 => .compute,
        2 => .copy,
        else => .other,
    };
}

pub const Row = struct {
    label: Label,
    median_ns: u32,
    p90_ns: u32,
    /// Passes of the label per frame (the mean over the frames that had it) and how many of the window's frames had it.
    per_frame: f32,
    frames: u32,
};

pub const Summary = struct {
    median_ns: u32 = 0,
    p90_ns: u32 = 0,
};

/// The rolling statistics of `window` frames: fixed storage, no allocation. Per label it keeps each frame's summed time and pass count.
pub const Store = struct {
    /// Frames ingested since the store was cleared.
    total: u64 = 0,
    cursor: usize = 0,
    frame_ns: [window]u32 = @splat(0),
    /// Sum of every pass's time, and the frame's span minus it: what ran outside any pass (barriers, blits, idle gaps).
    passes_ns: [window]u32 = @splat(0),
    gap_ns: [window]u32 = @splat(0),
    label_ns: [label_count][window]u32 = @splat(@splat(0)),
    label_n: [label_count][window]u16 = @splat(@splat(0)),
    /// Start-to-start time of consecutive timed frames (a frame's first timestamp to the next one's).
    interval_ns: [window]u32 = @splat(0),
    intervals: u64 = 0,

    pub fn clear(s: *Store) void {
        s.* = .{};
    }

    /// Frames the statistics cover: `window` once full.
    pub fn frames(s: *const Store) usize {
        return @min(s.total, window);
    }

    /// Records one frame: its span from the first to the last timestamp and its passes.
    pub fn ingest(s: *Store, frame: u64, passes: []const Pass) void {
        var sum: [label_count]u64 = @splat(0);
        var count: [label_count]u16 = @splat(0);
        var all: u64 = 0;
        for (passes) |pass| {
            const index = @backingInt(labelOf(pass));
            sum[index] += pass.ns;
            count[index] +|= 1;
            all += pass.ns;
        }
        const at = s.cursor;
        s.frame_ns[at] = clamp(frame);
        s.passes_ns[at] = clamp(all);
        s.gap_ns[at] = clamp(frame -| all);
        for (0..label_count) |i| {
            s.label_ns[i][at] = clamp(sum[i]);
            s.label_n[i][at] = count[i];
        }
        s.cursor = (at + 1) % window;
        s.total += 1;
    }

    pub fn ingestInterval(s: *Store, ns: u64) void {
        s.interval_ns[@intCast(s.intervals % window)] = clamp(ns);
        s.intervals += 1;
    }

    /// Median interval between consecutive timed frames; 0 until there is one.
    pub fn intervalMedian(s: *const Store) u32 {
        const n: usize = @intCast(@min(s.intervals, window));
        if (n == 0) return 0;
        var sorted: [window]u32 = undefined;
        @memcpy(sorted[0..n], s.interval_ns[0..n]);
        return percentiles(sorted[0..n]).median_ns;
    }

    /// The median frame's GPU span over the median interval: near 1 when the GPU is the limit, small when a cap or vsync leaves it idle
    /// (and may let it downclock). 0 without an interval.
    pub fn busy(s: *const Store) f64 {
        const interval = s.intervalMedian();
        if (interval == 0) return 0;
        return @as(f64, @floatFromInt(s.frameSummary().median_ns)) / @as(f64, @floatFromInt(interval));
    }

    fn clamp(v: u64) u32 {
        return @intCast(@min(v, std.math.maxInt(u32)));
    }

    /// Median and p90 of `values[0..frames()]` (the ring is unordered, which a percentile does not mind).
    pub fn summary(s: *const Store, values: *const [window]u32) Summary {
        const n = s.frames();
        if (n == 0) return .{};
        var sorted: [window]u32 = undefined;
        @memcpy(sorted[0..n], values[0..n]);
        return percentiles(sorted[0..n]);
    }

    pub fn frameSummary(s: *const Store) Summary {
        return s.summary(&s.frame_ns);
    }

    pub fn passesSummary(s: *const Store) Summary {
        return s.summary(&s.passes_ns);
    }

    pub fn gapSummary(s: *const Store) Summary {
        return s.summary(&s.gap_ns);
    }

    /// One label's row, over the frames that had at least one pass of it; null when none did.
    pub fn row(s: *const Store, which: Label) ?Row {
        const i = @backingInt(which);
        var sorted: [window]u32 = undefined;
        var n: usize = 0;
        var passes: u64 = 0;
        for (0..s.frames()) |f| {
            if (s.label_n[i][f] == 0) continue;
            sorted[n] = s.label_ns[i][f];
            n += 1;
            passes += s.label_n[i][f];
        }
        if (n == 0) return null;
        const p = percentiles(sorted[0..n]);
        return .{
            .label = which,
            .median_ns = p.median_ns,
            .p90_ns = p.p90_ns,
            .per_frame = @as(f32, @floatFromInt(passes)) / @as(f32, @floatFromInt(n)),
            .frames = @intCast(n),
        };
    }

    /// The labels seen in the window, slowest median first, into `out`; returns how many.
    pub fn ranked(s: *const Store, out: *[label_count]Row) usize {
        var n: usize = 0;
        for (std.enums.values(Label)) |l| {
            if (s.row(l)) |r| {
                out[n] = r;
                n += 1;
            }
        }
        std.mem.sort(Row, out[0..n], {}, slower);
        return n;
    }

    fn slower(_: void, a: Row, b: Row) bool {
        if (a.median_ns != b.median_ns) return a.median_ns > b.median_ns;
        return @backingInt(a.label) < @backingInt(b.label);
    }
};

/// Sorts `values` in place; the median is the upper middle, p90 the nearest rank.
fn percentiles(values: []u32) Summary {
    std.mem.sort(u32, values, {}, std.sort.asc(u32));
    const n = values.len;
    return .{ .median_ns = values[n / 2], .p90_ns = values[@min(n - 1, (n * 90 + 99) / 100 - 1)] };
}

// What the device reports and what the host does with it.

/// Why timing is not running.
pub const Status = enum {
    /// No device attached (`Device.Options.gpu_timing` off, a headless video driver, Metal).
    off,
    on,
    /// The GPU or its queue cannot take timestamps (`reason`).
    unsupported,
    /// Vulkan reported an error reading results (device loss): timing stays off until the next device.
    failed,
};

extern fn GK_GpuTimingInit(device: *sdl.SDL_GPUDevice, slot_count: u32, period_ns: *f64, valid_bits: *u32) c_int;
extern fn GK_GpuTimingBegin(cmd: *sdl.SDL_GPUCommandBuffer, slot: u32) bool;
extern fn GK_GpuTimingAbandon(device: *sdl.SDL_GPUDevice, slot: u32) void;
extern fn GK_GpuTimingLabel(cmd: *sdl.SDL_GPUCommandBuffer, label: u32) u32;
extern fn GK_GpuTimingRead(device: *sdl.SDL_GPUDevice, slot: u32, out: [*]Pass, capacity: u32, count: *u32, dropped: *u32, frame_ns: *u64, start_ticks: *u64) c_int;

/// A one-line SDL log tagged for logcat, like the pipeline cache's.
inline fn log(comptime fmt: []const u8, args: anytype) void {
    // Info only: a hardened build drops it before the text is formatted, so the format does not stay in the binary.
    if (comptime hostlog.harden) return;
    var buf: [320]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "gk gpu timing: " ++ fmt, args) catch buf[0..];
    hostlog.line(.info, "%.*s", .{ @as(c_int, @intCast(text.len)), text.ptr });
}

var device_handle: ?*sdl.SDL_GPUDevice = null;
/// The device `attach` last ran for, whatever came of it: only its owner may `detach` it.
var owner: ?*sdl.SDL_GPUDevice = null;
/// Frame sequence numbers: `frameStart` counts every frame the timing drawer renders, a timed one keeps its number (`pending`), and an
/// interval between frames is only taken between two consecutive numbers, so a frame nobody collected never stretches it.
var frame_seq: u64 = 0;
var last_seq: ?u64 = null;
/// The first timestamp of the frame `last_seq` names, in the queue's masked ticks.
var last_start: u64 = 0;
/// Whether the last `begin` found timing running: a switch off and on starts a new run.
var was_running = false;
var status_now: Status = .off;
var reason_text: []const u8 = "";
var period_ns: f64 = 0;
var valid_bits: u32 = 0;
/// The command buffer carrying the current frame's slot: `label` skips the patch for any other buffer.
var active: ?*sdl.SDL_GPUCommandBuffer = null;
var store: Store = .{};
var lost: u64 = 0;
var dropped_total: u64 = 0;
var warned_overflow = false;

/// Runtime switch (`gk-ctl profile gpu-passes-on|off`). Timing records only while it is on and the device attached it.
pub var enabled: bool = true;
/// Debug mode (`gk-ctl profile gpu-passes-split-on`): the 3D renderer ends and restarts a scene's main pass between its opaque and
/// blended draws so a tiler can time them apart. The split costs a store and a load of the colour and depth targets, so the numbers are
/// approximate and the frame is slower.
pub var scene_split: bool = false;

fn reasonOf(code: c_int) []const u8 {
    return switch (code) {
        1 => "not a Vulkan device",
        2 => "the queue family has no valid timestamp bits",
        4 => "the timestamp period is zero",
        5 => "a query entry point is missing",
        6 => "vkCreateQueryPool failed",
        else => "unexpected result",
    };
}

/// After device creation: asks the Vulkan backend for `slots` query pools. Reports once and stays off when the GPU cannot.
pub fn attach(device: *sdl.SDL_GPUDevice) void {
    if (!vulkan_possible) return;
    detach();
    owner = device;
    var period: f64 = 0;
    var bits: u32 = 0;
    const code = GK_GpuTimingInit(device, slots, &period, &bits);
    if (code != 0) {
        status_now = .unsupported;
        reason_text = reasonOf(code);
        log("off: {s}", .{reason_text});
        return;
    }
    device_handle = device;
    status_now = .on;
    period_ns = period;
    valid_bits = bits;
    log("on: {d} slots, {d:.3} ns per tick, {d} valid bits", .{ slots, period, bits });
}

/// Before `device` is destroyed (its pools go with it). Another device's timing is left alone.
pub fn detachDevice(device: *sdl.SDL_GPUDevice) void {
    if (owner == device) detach();
}

fn detach() void {
    device_handle = null;
    owner = null;
    last_seq = null;
    was_running = false;
    active = null;
    status_now = .off;
    reason_text = "";
    store.clear();
    lost = 0;
    dropped_total = 0;
    warned_overflow = false;
    pending = @splat(null);
}

pub fn status() Status {
    return status_now;
}

/// Whether `begin` would time a frame now.
pub fn running() bool {
    return vulkan_possible and status_now == .on and enabled;
}

/// Slots whose frame was begun and not read yet, with the frame's sequence number.
var pending: [slots]?u64 = @splat(null);

/// Start of every frame the timing drawer renders, timed or not (before `begin`).
pub fn frameStart() void {
    frame_seq += 1;
}

/// Right after acquiring the frame's command buffer, outside any pass: gives it `slot`. False when timing is not running; then nothing
/// is recorded and `collect` has nothing to read.
pub fn begin(cmd: *sdl.SDL_GPUCommandBuffer, slot: usize) bool {
    if (!vulkan_possible) return false;
    // SDL recycles command buffer structs: a pointer left from an earlier frame must never match this one.
    active = null;
    if (!running()) {
        was_running = false;
        return false;
    }
    if (slot >= slots) return false;
    if (!was_running) {
        // A new run (attached, or switched off and on): frames in between were not timed, so no interval reaches back across them.
        was_running = true;
        last_seq = null;
        frame_seq += 2;
    }
    if (!GK_GpuTimingBegin(cmd, @intCast(slot))) return false;
    active = cmd;
    pending[slot] = frame_seq;
    return true;
}

/// The frame `begin` timed was never submitted (the drawer's submit failed): frees the slot in the patch, which otherwise refuses it.
pub fn abandon(slot: usize) void {
    if (!vulkan_possible or slot >= slots) return;
    pending[slot] = null;
    if (device_handle) |device| GK_GpuTimingAbandon(device, @intCast(slot));
}

/// After the frame's submit or cancel: `cmd` is no longer the timed buffer.
pub fn release(cmd: *sdl.SDL_GPUCommandBuffer) void {
    if (active == cmd) active = null;
}

/// Whether a command buffer is still marked as the timed frame buffer (tests: it must be clear between frames).
pub fn hasActive() bool {
    return active != null;
}

/// Names the passes `cmd` begins from now on; returns what to pass to `restore`. Nothing unless `cmd` is the timed frame buffer.
pub fn label(cmd: *sdl.SDL_GPUCommandBuffer, l: Label) u32 {
    if (!vulkan_possible or active != cmd) return no_label;
    return GK_GpuTimingLabel(cmd, @backingInt(l));
}

/// Whether `cmd` is the command buffer carrying this frame's timing slot.
pub fn timed(cmd: *sdl.SDL_GPUCommandBuffer) bool {
    return vulkan_possible and active == cmd;
}

pub fn restore(cmd: *sdl.SDL_GPUCommandBuffer, previous: u32) void {
    if (!vulkan_possible or active != cmd) return;
    _ = GK_GpuTimingLabel(cmd, previous);
}

/// `defer`-able label: `const t = gpu_timing.scope(cmd, .shadow); defer t.end();`.
pub const Scope = struct {
    cmd: *sdl.SDL_GPUCommandBuffer,
    previous: u32,

    pub fn end(t: Scope) void {
        restore(t.cmd, t.previous);
    }
};

pub fn scope(cmd: *sdl.SDL_GPUCommandBuffer, l: Label) Scope {
    return .{ .cmd = cmd, .previous = label(cmd, l) };
}

/// Reads `slot` into the statistics if its frame was timed and its results are there. Call only once the frame's fence has signalled
/// (the drawer does, after its own non-blocking query or its slot-reuse wait): the read itself never waits, and a frame whose results
/// are missing is skipped and counted in `lost`.
pub fn collect(slot: usize) void {
    if (!vulkan_possible or slot >= slots) return;
    const seq = pending[slot] orelse return;
    pending[slot] = null;
    const device = device_handle orelse return;
    var passes: [max_passes]Pass = undefined;
    var count: u32 = 0;
    var dropped: u32 = 0;
    var frame: u64 = 0;
    var start: u64 = 0;
    const result = GK_GpuTimingRead(device, @intCast(slot), &passes, max_passes, &count, &dropped, &frame, &start);
    if (result < 0) {
        status_now = .failed;
        reason_text = "reading the query results failed (device loss)";
        log("off: {s}", .{reason_text});
        return;
    }
    if (result == 0) {
        lost += 1;
        return;
    }
    if (dropped != 0) {
        dropped_total += dropped;
        if (!warned_overflow) {
            warned_overflow = true;
            log("a frame had more than {d} passes: the rest are summed as \"other\"", .{max_passes - 1});
        }
    }
    store.ingest(frame, passes[0..count]);
    noteStart(seq, start);
}

/// The interval between a frame's first timestamp and the previous frame's, only for two consecutive frame numbers. A frame read late
/// (an older number) leaves the reference alone, so the reference only moves forward.
fn noteStart(seq: u64, start: u64) void {
    if (last_seq) |previous| {
        if (seq <= previous) return;
        if (seq == previous + 1) {
            const mask: u64 = if (valid_bits >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(valid_bits)) - 1;
            const ticks = (start -% last_start) & mask;
            const interval = @as(f64, @floatFromInt(ticks)) * period_ns;
            if (interval > 0 and interval < 2e9) store.ingestInterval(@intFromFloat(interval));
        }
    }
    last_seq = seq;
    last_start = start;
}

/// The rolling statistics.
pub fn stats() *const Store {
    return &store;
}

/// Forgets the statistics and the counters (a new measurement).
pub fn resetStats() void {
    last_seq = null;
    store.clear();
    lost = 0;
    dropped_total = 0;
    warned_overflow = false;
}

fn ms(ns: u32) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn writeSummary(w: *std.Io.Writer, name: []const u8, s: Summary) !void {
    try w.print("\"{s}\":{{\"median\":{d:.3},\"p90\":{d:.3}}}", .{ name, ms(s.median_ns), ms(s.p90_ns) });
}

/// The `gpu_timing` and `passes` members of `gk-ctl get gpu`'s object (no braces, no leading comma): the state, the frame's GPU span and
/// the sum of the passes in it (their difference is the gap outside any pass), then the passes slowest first.
pub fn writeJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const s = &store;
    try w.print("\"gpu_timing\":{{\"enabled\":{},\"state\":\"{s}\",\"reason\":\"{s}\",\"scene_split\":{},\"frames\":{d},\"window\":{d},\"lost\":{d},\"dropped_passes\":{d},\"period_ns\":{d:.4},\"valid_bits\":{d},", .{
        enabled,
        @tagName(status_now),
        reason_text,
        scene_split,
        s.frames(),
        window,
        lost,
        dropped_total,
        period_ns,
        valid_bits,
    });
    try writeSummary(w, "frame_ms", s.frameSummary());
    try w.writeAll(",");
    try writeSummary(w, "passes_ms", s.passesSummary());
    try w.writeAll(",");
    try writeSummary(w, "gap_ms", s.gapSummary());
    try w.print(",\"interval_ms\":{d:.3},\"busy\":{d:.3}", .{ ms(s.intervalMedian()), s.busy() });
    try w.writeAll("},\"passes\":[");
    var rows: [label_count]Row = undefined;
    const n = s.ranked(&rows);
    for (rows[0..n], 0..) |r, i| {
        try w.print("{s}{{\"label\":\"{s}\",\"median_ms\":{d:.3},\"p90_ms\":{d:.3},\"count\":{d:.2},\"frames\":{d}}}", .{
            if (i == 0) "" else ",",
            @tagName(r.label),
            ms(r.median_ns),
            ms(r.p90_ns),
            r.per_frame,
            r.frames,
        });
    }
    try w.writeAll("]");
}

// Tests of the pure parts: the store, the label table and the overflow shape.

fn mk(label_id: Label, ns: u32) Pass {
    return .{ .label = @backingInt(label_id), .kind = 0, .ns = ns };
}

test "a pass without a label is named by its kind and the overflow entry is other" {
    try std.testing.expectEqual(Label.render, labelOf(.{ .label = 0xFFFF, .kind = 0, .ns = 1 }));
    try std.testing.expectEqual(Label.compute, labelOf(.{ .label = 0xFFFF, .kind = 1, .ns = 1 }));
    try std.testing.expectEqual(Label.copy, labelOf(.{ .label = 0xFFFF, .kind = 2, .ns = 1 }));
    try std.testing.expectEqual(Label.other, labelOf(.{ .label = 0xFFFE, .kind = 3, .ns = 1 }));
    try std.testing.expectEqual(Label.other, labelOf(.{ .label = 5000, .kind = 9, .ns = 1 }));
    try std.testing.expectEqual(Label.scene3d, labelOf(mk(.scene3d, 1)));
}

test "the table is stable: the ids the patch carries are the enum's" {
    try std.testing.expectEqual(@as(u16, 0), @backingInt(Label.other));
    try std.testing.expect(label_count < 0xFFFE);
    try std.testing.expect(@sizeOf(Pass) == 8);
}

test "median, p90 and the sorted list over a window" {
    var s: Store = .{};
    // 100 frames: scene3d takes 10..109 us, one UI pass of 1 ms, and a shadow pass that only 10 frames have.
    for (0..100) |i| {
        var passes: [3]Pass = .{ mk(.scene3d, @intCast(10_000 + i * 1000)), mk(.ui, 1_000_000), mk(.shadow, 5_000_000) };
        s.ingest(2_000_000 + 10_000 + i * 1000 + 1_000_000 + 5_000_000, if (i % 10 == 0) passes[0..3] else passes[0..2]);
    }
    try std.testing.expectEqual(@as(usize, 100), s.frames());
    const scene = s.row(.scene3d).?;
    try std.testing.expectEqual(@as(u32, 60_000), scene.median_ns);
    try std.testing.expectEqual(@as(u32, 99_000), scene.p90_ns);
    try std.testing.expectEqual(@as(u32, 100), scene.frames);
    try std.testing.expectEqual(@as(f32, 1), scene.per_frame);
    const shadow = s.row(.shadow).?;
    try std.testing.expectEqual(@as(u32, 10), shadow.frames);
    try std.testing.expectEqual(@as(u32, 5_000_000), shadow.median_ns);
    try std.testing.expect(s.row(.ao_horizon) == null);
    var rows: [label_count]Row = undefined;
    const n = s.ranked(&rows);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(Label.shadow, rows[0].label);
    try std.testing.expectEqual(Label.ui, rows[1].label);
    try std.testing.expectEqual(Label.scene3d, rows[2].label);
    // The gap is the frame's span minus its passes: 2 ms every frame (5 ms of shadow only on one frame in ten, which the frame span counted).
    try std.testing.expect(s.gapSummary().median_ns >= 2_000_000);
}

test "the window forgets: only the newest frames count" {
    var s: Store = .{};
    for (0..window) |_| s.ingest(5_000_000, &.{mk(.ui, 5_000_000)});
    try std.testing.expectEqual(@as(u32, 5_000_000), s.row(.ui).?.median_ns);
    for (0..window) |_| s.ingest(1_000_000, &.{mk(.ui, 1_000_000)});
    try std.testing.expectEqual(@as(usize, window), s.frames());
    try std.testing.expectEqual(@as(u32, 1_000_000), s.row(.ui).?.median_ns);
    try std.testing.expectEqual(@as(u32, 1_000_000), s.row(.ui).?.p90_ns);
    try std.testing.expectEqual(@as(u32, 1_000_000), s.frameSummary().median_ns);
}

test "several passes of a label add up in a frame and count per frame" {
    var s: Store = .{};
    s.ingest(9_000_000, &.{ mk(.bloom, 1_000_000), mk(.bloom, 2_000_000), mk(.bloom, 3_000_000), mk(.ui, 1_000_000) });
    const bloom = s.row(.bloom).?;
    try std.testing.expectEqual(@as(u32, 6_000_000), bloom.median_ns);
    try std.testing.expectEqual(@as(f32, 3), bloom.per_frame);
    try std.testing.expectEqual(@as(u32, 7_000_000), s.passesSummary().median_ns);
    try std.testing.expectEqual(@as(u32, 2_000_000), s.gapSummary().median_ns);
}

test "a frame whose passes outlast its span has no negative gap, and huge times saturate" {
    var s: Store = .{};
    s.ingest(1_000, &.{mk(.ui, 5_000)});
    try std.testing.expectEqual(@as(u32, 0), s.gapSummary().median_ns);
    s.ingest(std.math.maxInt(u64), &.{.{ .label = 0xFFFE, .kind = 3, .ns = std.math.maxInt(u32) }});
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), s.row(.other).?.p90_ns);
}

test "an empty store reports nothing and the JSON is well formed" {
    var s: Store = .{};
    try std.testing.expectEqual(@as(u32, 0), s.frameSummary().median_ns);
    var rows: [label_count]Row = undefined;
    try std.testing.expectEqual(@as(usize, 0), s.ranked(&rows));
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{");
    try writeJson(&w);
    try w.writeAll("}");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("passes").?.array.items.len);
    try std.testing.expectEqualStrings("off", parsed.value.object.get("gpu_timing").?.object.get("state").?.string);
}

test "a full frame is a fixed-size record: no allocation to ingest" {
    var s: Store = .{};
    var passes: [max_passes]Pass = undefined;
    for (&passes, 0..) |*p, i| p.* = mk(@fromBackingInt(@intCast(i % label_count)), 1000);
    // The standard testing allocator is never given to the store: ingestion has no allocator to call.
    for (0..3 * window) |_| s.ingest(100_000, &passes);
    try std.testing.expectEqual(@as(usize, window), s.frames());
}

test "the interval between timed frames and the busy share" {
    var s: Store = .{};
    try std.testing.expectEqual(@as(u32, 0), s.intervalMedian());
    try std.testing.expectEqual(@as(f64, 0), s.busy());
    // A 16.6 ms cadence with a 2 ms GPU frame: the GPU is idle most of the time (and may downclock).
    for (0..50) |_| {
        s.ingest(2_000_000, &.{mk(.ui, 2_000_000)});
        s.ingestInterval(16_600_000);
    }
    try std.testing.expectEqual(@as(u32, 16_600_000), s.intervalMedian());
    try std.testing.expect(@abs(s.busy() - 2.0 / 16.6) < 1e-6);
    // The interval window forgets like the others.
    for (0..window) |_| s.ingestInterval(4_000_000);
    try std.testing.expectEqual(@as(u32, 4_000_000), s.intervalMedian());
}

test "an interval is taken only between consecutive frames: a skipped frame, a late read and a toggle never stretch it" {
    const saved_bits, const saved_period = .{ valid_bits, period_ns };
    defer {
        valid_bits = saved_bits;
        period_ns = saved_period;
        resetStats();
        was_running = false;
    }
    valid_bits = 64;
    period_ns = 1.0;
    resetStats();
    const ms_ticks: u64 = 1_000_000;
    // Frames 1, 2, 3 in order: two 1 ms intervals.
    noteStart(1, 1 * ms_ticks);
    noteStart(2, 2 * ms_ticks);
    noteStart(3, 3 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 2), store.intervals);
    // Frame 4 was never collected: 5 has no consecutive predecessor, and 6 is an interval again.
    noteStart(5, 5 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 2), store.intervals);
    noteStart(6, 6 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 3), store.intervals);
    // Frame 8 arrives before 7 (a stall): 8 follows a gap, the late 7 changes nothing, 9 follows 8.
    noteStart(8, 8 * ms_ticks);
    noteStart(7, 7 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 3), store.intervals);
    noteStart(9, 9 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 4), store.intervals);
    // A switch off and on starts a new run: the first frame of it has no reference, and an old frame read after it neither.
    was_running = true;
    last_seq = null;
    frame_seq += 2;
    noteStart(4, 4 * ms_ticks);
    noteStart(frame_seq + 1, 100 * ms_ticks);
    try std.testing.expectEqual(@as(u64, 4), store.intervals);
    // Every interval taken is one frame long, so `busy` reads the real share and not half of it.
    try std.testing.expectEqual(@as(u32, 1_000_000), store.intervalMedian());
    store.ingest(700_000, &.{mk(.ui, 700_000)});
    try std.testing.expect(@abs(store.busy() - 0.7) < 1e-9);
}
