//! GPU tests of the interaction field's crowd splat and landing poof (docs/3d.md "Interaction field (G3-5a)"): they run the real passes on the
//! test device (lavapipe in CI) and read the state texture back (RGBA16F, so alpha, which the debug view hides, can be checked).
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const field = @import("../../src/env3d/field3d.zig");
const rig = @import("rig.zig");
const testing = std.testing;

const res = 128;
const dt = 1.0 / 60.0;

/// The tools of one field test: a drawer and an offscreen target, and the readback of a field's state.
const Lab = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,

    fn init(a: std.mem.Allocator) !*Lab {
        var device = try rig.gpuDevice();
        errdefer sdl.SDL_Quit();
        errdefer device.deinit();
        const l = try a.create(Lab);
        errdefer a.destroy(l);
        l.device = device;
        l.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 64 });
        errdefer l.drawer.deinit();
        l.target = try gpu.Offscreen.init(device, 16, 16);
        return l;
    }

    fn deinit(l: *Lab, a: std.mem.Allocator) void {
        l.drawer.wait() catch {};
        l.target.deinit();
        l.drawer.deinit();
        l.device.deinit();
        sdl.SDL_Quit();
        a.destroy(l);
    }

    /// One frame that carries only the field's layer.
    fn step(l: *Lab, f: *field.Field) !void {
        const layers = [_]gpu.Layer{f.layer()};
        _ = try l.drawer.render(l.target, .{ .layers = &layers });
    }

    /// The newest state (R carved, G and B velocity, A reserved).
    fn state(l: *Lab, f: *field.Field, out: []f32) !void {
        try l.drawer.wait();
        const texture = f.texture();
        const bytes = texture.width * texture.height * 8;
        const transfer = try l.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(l.device.handle, transfer);
        const cmd = try l.device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_DownloadFromGPUTexture(pass, &.{ .texture = texture.handle, .w = texture.width, .h = texture.height, .d = 1 }, &.{ .transfer_buffer = transfer });
        sdl.SDL_EndGPUCopyPass(pass);
        const fence = l.device.submitFenced(cmd) orelse return error.GpuSubmit;
        defer sdl.SDL_ReleaseGPUFence(l.device.handle, fence);
        if (!l.device.waitFence(fence)) return error.GpuWait;
        const raw = sdl.SDL_MapGPUTransferBuffer(l.device.handle, transfer, false) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(l.device.handle, transfer);
        const halves: [*]const u16 = @ptrCast(@alignCast(raw));
        for (out, 0..) |*v, i| v.* = @floatCast(@as(f16, @bitCast(halves[i])));
    }
};

/// The state's texel under world (x, z) in the window `r`, as four floats.
fn texel(out: []const f32, r: [4]f32, size: f32, x: f32, z: f32) [4]f32 {
    const side = std.math.sqrt(out.len / 4);
    const scale = @as(f32, @floatFromInt(side)) / size;
    const i: usize = @intFromFloat(@floor((x - r[0]) * scale));
    const j: usize = @intFromFloat(@floor((z - r[1]) * scale));
    return out[(j * side + i) * 4 ..][0..4].*;
}

const cols = 14;
const rows = 12;
const count = cols * rows;
const spacing = 1.6;

test "rim refill keeps real time at dense and maximum refill rates" {
    const frame_dt: f32 = 1.0 / 30.0;
    for ([_]u32{ 256, 1024 }) |resolution| {
        var core = field.Core.init(.{ .size = 24, .resolution = resolution, .params = .denseBank() });
        core.begin(.{ 0, 0 }, frame_dt);
        try testing.expectEqual(@as(u32, 1), core.step.substeps);
        try testing.expectEqual(frame_dt, core.step.dt);
    }
    var fast: field.Params = .denseBank();
    fast.rim_refill = 5;
    var core = field.Core.init(.{ .size = 24, .resolution = 1024, .params = fast });
    core.begin(.{ 0, 0 }, frame_dt);
    try testing.expectEqual(@as(u32, 2), core.step.substeps);
    try testing.expectEqual(frame_dt / 2, core.step.dt);

    fast.rim_refill = 50;
    core = field.Core.init(.{ .size = 24, .resolution = 256, .params = fast });
    core.begin(.{ 0, 0 }, frame_dt);
    try testing.expectEqual(field.max_substeps, core.step.substeps);
    try testing.expectApproxEqAbs(frame_dt, core.step.dt * @as(f32, @floatFromInt(core.step.substeps)), 1e-6);
}

const refill_burst: field.Burst = .{
    .center = .{ 0, 0 },
    .radius = 0.52,
    .reach = 1.45,
    .life = 0.27,
    .speed = 4.8,
    .width = 0.28,
    // Without a pile, only the refill adds noise to the otherwise symmetric forcing.
    .spin = 0.45,
};

test "a dense bank burst opens quickly and refills from an uneven rim before the centre" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    const world_size = 24;
    const config: field.Config = .{ .size = world_size, .resolution = res, .params = .denseBank() };
    var f = try field.Field.init(a, &l.drawer, config);
    defer {
        l.drawer.wait() catch {};
        f.deinit();
    }
    var fixed = try field.Field.init(a, &l.drawer, config);
    defer {
        l.drawer.wait() catch {};
        fixed.deinit();
    }
    const out = try a.alloc(f32, res * res * 4);
    defer a.free(out);
    const control = try a.alloc(f32, res * res * 4);
    defer a.free(control);
    var rim_closed: ?f32 = null;
    var centre_closed: ?f32 = null;
    var uneven: f32 = 0;
    for (0..110) |i| {
        // Scroll the window twice while probing the same world-space hole.
        f.begin(if (i < 26) .{ 0, 0 } else if (i < 42) .{ 0.6, -0.4 } else .{ 0, 0 }, dt);
        fixed.begin(.{ 0, 0 }, dt);
        if (i == 0) {
            f.burst(refill_burst);
            fixed.burst(refill_burst);
        }
        try l.step(&f);
        if (i <= 42) try l.step(&fixed);
        if (i < 14 or i % 2 != 0) continue;
        try l.state(&f, out);
        const check_scrolled = i == 32 or i == 42;
        if (check_scrolled) try l.state(&fixed, control);
        const centre = texel(out, f.rect(), world_size, 0, 0)[0];
        var ring: f32 = 0;
        var least: f32 = 1;
        var most: f32 = 0;
        const probes = 16;
        for (0..probes) |k| {
            const angle = std.math.tau * @as(f32, @floatFromInt(k)) / probes;
            const x = 1.25 * @cos(angle);
            const z = 1.25 * @sin(angle);
            const v = texel(out, f.rect(), world_size, x, z)[0];
            if (check_scrolled) try testing.expectApproxEqAbs(texel(control, fixed.rect(), world_size, x, z)[0], v, 0.015);
            ring += v / probes;
            // The four rotated texel centres are equidistant from the burst, including on an even grid.
            if (k % 4 == 0) {
                const half_texel = @as(f32, world_size) / (2.0 * res);
                const symmetric = [_][2]f32{
                    .{ 1.25, half_texel },   .{ -half_texel, 1.25 },
                    .{ -1.25, -half_texel }, .{ half_texel, -1.25 },
                };
                const probe = symmetric[k / 4];
                const rotated = texel(out, f.rect(), world_size, probe[0], probe[1])[0];
                least = @min(least, rotated);
                most = @max(most, rotated);
            }
        }
        const t = @as(f32, @floatFromInt(i + 1)) * dt;
        if (i == 14) {
            std.debug.print("dense burst at {d:.2}s: centre {d:.2}, rim {d:.2}\n", .{ t, centre, ring });
            try testing.expect(centre > 0.9 and ring > 0.55);
        } else if (i > 20) {
            uneven = @max(uneven, most - least);
            if (rim_closed == null and ring < 0.2) rim_closed = t;
            if (centre_closed == null and centre < 0.2) centre_closed = t;
        }
    }
    std.debug.print("dense burst closed: rim {?d:.2}s, centre {?d:.2}s, rim variation {d:.2}\n", .{ rim_closed, centre_closed, uneven });
    const rim_time = rim_closed orelse return error.RimDidNotRefill;
    const centre_time = centre_closed orelse return error.CentreDidNotRefill;
    try testing.expect(centre_time - rim_time >= 0.25 and uneven > 0.12);
    try testing.expect(centre_time - 0.27 >= 1 and centre_time - 0.27 <= 1.5);
}

const CloseTimes = struct { rim: f32, centre: f32 };

fn refillCloseTimes(l: *Lab, resolution: u32, fps: u32) !CloseTimes {
    const world_size = 24;
    const a = testing.allocator;
    var f = try field.Field.init(a, &l.drawer, .{ .size = world_size, .resolution = resolution, .params = .denseBank() });
    defer {
        l.drawer.wait() catch {};
        f.deinit();
    }
    const out = try a.alloc(f32, resolution * resolution * 4);
    defer a.free(out);
    const frame_dt = 1.0 / @as(f32, @floatFromInt(fps));
    var rim_closed: ?f32 = null;
    for (0..4 * fps) |i| {
        const t = @as(f32, @floatFromInt(i + 1)) * frame_dt;
        f.begin(.{ 0, 0 }, frame_dt);
        // A stationary stamp gives both grids the same world-space opening without a moving burst front.
        if (t < 0.25) f.disc(.{ .center = .{ 0, 0 }, .radius = 1.95, .softness = 0.18 });
        try l.step(&f);
        // Sample the same 30 Hz instants at either frame rate after the stamp is removed.
        if (t < 0.4 or (i + 1) % (fps / 30) != 0) continue;
        try l.state(&f, out);
        const r = f.rect();
        var ring: f32 = 0;
        for (0..16) |k| {
            const angle = std.math.tau * @as(f32, @floatFromInt(k)) / 16.0;
            ring += texel(out, r, world_size, 1.25 * @cos(angle), 1.25 * @sin(angle))[0] / 16.0;
        }
        const centre = texel(out, r, world_size, 0, 0)[0];
        if (t < 0.41) try testing.expect(ring > 0.2 and centre > 0.8);
        if (rim_closed == null and ring < 0.2) rim_closed = t;
        if (centre < 0.2) return .{ .rim = rim_closed orelse return error.RimDidNotRefill, .centre = t };
    }
    return error.CentreDidNotRefill;
}

test "dense rim and centre refill at the same pace across resolutions and frame rates" {
    const l = try Lab.init(testing.allocator);
    defer l.deinit(testing.allocator);
    var earliest: CloseTimes = .{ .rim = 4, .centre = 4 };
    var latest: CloseTimes = .{ .rim = 0, .centre = 0 };
    for ([_]u32{ 128, 512 }) |resolution| {
        for ([_]u32{ 30, 60 }) |fps| {
            const result = try refillCloseTimes(l, resolution, fps);
            std.debug.print("refill {d} at {d} fps: rim {d:.3}s, centre {d:.3}s\n", .{ resolution, fps, result.rim, result.centre });
            earliest = .{ .rim = @min(earliest.rim, result.rim), .centre = @min(earliest.centre, result.centre) };
            latest = .{ .rim = @max(latest.rim, result.rim), .centre = @max(latest.centre, result.centre) };
        }
    }
    // Differences of up to two readback ticks are tolerated, across the entire matrix.
    try testing.expectApproxEqAbs(earliest.rim, latest.rim, 0.085);
    try testing.expectApproxEqAbs(earliest.centre, latest.centre, 0.085);
}

/// A 14 x 12 grid of points 1.6 m apart (168: well past the 64 stamps) around the origin.
fn grid(out: *[count][2]f32) void {
    for (out, 0..) |*p, i| p.* = .{ (@as(f32, @floatFromInt(i % cols)) - 6.5) * spacing, (@as(f32, @floatFromInt(i / cols)) - 5.5) * spacing };
}

test "a crowd beyond the 64 stamps carves texels under its points, leaves the gaps, and never writes alpha" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    var f = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 256 });
    defer {
        l.drawer.wait() catch {};
        f.deinit();
    }
    try testing.expect(f.stats().crowd_enabled);
    var pts: [count][2]f32 = undefined;
    grid(&pts);
    for (0..30) |_| {
        f.begin(.{ 0, 0 }, dt);
        f.crowd(&pts, 0.3, 1);
        try l.step(&f);
    }
    const st = f.stats();
    try testing.expectEqual(@as(u32, count), st.crowd_points);
    try testing.expectEqual(@as(u32, 0), st.crowd_dropped);
    try testing.expectEqual(@as(u32, 0), st.stamps);
    const out = try a.alloc(f32, res * res * 4);
    defer a.free(out);
    try l.state(&f, out);
    // Every point's texel is mostly carved; the middle of a gap (1.13 m from each of four points) is not.
    var carved: usize = 0;
    for (pts) |p| {
        const t = texel(out, f.rect(), 24, p[0], p[1]);
        if (t[0] > 0.6) carved += 1;
    }
    try testing.expectEqual(@as(usize, count), carved);
    var gap_max: f32 = -1;
    for (0..cols - 1) |i| {
        for (0..rows - 1) |j| {
            const t = texel(out, f.rect(), 24, (@as(f32, @floatFromInt(i)) - 6) * spacing, (@as(f32, @floatFromInt(j)) - 5) * spacing);
            gap_max = @max(gap_max, t[0]);
        }
    }
    try testing.expect(gap_max < 0.3);
    // Alpha is reserved: not one texel of the whole window has it written.
    var alpha: f32 = 0;
    for (0..res * res) |i| alpha = @max(alpha, @abs(out[i * 4 + 3]));
    try testing.expectEqual(@as(f32, 0), alpha);
    // Everything is finite and within the sim's clamps.
    for (out) |v| try testing.expect(std.math.isFinite(v) and @abs(v) <= 1.0001);
}

test "a moving crowd stirs the flow along its motion and a standing one does not add any" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    var pts: [count][2]f32 = undefined;
    var prev: [count][2]f32 = undefined;
    grid(&pts);
    // Walking toward +x at 4 m/s: the previous position is 4 / 60 m behind.
    for (pts, &prev) |p, *q| q.* = .{ p[0] - 4.0 * dt, p[1] };
    const out = try a.alloc(f32, res * res * 4);
    defer a.free(out);
    var mean: [2]f32 = undefined;
    for ([2]bool{ true, false }) |moving| {
        var lab_field = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 256, .params = .{ .refill = 0.2 } });
        defer {
            l.drawer.wait() catch {};
            lab_field.deinit();
        }
        for (0..20) |_| {
            lab_field.begin(.{ 0, 0 }, dt);
            if (moving) lab_field.crowdMoving(&pts, &prev, 0.35, 1) else lab_field.crowd(&pts, 0.35, 1);
            try l.step(&lab_field);
        }
        try l.state(&lab_field, out);
        var sum: [2]f32 = .{ 0, 0 };
        for (pts) |p| {
            const t = texel(out, lab_field.rect(), 24, p[0], p[1]);
            sum[0] += t[1];
            sum[1] += @abs(t[2]);
        }
        var alpha: f32 = 0;
        for (0..res * res) |i| alpha = @max(alpha, @abs(out[i * 4 + 3]));
        try testing.expectEqual(@as(f32, 0), alpha);
        for (out) |v| try testing.expect(std.math.isFinite(v));
        // The speed stays under the sim's own clamp.
        for (0..res * res) |i| try testing.expect(@abs(out[i * 4 + 1]) <= 0.5001 and @abs(out[i * 4 + 2]) <= 0.5001);
        if (moving) mean = .{ sum[0] / count, sum[1] / count } else {
            // A standing crowd carves; its mean flow along x is far below the walking one's.
            try testing.expect(mean[0] > 0.02);
            try testing.expect(@abs(sum[0] / count) < mean[0] * 0.25);
        }
    }
}

test "standing crowdMoving points preserve pre-existing flow" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    var plain = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 16 });
    defer plain.deinit();
    var standing = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 16 });
    defer standing.deinit();
    defer l.drawer.wait() catch {};
    const pts = [_][2]f32{ .{ -1, 0 }, .{ 0, 0 }, .{ 1, 0 } };
    for ([_]*field.Field{ &plain, &standing }) |f| {
        for (0..6) |_| {
            f.begin(.{ 0, 0 }, dt);
            f.capsule(.{ .from = .{ -2, 0 }, .to = .{ 2, 0 }, .radius = 0.6 });
            try l.step(f);
        }
        f.begin(.{ 0, 0 }, dt);
        if (f == &standing) f.crowdMoving(&pts, &pts, 0.4, 1);
        try l.step(f);
    }
    try testing.expectEqual(@as(u32, pts.len), standing.stats().crowd_points);
    const one = try a.alloc(f32, res * res * 4);
    defer a.free(one);
    const two = try a.alloc(f32, res * res * 4);
    defer a.free(two);
    try l.state(&plain, one);
    try l.state(&standing, two);
    for (pts) |p2| {
        const ref = texel(one, plain.rect(), 24, p2[0], p2[1]);
        const test_texel = texel(two, standing.rect(), 24, p2[0], p2[1]);
        try testing.expect(@abs(ref[1]) > 0.001);
        try testing.expectEqualSlices(f32, ref[1..3], test_texel[1..3]);
    }
}

test "crowd staging OOM leaves the regular field usable" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const a = failing.allocator();
    const l = try Lab.init(testing.allocator);
    defer l.deinit(testing.allocator);
    failing.fail_index = failing.alloc_index;
    var f = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 16 });
    defer f.deinit();
    defer l.drawer.wait() catch {};
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(failing.has_induced_failure);
    try testing.expect(!f.stats().crowd_enabled);
    try testing.expectEqual(@as(u64, 1), f.stats().crowd_failed);
    f.begin(.{ 0, 0 }, dt);
    f.disc(.{ .center = .{ 0, 0 } });
    try l.step(&f);
    try testing.expectEqual(@as(u64, 1), f.stats().steps);
}

test "warm crowd frames in flight allocate no memory or GPU buffers and never request SDL cycling" {
    // The public counters cannot see new backing buffers SDL might allocate internally.
    const source = @embedFile("../../src/env3d/field3d.zig");
    for ([_][]const u8{ "SDL_MapGPUTransferBuffer(", "SDL_UploadToGPUBuffer(" }) |call| {
        var lines = std.mem.splitScalar(u8, source, '\n');
        var calls: usize = 0;
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, call) == null) continue;
            try testing.expect(std.mem.indexOf(u8, line, ", false)") != null);
            calls += 1;
        }
        try testing.expectEqual(@as(usize, 1), calls);
    }
    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    const a = counter.allocator();
    const l = try Lab.init(a);
    defer l.deinit(a);
    var f = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 256 });
    defer f.deinit();
    defer l.drawer.wait() catch {};
    var pts: [count][2]f32 = undefined;
    var prev: [count][2]f32 = undefined;
    grid(&pts);
    for (pts, &prev) |p2, *q| q.* = .{ p2[0] - dt, p2[1] };
    const CheckSlot = struct {
        fn reserve(owner: *anyopaque, drawer: *const gpu.Drawer, frame_slot: usize) gpu.hook.Error!void {
            const f_check: *field.Field = @ptrCast(@alignCast(owner));
            try f_check.layer().external.vtable.reserve_frame.?(owner, drawer, frame_slot);
            testing.expectEqual(@as(?usize, frame_slot), f_check.crowd_staged) catch @panic("crowd not staged for the frame slot");
        }
    };
    var layer = f.layer();
    var vtable = layer.external.vtable.*;
    vtable.reserve_frame = CheckSlot.reserve;
    layer.external.vtable = &vtable;
    const layers = [_]gpu.Layer{layer};

    const slots = gpu.Drawer.frame_slot_count;
    // Submit through every slot several times without a readback or a wait on the whole drawer.
    for (0..4 * slots) |n| {
        try testing.expectEqual(n % slots, l.drawer.next_slot);
        const before = gpu.gpu_counters.*;
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        f.begin(.{ 0, 0 }, dt);
        f.crowdMoving(&pts, &prev, 0.35, 1);
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try l.drawer.render(l.target, .{ .layers = &layers });
        }
        try testing.expectEqual(@as(u32, count), f.stats().crowd_points);
        try testing.expectEqual(@as(u64, 0), f.stats().crowd_failed);
        if (n < slots) continue;
        try testing.expectEqual(allocations, counter.allocations);
        try testing.expectEqual(resizes, counter.resize_index);
        try testing.expectEqual(before.violations, gpu.gpu_counters.violations);
        try testing.expectEqual(before.textures_created, gpu.gpu_counters.textures_created);
        try testing.expectEqual(before.buffers_created, gpu.gpu_counters.buffers_created);
    }
    var other = try gpu.Drawer.init(a, l.device, .{ .max_quads = 64 });
    defer other.deinit();
    f.begin(.{ 0, 0 }, dt);
    f.crowdMoving(&pts, &prev, 0.35, 1);
    try testing.expectError(error.EffectUnavailable, other.render(l.target, .{ .layers = &layers }));
}

test "no crowd capacity creates nothing and leaves the field exactly as it was" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    var plain = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res });
    defer {
        l.drawer.wait() catch {};
        plain.deinit();
    }
    var armed = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res, .crowd_capacity = 64 });
    defer {
        l.drawer.wait() catch {};
        armed.deinit();
    }
    try testing.expect(plain.crowd_gpu == null and !plain.stats().crowd_enabled);
    try testing.expect(armed.crowd_gpu != null);
    // A crowd call on the field without one is counted and harmless.
    var pts: [count][2]f32 = undefined;
    grid(&pts);
    const one = try a.alloc(f32, res * res * 4);
    defer a.free(one);
    const two = try a.alloc(f32, res * res * 4);
    defer a.free(two);
    for (0..25) |n| {
        for ([2]*field.Field{ &plain, &armed }) |f| {
            f.begin(.{ 0, 0 }, dt);
            f.disc(.{ .center = .{ 2, 1 }, .radius = 1.5 });
            f.capsule(.{ .from = .{ -3, 0 }, .to = .{ -3 + 0.1 * @as(f32, @floatFromInt(n)), 0 }, .radius = 0.6 });
            f.burst(.{ .center = .{ 0, -4 }, .life = 0.3 });
            if (f == &plain) f.crowd(&pts, 0.3, 1);
            try l.step(f);
        }
    }
    try testing.expectEqual(@as(u32, count), plain.stats().crowd_dropped);
    try testing.expectEqual(@as(u32, 0), plain.stats().crowd_points);
    try l.state(&plain, one);
    try l.state(&armed, two);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one), std.mem.sliceAsBytes(two));
}

test "a landing poof heaps fog up at the rim; without a pile the ring is what it was" {
    const a = testing.allocator;
    const l = try Lab.init(a);
    defer l.deinit(a);
    const out = try a.alloc(f32, res * res * 4);
    defer a.free(out);
    var lowest: [2]f32 = undefined;
    for ([2]f32{ 0, 0.6 }, 0..) |pile, k| {
        var f = try field.Field.init(a, &l.drawer, .{ .size = 24, .resolution = res });
        defer {
            l.drawer.wait() catch {};
            f.deinit();
        }
        var min_r: f32 = 0;
        for (0..24) |n| {
            f.begin(.{ 0, 0 }, dt);
            if (n == 0) {
                var b = field.Core.poofBurst(.{ 0, 0 }, 0.6, 8);
                b.pile = pile;
                f.burst(b);
            }
            try l.step(&f);
            try l.state(&f, out);
            for (0..res * res) |i| min_r = @min(min_r, out[i * 4]);
        }
        lowest[k] = min_r;
    }
    // Both piled something (the shove of the ring); the poof piles clearly more, and never past the sim's -1.
    try testing.expect(lowest[1] < lowest[0] - 0.05);
    try testing.expect(lowest[1] >= -1.0001);
}
