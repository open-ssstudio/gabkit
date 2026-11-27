//! Tests of the mixer's bus inserts and the built-in low-pass and duck (docs/host.md "Bus inserts"). The mixer plays on
//! the calling thread (`initHeadless`, `renderOffline`) except in the threaded tests.
const std = @import("std");
const sdl = @import("sdl");
const audio = @import("../audio.zig");
const scenario = @import("identity_scenario.zig");

const Frame = audio.Frame;
const insert = audio.insert;
const lowpass = audio.defaults.lowpass;
const duck = audio.defaults.duck;
const rate: f32 = audio.sample_rate;

/// A test insert: `frames * gain + offset`, counting its calls and resets.
const Affine = struct {
    pub const Settings = struct { gain: f32 = 1, offset: f32 = 0 };
    pub const State = struct { calls: u32 = 0, resets: u32 = 0 };
    pub fn process(state: *State, settings: Settings, frames: []Frame, _: *const insert.Info) void {
        state.calls += 1;
        for (frames) |*f| {
            f[0] = f[0] * settings.gain + settings.offset;
            f[1] = f[1] * settings.gain + settings.offset;
        }
    }
    pub fn reset(state: *State) void {
        state.resets += 1;
    }
};

fn loadWave(mixer: *audio.Mixer, bus: usize, comptime frames_len: usize, wave: fn (usize) Frame) !audio.ClipId {
    var frames: [frames_len]Frame = undefined;
    for (&frames, 0..) |*f, i| f.* = wave(i);
    return mixer.loadPcm(.{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = audio.sample_rate }, std.mem.sliceAsBytes(&frames), .{ .bus = bus, .max_voices = 4 });
}

/// A looping sine clip of 4,800 frames (0.1 s) holding `cycles` periods, so it is `cycles * 10` Hz and loops without a seam.
fn loadTone(mixer: *audio.Mixer, bus: usize, comptime cycles: usize, comptime amplitude: f32) !audio.ClipId {
    const Wave = struct {
        fn at(i: usize) Frame {
            const s = amplitude * @sin(2 * std.math.pi * @as(f32, @floatFromInt(cycles * i)) / 4800);
            return .{ s, s };
        }
    };
    return loadWave(mixer, bus, 4800, Wave.at);
}

/// The amplitude of the component at `hz` in `frames` (left channel); exact when the window holds whole periods.
fn amplitudeAt(frames: []const Frame, hz: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    for (frames, 0..) |f, i| {
        const phase = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / audio.sample_rate;
        re += f[0] * @cos(phase);
        im += f[0] * @sin(phase);
    }
    return 2 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(frames.len));
}

fn db(ratio: f64) f64 {
    return 20 * std.math.log10(ratio);
}

fn renderAll(mixer: *audio.Mixer, out: []Frame) void {
    mixer.renderOffline(out);
}

test "no inserts: the render is bit-identical to the mixer before inserts existed" {
    // The hash was taken from the same scenario on c1ec31d (main), whose mixer had no inserts.
    const golden: u64 = 0xfbc278a52367351c;
    const base: audio.Options = .{ .clips = 3, .voices = 6, .buses = 3, .streams = 2 };
    try std.testing.expectEqual(golden, try scenario.render(std.testing.allocator, base));
    // Insert buses with nothing on them take the same direct path.
    var enabled = base;
    enabled.insert_buses = 3;
    enabled.max_inserts = 4;
    try std.testing.expectEqual(golden, try scenario.render(std.testing.allocator, enabled));
}

test "a unity insert on every bus leaves the scenario unchanged (fixed gains): voices, steals, stops, streams and their tails" {
    const Setup = struct {
        var unity: [3]insert.Bound(Affine) = undefined;
        fn run(mixer: *audio.Mixer) anyerror!void {
            for (&unity, 0..) |*u, bus| {
                u.* = .init(.{});
                _ = try mixer.addInsert(bus, u.insert(), .{});
            }
        }
    };
    const base: audio.Options = .{ .clips = 3, .voices = 6, .buses = 3, .streams = 2 };
    var enabled = base;
    enabled.insert_buses = 3;
    const allocator = std.testing.allocator;
    const plain = try allocator.alloc(Frame, scenario.total_frames);
    defer allocator.free(plain);
    const routed = try allocator.alloc(Frame, scenario.total_frames);
    defer allocator.free(routed);
    _ = try scenario.renderWith(allocator, base, null, plain, true);
    _ = try scenario.renderWith(allocator, enabled, Setup.run, routed, true);
    var worst: f32 = 0;
    var loudest: f32 = 0;
    for (plain, routed) |a, b| {
        worst = @max(worst, @abs(a[0] - b[0]), @abs(a[1] - b[1]));
        loudest = @max(loudest, @abs(a[0]));
    }
    try std.testing.expect(loudest > 0.3);
    try std.testing.expect(worst < 2e-6);
    for (Setup.unity) |u| try std.testing.expect(u.state.calls > 0);
}

test "low-pass: a high tone is cut by more than 30 dB, a low tone passes within 0.5 dB, two stages cut more" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 2, .voices = 4, .buses = 2, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const high = try loadTone(&mixer, 0, 800, 0.5); // 8 kHz
    const low = try loadTone(&mixer, 0, 20, 0.5); // 200 Hz
    var filter = lowpass.Instance.init(.{ .cutoff_hz = 1000 });
    _ = try mixer.addInsert(0, filter.insert(), .{});
    var settle: [48_000]Frame = undefined;
    var window: [4800]Frame = undefined;

    _ = try mixer.play(high, .{ .volume = 1, .loop = true });
    renderAll(&mixer, &settle);
    renderAll(&mixer, &window);
    const high_cut = -db(amplitudeAt(&window, 8000) / 0.5);
    try std.testing.expect(high_cut > 30);

    // Two stages: steeper.
    filter.set(.stages, 2);
    renderAll(&mixer, &settle);
    renderAll(&mixer, &window);
    try std.testing.expect(-db(amplitudeAt(&window, 8000) / 0.5) > high_cut + 20);

    _ = mixer.stopAll();
    renderAll(&mixer, &settle);
    _ = try mixer.play(low, .{ .volume = 1, .loop = true });
    renderAll(&mixer, &settle);
    renderAll(&mixer, &window);
    try std.testing.expect(@abs(db(amplitudeAt(&window, 200) / 0.5)) < 0.5);
}

test "max_inserts above the cap is an invalid capacity" {
    const ok = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 1, .buses = 1, .insert_buses = 1, .max_inserts = audio.max_inserts_limit });
    var mixer = ok;
    mixer.deinitHeadless();
    try std.testing.expectError(error.InvalidCapacity, audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 1, .buses = 1, .insert_buses = 1, .max_inserts = audio.max_inserts_limit + 1 }));
}

test "low-pass: the second stage holds no stale state while stages is 1" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 20, 0.5); // 200 Hz, well inside the passband: the filter state is large
    var filter = lowpass.Instance.init(.{ .cutoff_hz = 1000, .stages = 2 });
    _ = try mixer.addInsert(0, filter.insert(), .{});
    var settle: [4800]Frame = undefined;
    var window: [4800]Frame = undefined;

    _ = try mixer.play(tone, .{ .volume = 1, .loop = true });
    renderAll(&mixer, &settle);
    // One stage and silence: the stopped voice's fade tail drains and the first stage decays to nothing.
    filter.set(.stages, 1);
    _ = mixer.stopAll();
    renderAll(&mixer, &settle);
    renderAll(&mixer, &settle);
    // Back to two stages on silence: nothing may come out of the second stage's old memory.
    filter.set(.stages, 2);
    renderAll(&mixer, &window);
    var worst: f32 = 0;
    for (window) |f| worst = @max(worst, @max(@abs(f[0]), @abs(f[1])));
    try std.testing.expect(worst < 1e-6);
}

test "low-pass: the cutoff glides over smooth_ms instead of stepping" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 250, 0.5); // 2.5 kHz
    var filter = lowpass.Instance.init(.{ .cutoff_hz = 20_000, .smooth_ms = 30 });
    _ = try mixer.addInsert(0, filter.insert(), .{});
    _ = try mixer.play(tone, .{ .loop = true });
    var out: [4800]Frame = undefined;
    renderAll(&mixer, &out);
    const start = filter.state.ln_cutoff;
    try std.testing.expectApproxEqAbs(@log(@as(f32, 20_000)), start, 1e-4);

    // 10 ms after the change the cutoff is a third of the way (1 - e^(-1/3) = 0.28 of the gap in log Hz), 3 s later it is there.
    filter.set(.cutoff_hz, 300);
    var ten_ms: [480]Frame = undefined;
    renderAll(&mixer, &ten_ms);
    const gap = @log(@as(f32, 300)) - start;
    const moved = (filter.state.ln_cutoff - start) / gap;
    try std.testing.expect(moved > 0.2 and moved < 0.36);
    // The tone is still passing at 1 ms: a jump to 300 Hz would have cut it by 10 dB in that time.
    try std.testing.expect(amplitudeAt(ten_ms[0..48], 2500) > 0.40);
    var three_s: [144_000]Frame = undefined;
    renderAll(&mixer, &three_s);
    try std.testing.expectApproxEqAbs(@log(@as(f32, 300)), filter.state.ln_cutoff, 1e-3);
}

test "low-pass: a sweep up and down makes no step in the signal" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 300, 0.5); // 3 kHz
    var filter = lowpass.Instance.init(.{ .cutoff_hz = 20_000, .smooth_ms = 20 });
    _ = try mixer.addInsert(0, filter.insert(), .{});
    _ = try mixer.play(tone, .{ .loop = true });
    var worst: f32 = 0;
    var last: f32 = 0;
    // The tone's own largest sample-to-sample step is 0.5 * 2 * pi * 3000 / 48000 = 0.196; a low-pass of a sine cannot exceed it.
    const bound = 0.5 * 2 * std.math.pi * 3000 / rate * 1.02;
    for (0..12) |step| {
        filter.set(.cutoff_hz, if (step % 2 == 0) 400 else 18_000);
        var out: [960]Frame = undefined;
        renderAll(&mixer, &out);
        for (out, 0..) |f, i| {
            if (step != 0 or i != 0) worst = @max(worst, @abs(f[0] - last));
            last = f[0];
        }
    }
    try std.testing.expect(worst <= bound);
    try std.testing.expect(worst > 0.05); // the tone really went through
}

fn duckRig(mixer: *audio.Mixer) !struct { music: audio.ClipId, voice: audio.ClipId } {
    return .{
        .music = try loadTone(mixer, 0, 100, 0.5), // 1 kHz
        .voice = try loadTone(mixer, 1, 50, 0.5), // 500 Hz
    };
}

/// Music amplitude (1 kHz) in successive 10 ms windows of `count` windows.
fn musicWindows(mixer: *audio.Mixer, comptime count: usize) [count]f64 {
    var out: [count]f64 = undefined;
    var frames: [480]Frame = undefined;
    for (&out) |*a| {
        renderAll(mixer, &frames);
        a.* = amplitudeAt(&frames, 1000);
    }
    return out;
}

test "duck: the key bus lowers the ducked bus by the depth within the attack time and it recovers within the release" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 2, .voices = 4, .buses = 3, .insert_buses = 2 });
    defer mixer.deinitHeadless();
    const rig = try duckRig(&mixer);
    var ducker = duck.Instance.init(.{ .threshold_db = -30, .depth_db = 12, .attack_ms = 20, .release_ms = 200, .hold_ms = 10 });
    _ = try mixer.addInsert(0, ducker.insert(), .{ .key_bus = 1 });
    _ = try mixer.play(rig.music, .{ .loop = true });
    const quiet = musicWindows(&mixer, 3);
    for (quiet) |a| try std.testing.expectApproxEqAbs(@as(f64, 0.5), a, 1e-3);

    const voice = (try mixer.play(rig.voice, .{ .loop = true })).?;
    const attack = musicWindows(&mixer, 5); // 0-10, 10-20, 20-30, 30-40, 40-50 ms
    // Mid-attack the reduction is partial, after 20 ms (+ a block) it is the full 12 dB and stays.
    try std.testing.expect(-db(attack[0] / 0.5) < 6);
    try std.testing.expect(-db(attack[1] / 0.5) > 3);
    for (attack[2..]) |a| try std.testing.expectApproxEqAbs(@as(f64, 12), -db(a / 0.5), 0.35);

    _ = mixer.stop(voice);
    // Release starts hold_ms (10 ms) + the 3 ms stop fade after the stop, and takes 200 ms: at 60-70 ms it is part-way.
    const release = musicWindows(&mixer, 24);
    try std.testing.expectEqual(@as(f64, 12), @round(-db(release[0] / 0.5)));
    const middle = -db(release[6] / 0.5);
    try std.testing.expect(middle > 5 and middle < 11);
    try std.testing.expectApproxEqAbs(@as(f64, 0), -db(release[23] / 0.5), 0.3);
    // The ducked bus never heard the key itself: music stayed unity before the voice and the voice bus kept its own gain.
    try std.testing.expectEqual(@as(usize, 0), mixer.insertFaults());
}

test "duck: an insert without a key bus never ducks, a quiet key stays below the threshold" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 2, .voices = 4, .buses = 2, .insert_buses = 2 });
    defer mixer.deinitHeadless();
    const rig = try duckRig(&mixer);
    var no_key = duck.Instance.init(.{});
    _ = try mixer.addInsert(0, no_key.insert(), .{});
    _ = try mixer.play(rig.music, .{ .loop = true });
    _ = try mixer.play(rig.voice, .{ .loop = true });
    for (musicWindows(&mixer, 6)) |a| try std.testing.expectApproxEqAbs(@as(f64, 0.5), a, 1e-3);

    // The key bus's fader counts: a voice bus turned down to -60 dB is under the -30 dB threshold.
    var keyed = duck.Instance.init(.{});
    const id = try mixer.addInsert(0, keyed.insert(), .{ .key_bus = 1 });
    _ = try mixer.setBusDb(1, -60);
    _ = musicWindows(&mixer, 6);
    for (musicWindows(&mixer, 6)) |a| try std.testing.expectApproxEqAbs(@as(f64, 0.5), a, 1e-3);
    try mixer.removeInsert(id);
}

test "chain order: order first, then the order added" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1, .max_inserts = 3 });
    defer mixer.deinitHeadless();
    const dc = try loadWave(&mixer, 0, 64, struct {
        fn at(_: usize) Frame {
            return .{ 0.1, 0.1 };
        }
    }.at);
    _ = try mixer.play(dc, .{ .loop = true });
    var out: [256]Frame = undefined;

    // Added scale then offset, equal orders: (0.1 * 2) + 0.25.
    var scale = insert.Bound(Affine).init(.{ .gain = 2 });
    var offset = insert.Bound(Affine).init(.{ .offset = 0.25 });
    const a = try mixer.addInsert(0, scale.insert(), .{});
    const b = try mixer.addInsert(0, offset.insert(), .{});
    renderAll(&mixer, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), out[200][0], 1e-6);

    // Offset first in the list but a higher order: still after the scale.
    try mixer.removeInsert(a);
    try mixer.removeInsert(b);
    renderAll(&mixer, &out);
    try std.testing.expect(mixer.insertRemoved(a) and mixer.insertRemoved(b));
    _ = try mixer.addInsert(0, offset.insert(), .{ .order = 5 });
    _ = try mixer.addInsert(0, scale.insert(), .{ .order = 0 });
    renderAll(&mixer, &out);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), out[200][0], 1e-6);
}

test "chain order: the offset added first runs first when the orders tie" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1, .max_inserts = 3 });
    defer mixer.deinitHeadless();
    const dc = try loadWave(&mixer, 0, 64, struct {
        fn at(_: usize) Frame {
            return .{ 0.1, 0.1 };
        }
    }.at);
    _ = try mixer.play(dc, .{ .loop = true });
    var scale = insert.Bound(Affine).init(.{ .gain = 2 });
    var offset = insert.Bound(Affine).init(.{ .offset = 0.25 });
    _ = try mixer.addInsert(0, offset.insert(), .{});
    _ = try mixer.addInsert(0, scale.insert(), .{});
    var out: [256]Frame = undefined;
    renderAll(&mixer, &out);
    // (0.1 + 0.25) * 2
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), out[200][0], 1e-6);
}

var probe_calls: std.atomic.Value(u32) = .init(0);

fn probeProcess(_: *anyopaque, frames: []Frame, _: *const insert.Info) void {
    _ = probe_calls.fetchAdd(1, .monotonic);
    _ = frames;
}

fn nanProcess(_: *anyopaque, frames: []Frame, _: *const insert.Info) void {
    frames[3][0] = std.math.nan(f32);
    frames[5][1] = std.math.inf(f32);
    frames[9] = .{ -std.math.inf(f32), 1e30 };
}

test "safety: add and remove while playing, with the audio thread's acknowledgement before the memory is free" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counting.allocator();
    var mixer = try audio.Mixer.initHeadless(allocator, .{ .clips = 1, .voices = 2, .buses = 2, .insert_buses = 1, .max_inserts = 2 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 100, 0.5);
    _ = try mixer.play(tone, .{ .loop = true });
    const allocations = counting.allocations;
    const resizes = counting.resize_index;

    const vtable: insert.VTable = .{ .process = probeProcess };
    var memory: [2]u64 = .{ 0, 0 };
    var out: [700]Frame = undefined;

    // Errors for what cannot be added.
    try std.testing.expectError(error.InsertUnavailable, mixer.addInsert(1, .{ .ctx = &memory, .vtable = &vtable }, .{}));
    try std.testing.expectError(error.UnknownBus, mixer.addInsert(2, .{ .ctx = &memory, .vtable = &vtable }, .{}));
    try std.testing.expectError(error.InsertUnavailable, mixer.addInsert(0, .{ .ctx = &memory, .vtable = &vtable }, .{ .key_bus = 1 }));

    const first = try mixer.addInsert(0, .{ .ctx = &memory[0], .vtable = &vtable }, .{});
    const second = try mixer.addInsert(0, .{ .ctx = &memory[1], .vtable = &vtable }, .{});
    try std.testing.expectError(error.InsertCapacity, mixer.addInsert(0, .{ .ctx = &memory, .vtable = &vtable }, .{}));
    probe_calls.store(0, .monotonic);
    renderAll(&mixer, &out);
    try std.testing.expectEqual(@as(u32, 2), probe_calls.load(.monotonic));

    // Removal is a request: the memory is not the game's until the next render has acknowledged it, and the slot stays taken.
    try mixer.removeInsert(first);
    try std.testing.expect(!mixer.insertRemoved(first));
    try std.testing.expectError(error.InsertCapacity, mixer.addInsert(0, .{ .ctx = &memory, .vtable = &vtable }, .{}));
    renderAll(&mixer, &out);
    try std.testing.expect(mixer.insertRemoved(first));
    memory[0] = 0xAAAA_AAAA_AAAA_AAAA;
    probe_calls.store(0, .monotonic);
    renderAll(&mixer, &out);
    try std.testing.expectEqual(@as(u32, 1), probe_calls.load(.monotonic)); // only the second

    // A slot is reusable after the acknowledgement, and the old id is stale for everything.
    const third = try mixer.addInsert(0, .{ .ctx = &memory[0], .vtable = &vtable }, .{});
    try std.testing.expectError(error.UnknownInsert, mixer.removeInsert(first));
    try std.testing.expectError(error.UnknownInsert, mixer.resetInsert(first));
    try std.testing.expect(mixer.insertRemoved(first));
    try mixer.removeInsert(second);
    try mixer.removeInsert(third);
    renderAll(&mixer, &out);
    try std.testing.expect(mixer.insertRemoved(second) and mixer.insertRemoved(third));
    probe_calls.store(0, .monotonic);
    renderAll(&mixer, &out);
    try std.testing.expectEqual(@as(u32, 0), probe_calls.load(.monotonic));
    // The mixer's allocator saw nothing from adding, removing and rendering.
    try std.testing.expectEqual(allocations, counting.allocations);
    try std.testing.expectEqual(resizes, counting.resize_index);
}

test "safety: an insert that writes NaN or infinity is zeroed, counted, and does not reach the next insert or the output" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 100, 0.5);
    _ = try mixer.play(tone, .{ .loop = true });
    var after = insert.Bound(Affine).init(.{ .gain = 1 });
    const vtable: insert.VTable = .{ .process = nanProcess };
    var ctx: u8 = 0;
    _ = try mixer.addInsert(0, .{ .ctx = &ctx, .vtable = &vtable }, .{});
    _ = try mixer.addInsert(0, after.insert(), .{});
    var out: [2048]Frame = undefined;
    renderAll(&mixer, &out);
    for (out) |f| {
        try std.testing.expect(std.math.isFinite(f[0]) and std.math.isFinite(f[1]));
        try std.testing.expect(@abs(f[0]) <= 1 and @abs(f[1]) <= 1);
    }
    try std.testing.expectEqual(@as(usize, 2), mixer.insertFaults()); // two chunks
    try std.testing.expectEqual(@as(f32, 0), out[3][0]);
    try std.testing.expect(out[100][0] != 0);
}

test "reset: the insert's reset runs once on the audio thread and the filter keeps its memory otherwise" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 2, .buses = 1, .insert_buses = 1 });
    defer mixer.deinitHeadless();
    const tone = try loadTone(&mixer, 0, 100, 0.5);
    _ = try mixer.play(tone, .{ .loop = true });
    var counter = insert.Bound(Affine).init(.{});
    var filter = lowpass.Instance.init(.{ .cutoff_hz = 500 });
    const a = try mixer.addInsert(0, counter.insert(), .{});
    const b = try mixer.addInsert(0, filter.insert(), .{});
    var out: [1000]Frame = undefined;
    renderAll(&mixer, &out);
    renderAll(&mixer, &out);
    try std.testing.expectEqual(@as(u32, 0), counter.state.resets);
    try std.testing.expect(filter.state.primed and @abs(filter.state.ic2[0][0]) > 0);

    try mixer.resetInsert(a);
    try mixer.resetInsert(a);
    try mixer.resetInsert(b);
    renderAll(&mixer, &out);
    try std.testing.expectEqual(@as(u32, 1), counter.state.resets);
    // The filter was cleared, then ran one chunk on: it is primed again from the setting.
    try std.testing.expect(filter.state.primed);
    try std.testing.expectApproxEqAbs(@log(@as(f32, 500)), filter.state.ln_cutoff, 1e-4);
}

test "a key bus without inserts is submixed and still reaches the output at its own gain" {
    var mixer = try audio.Mixer.initHeadless(std.testing.allocator, .{ .clips = 1, .voices = 4, .buses = 2, .insert_buses = 2 });
    defer mixer.deinitHeadless();
    var ducker = duck.Instance.init(.{});
    _ = try mixer.addInsert(0, ducker.insert(), .{ .key_bus = 1 });
    const voice_only = try loadTone(&mixer, 1, 50, 0.5);
    _ = try mixer.play(voice_only, .{ .loop = true });
    _ = try mixer.setBusDb(1, -6);
    var out: [4800]Frame = undefined;
    renderAll(&mixer, &out);
    renderAll(&mixer, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), amplitudeAt(&out, 500), 2e-3);
}

test "threaded callback runs inserts while the game thread adds, retunes, resets and removes them" {
    const Consumer = struct {
        mixer: *audio.Mixer,
        done: std.atomic.Value(bool) = .init(false),
        bad: bool = false,
        peak: f32 = 0,

        fn check(self: *@This(), frames: []const Frame) void {
            for (frames) |frame| {
                for (frame) |sample| {
                    if (!std.math.isFinite(sample) or @abs(sample) > 1) self.bad = true;
                    self.peak = @max(self.peak, @abs(sample));
                }
            }
        }

        fn consume(self: *@This()) void {
            var chunk: [300]Frame = undefined;
            while (!self.done.load(.acquire)) {
                self.mixer.renderOffline(&chunk);
                self.check(&chunk);
            }
            var tail: [audio.sample_rate / 10]Frame = undefined;
            self.mixer.renderOffline(&tail);
            self.check(&tail);
        }
    };

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = counting.allocator();
    var mixer: audio.Mixer = try audio.Mixer.initHeadless(allocator, .{ .clips = 2, .voices = 4, .buses = 3, .insert_buses = 2, .max_inserts = 3 });
    defer mixer.deinitHeadless();
    const rig = try duckRig(&mixer);
    _ = try mixer.play(rig.music, .{ .loop = true });
    _ = try mixer.play(rig.voice, .{ .loop = true });
    const allocations = counting.allocations;

    var consumer: Consumer = .{ .mixer = &mixer };
    const thread = try std.Thread.spawn(.{}, Consumer.consume, .{&consumer});
    {
        defer thread.join();
        defer consumer.done.store(true, .release);
        for (0..300) |round| {
            // Heap-like instances that are freed (poisoned) as soon as the audio thread has let go.
            var filter = lowpass.Instance.init(.{ .cutoff_hz = 800 });
            var ducker = duck.Instance.init(.{ .attack_ms = 2, .release_ms = 5, .hold_ms = 1 });
            const f = try mixer.addInsert(0, filter.insert(), .{});
            const d = try mixer.addInsert(0, ducker.insert(), .{ .key_bus = 1, .order = -1 });
            for (0..4) |k| {
                filter.set(.cutoff_hz, if (k % 2 == 0) 300 else 12_000);
                ducker.set(.depth_db, @floatFromInt(3 * k));
                if (k == 2) {
                    try mixer.resetInsert(f);
                    try mixer.resetInsert(d);
                }
                std.Thread.yield() catch {};
            }
            if (round % 3 == 0) _ = try mixer.setBusDb(0, if (round % 2 == 0) -6 else 0);
            try mixer.removeInsert(f);
            try mixer.removeInsert(d);
            while (!mixer.insertRemoved(f) or !mixer.insertRemoved(d)) std.Thread.yield() catch {};
            @memset(std.mem.asBytes(&filter), 0xAA);
            @memset(std.mem.asBytes(&ducker), 0xAA);
        }
    }
    try std.testing.expect(!consumer.bad);
    try std.testing.expect(consumer.peak > 0.1);
    try std.testing.expectEqual(@as(usize, 0), mixer.insertFaults());
    try std.testing.expectEqual(allocations, counting.allocations);
}

test "the built-in inserts import only the public insert API" {
    const allowed = [_][]const u8{ "std", "../insert.zig" };
    inline for (.{ "lowpass.zig", "duck.zig" }) |name| {
        const source = @embedFile("defaults/" ++ name);
        var rest: []const u8 = source;
        while (std.mem.indexOf(u8, rest, "@import(\"")) |at| {
            const from = at + "@import(\"".len;
            const end = std.mem.indexOfScalarPos(u8, rest, from, '"').?;
            const path = rest[from..end];
            var ok = false;
            for (allowed) |a| ok = ok or std.mem.eql(u8, a, path);
            std.testing.expect(ok) catch |err| {
                std.debug.print("{s} imports \"{s}\": only audio/insert.zig and std are allowed\n", .{ name, path });
                return err;
            };
            rest = rest[end..];
        }
    }
}
