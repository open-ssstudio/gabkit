//! The interaction field's step on a real GPU (GKIT-102.1): its time per pass and a scripted run whose state a change can be compared
//! against bit for bit. The window, resolution and stamp mix follow a horde game (a 58 m window at 256 x 256, a hero disc and capsule, many
//! small wake capsules, a few discs and bursts, a crowd splat).
//!
//!   zig build field-bench -- [--stamps N] [--crowd N] [--dt S] [--frames N] [--rim X] [--res N]
//!       time `field_sim` (median and p90 over the frames, a pass per substep) with N stamps a step (default 40) and N crowd points
//!       (`--still`: standing points, which only carve, instead of moving ones)
//!   zig build field-bench -- --script FILE [--every K]   (K defaults to 5)
//!       run the scripted scenarios (every stamp kind, rim refill on and off, a scrolling window, hitch frames with several substeps)
//!       and write one hash line per frame to FILE, plus the raw RGBA16F state of every Kth frame to FILE.states
//!   zig build field-bench -- --diff A B
//!       compare two `.states` files: texels that differ and the largest absolute difference
//!
//! Timing needs the device's timestamp patch and the machine's bench lock (`~/ws/bin/gk-bench-lock`). Desktop times are not Mali times.
const std = @import("std");
const host = @import("gk_host");
const env3d = @import("gk_env3d");
const gpu = host.gpu;
const sdl = host.sdl;

const Rng = struct {
    s: u64,

    fn next(r: *Rng) f32 {
        r.s +%= 0x9e3779b97f4a7c15;
        var z = r.s;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        return @as(f32, @floatFromInt(z >> 40)) / 16777216.0;
    }

    fn range(r: *Rng, lo: f32, hi: f32) f32 {
        return lo + (hi - lo) * r.next();
    }
};

/// One scenario of the script.
const Scenario = struct {
    name: []const u8,
    rim_refill: f32,
    /// The hero walks (the window scrolls) instead of standing.
    walk: bool,
    /// Frame seconds, cycled; a long one makes several substeps.
    dts: []const f32,
    stamps: u32,
    crowd: u32,
    frames: u32 = 70,
};

const scenarios = [_]Scenario{
    .{ .name = "legacy refill, standing", .rim_refill = 0, .walk = false, .dts = &.{ 1.0 / 60.0, 1.0 / 30.0, 0.1 }, .stamps = 30, .crowd = 120 },
    .{ .name = "rim refill, scrolling", .rim_refill = 1.85, .walk = true, .dts = &.{ 1.0 / 30.0, 1.0 / 60.0, 0.08 }, .stamps = 40, .crowd = 200 },
    .{ .name = "rim refill, 64 stamps, hitches", .rim_refill = 2.2, .walk = true, .dts = &.{ 0.1, 1.0 / 30.0 }, .stamps = 64, .crowd = 0 },
    .{ .name = "rim refill, few stamps", .rim_refill = 1.85, .walk = false, .dts = &.{ 1.0 / 30.0 }, .stamps = 3, .crowd = 0 },
};

const Runner = struct {
    a: std.mem.Allocator,
    device: gpu.Device,
    drawer: *gpu.Drawer,
    target: gpu.Offscreen,

    fn step(r: *Runner, f: *env3d.Field3d) !void {
        const layers = [_]gpu.Layer{f.layer()};
        _ = try r.drawer.render(r.target, .{ .layers = &layers });
    }

    /// The newest state as raw RGBA16F bytes.
    fn state(r: *Runner, f: *env3d.Field3d, out: []u8) !void {
        try r.drawer.wait();
        const texture = f.texture();
        const bytes = texture.width * texture.height * 8;
        const transfer = try r.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(r.device.handle, transfer);
        const cmd = try r.device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_DownloadFromGPUTexture(pass, &.{ .texture = texture.handle, .w = texture.width, .h = texture.height, .d = 1 }, &.{ .transfer_buffer = transfer });
        sdl.SDL_EndGPUCopyPass(pass);
        const fence = r.device.submitFenced(cmd) orelse return error.GpuSubmit;
        defer sdl.SDL_ReleaseGPUFence(r.device.handle, fence);
        if (!r.device.waitFence(fence)) return error.GpuWait;
        const raw = sdl.SDL_MapGPUTransferBuffer(r.device.handle, transfer, false) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(r.device.handle, transfer);
        @memcpy(out[0..bytes], @as([*]const u8, @ptrCast(raw))[0..bytes]);
    }
};

/// The stamps of frame `i`, the same for every run: a hero disc and capsule, glows, wake capsules around the hero, a few
/// discs and now and then a burst. Positions come from a per-frame seed, so a scenario is a pure function of its index.
fn frameStamps(f: *env3d.Field3d, s: Scenario, i: u32, hero: [2]f32, previous: [2]f32) void {
    var rng: Rng = .{ .s = 0x5eed0000 + i };
    if (s.stamps > 0) f.disc(.{ .center = hero, .radius = 2.1, .strength = 1, .softness = 0.82 });
    if (s.stamps > 1) f.capsule(.{ .from = previous, .to = hero, .radius = 0.9, .strength = 0.79 });
    if (s.stamps > 2 and i % 17 == 3) {
        f.burst(.{ .center = .{ hero[0] + rng.range(-6, 6), hero[1] + rng.range(-6, 6) }, .radius = 1.7, .reach = 0.4 + 0.2 * rng.next(), .life = 0.5, .pile = 0.5 * rng.next(), .spin = if (i % 2 == 0) 0.45 else -0.3, .speed = 3.5, .width = 0.7 });
    }
    if (s.stamps > 2 and i % 29 == 5) {
        f.poof(.{ hero[0] + rng.range(-8, 8), hero[1] + rng.range(-8, 8) }, 0.5, 4);
    }
    var k: u32 = 0;
    while (f.core.count < s.stamps and k < 200) : (k += 1) {
        const angle = rng.range(0, std.math.tau);
        const dist = 22 * @sqrt(rng.next());
        const at: [2]f32 = .{ hero[0] + dist * @cos(angle), hero[1] + dist * @sin(angle) };
        if (k % 11 == 7) {
            f.disc(.{ .center = at, .radius = rng.range(1.0, 2.5), .strength = 0.88, .softness = 0.57 });
        } else {
            const step_len = rng.range(0, 0.3);
            const heading = rng.range(0, std.math.tau);
            f.capsule(.{ .from = .{ at[0] - step_len * @cos(heading), at[1] - step_len * @sin(heading) }, .to = at, .radius = 0.62, .strength = 0.26 });
        }
    }
}

fn heroAt(s: Scenario, t: f32) [2]f32 {
    if (!s.walk) return .{ 0.3, -0.2 };
    return .{ 9 * @cos(t * 0.55), 7 * @sin(t * 0.8) + 1.5 * t };
}

fn makeField(r: *Runner, resolution: u32, rim: f32, crowd: u32) !env3d.Field3d {
    return env3d.Field3d.init(r.a, r.drawer, .{
        .size = 58,
        .resolution = resolution,
        .crowd_capacity = @max(crowd, 1),
        .params = .{ .refill = 0.24, .vorticity = 1.1, .crowd_carve_scale = 0.16, .rim_refill = rim },
    });
}

/// A crowd of points that drift and are a frame behind in `before`.
fn crowdPoints(i: u32, centre: [2]f32, now: [][2]f32, before: [][2]f32) void {
    var seed: Rng = .{ .s = 0xc0ffee };
    for (now, before) |*p, *q| {
        const angle = seed.range(0, std.math.tau);
        const dist = 24 * @sqrt(seed.next());
        const speed = seed.range(0.5, 2.5);
        const t0 = @as(f32, @floatFromInt(i)) / 30.0;
        const heading = seed.range(0, std.math.tau);
        const base: [2]f32 = .{ centre[0] + dist * @cos(angle), centre[1] + dist * @sin(angle) };
        p.* = .{ base[0] + speed * t0 * @cos(heading) * 0.2, base[1] + speed * t0 * @sin(heading) * 0.2 };
        q.* = .{ p[0] - speed * @cos(heading) / 30.0, p[1] - speed * @sin(heading) / 30.0 };
    }
}

fn fnv(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| h = (h ^ b) *% 0x100000001b3;
    return h;
}

fn runScript(r: *Runner, io: std.Io, out_path: []const u8, every: u32, resolution: u32) !void {
    const a = r.a;
    var hashes: std.ArrayList(u8) = .empty;
    defer hashes.deinit(a);
    var states: std.ArrayList(u8) = .empty;
    defer states.deinit(a);
    const state = try a.alloc(u8, resolution * resolution * 8);
    defer a.free(state);
    for (scenarios, 0..) |s, si| {
        var f = try makeField(r, resolution, s.rim_refill, s.crowd);
        defer {
            r.drawer.wait() catch {};
            f.deinit();
        }
        const now = try a.alloc([2]f32, s.crowd);
        defer a.free(now);
        const before = try a.alloc([2]f32, s.crowd);
        defer a.free(before);
        var t: f32 = 0;
        var previous = heroAt(s, 0);
        for (0..s.frames) |fi| {
            const i: u32 = @intCast(fi);
            const dt = s.dts[i % s.dts.len];
            t += dt;
            const here = heroAt(s, t);
            f.begin(here, dt);
            frameStamps(&f, s, i, here, previous);
            crowdPoints(i, here, now, before);
            if (now.len > 0) f.crowdMoving(now, before, 0.33, 0.42);
            previous = here;
            try r.step(&f);
            try r.state(&f, state);
            const st = f.stats();
            try hashes.print(a, "{d} {d} {x:0>16} stamps {d} substeps {d}\n", .{ si, i, fnv(state), st.stamps, st.substeps });
            if (i % every == 0) try states.appendSlice(a, state);
        }
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = hashes.items });
    const states_path = try std.fmt.allocPrint(a, "{s}.states", .{out_path});
    defer a.free(states_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = states_path, .data = states.items });
    std.debug.print("field-bench: {d} frames hashed to {s}, states to {s}\n", .{ std.mem.count(u8, hashes.items, "\n"), out_path, states_path });
}

fn diffStates(a: std.mem.Allocator, io: std.Io, pa: []const u8, pb: []const u8) !void {
    const x = try std.Io.Dir.cwd().readFileAlloc(io, pa, a, .limited(1 << 31));
    defer a.free(x);
    const y = try std.Io.Dir.cwd().readFileAlloc(io, pb, a, .limited(1 << 31));
    defer a.free(y);
    if (x.len != y.len) {
        std.debug.print("field-bench: sizes differ ({d} and {d} bytes)\n", .{ x.len, y.len });
        return error.Mismatch;
    }
    const hx = std.mem.bytesAsSlice(u16, x);
    const hy = std.mem.bytesAsSlice(u16, y);
    var differ: usize = 0;
    var worst: f32 = 0;
    var nan: usize = 0;
    for (hx, hy) |p, q| {
        const fx: f32 = @floatCast(@as(f16, @bitCast(p)));
        const fy: f32 = @floatCast(@as(f16, @bitCast(q)));
        if (std.math.isNan(fx) or std.math.isNan(fy)) nan += 1;
        if (p == q) continue;
        differ += 1;
        worst = @max(worst, @abs(fx - fy));
    }
    std.debug.print("field-bench: {d} of {d} values differ, largest difference {d}, NaNs {d}\n", .{ differ, hx.len, worst, nan });
    if (differ != 0) return error.Mismatch;
}

fn runBench(r: *Runner, resolution: u32, stamps: u32, crowd: u32, still: bool, dt: f32, frames: u32, rim: f32) !void {
    const a = r.a;
    const s: Scenario = .{ .name = "bench", .rim_refill = rim, .walk = true, .dts = &.{dt}, .stamps = stamps, .crowd = crowd };
    var f = try makeField(r, resolution, rim, crowd);
    defer {
        r.drawer.wait() catch {};
        f.deinit();
    }
    const now = try a.alloc([2]f32, crowd);
    defer a.free(now);
    const before = try a.alloc([2]f32, crowd);
    defer a.free(before);
    var t: f32 = 0;
    var previous = heroAt(s, 0);
    var substeps: u32 = 0;
    var sent: u32 = 0;
    for (0..frames + 40) |fi| {
        const i: u32 = @intCast(fi);
        t += dt;
        const here = heroAt(s, t);
        f.begin(here, dt);
        frameStamps(&f, s, i, here, previous);
        crowdPoints(i, here, now, before);
        if (now.len > 0 and still) f.crowd(now, 0.33, 0.42) else if (now.len > 0) f.crowdMoving(now, before, 0.33, 0.42);
        previous = here;
        try r.step(&f);
        try r.drawer.wait();
        substeps = f.stats().substeps;
        sent = f.stats().stamps;
    }
    // Let the last frames' timestamps be read back.
    for (0..4) |_| {
        const layers = [_]gpu.Layer{};
        _ = try r.drawer.render(r.target, .{ .layers = &layers });
        try r.drawer.wait();
    }
    const timing = gpu.gpu_timing;
    if (!timing.running()) {
        std.debug.print("field-bench: GPU timing is not running\n", .{});
        return error.NoTiming;
    }
    const sim = timing.stats().row(.field_sim) orelse return error.NoPass;
    const upload = timing.stats().row(.field_upload);
    std.debug.print(
        "field-bench: {s} {d}x{d}, stamps {d} (sent {d}), crowd {d}, dt {d:.4}, {d} substeps\n  field_sim: median {d:.3} ms, p90 {d:.3} ms for {d:.1} passes a frame ({d:.3} ms a pass), {d} frames\n",
        .{
            std.mem.span(r.device.name()),                                 resolution,                                 resolution,                    stamps, sent, crowd, dt, substeps,
            @as(f64, @floatFromInt(sim.median_ns)) / 1e6,                  @as(f64, @floatFromInt(sim.p90_ns)) / 1e6,  sim.per_frame,
            @as(f64, @floatFromInt(sim.median_ns)) / 1e6 / sim.per_frame,  sim.frames,
        },
    );
    if (upload) |u| std.debug.print("  field_upload: median {d:.3} ms\n", .{@as(f64, @floatFromInt(u.median_ns)) / 1e6});
}

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("field-bench: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const a = init.gpa;
    var stamps: u32 = 40;
    var crowd: u32 = 0;
    var still = false;
    var dt: f32 = 1.0 / 30.0;
    var frames: u32 = 120;
    var rim: f32 = 1.85;
    var resolution: u32 = 256;
    var every: u32 = 5;
    var script: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--diff")) {
            if (i + 2 >= args.len) return error.InvalidArguments;
            return diffStates(a, init.io, args[i + 1], args[i + 2]);
        }
        if (std.mem.eql(u8, arg, "--still")) {
            still = true;
            continue;
        }
        if (i + 1 >= args.len) return error.InvalidArguments;
        i += 1;
        const v = args[i];
        if (std.mem.eql(u8, arg, "--stamps")) stamps = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg, "--crowd")) crowd = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg, "--dt")) dt = try std.fmt.parseFloat(f32, v) else if (std.mem.eql(u8, arg, "--frames")) frames = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg, "--rim")) rim = try std.fmt.parseFloat(f32, v) else if (std.mem.eql(u8, arg, "--res")) resolution = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg, "--every")) every = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg, "--script")) script = v else return error.InvalidArguments;
    }
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    const timed = script == null;
    var device = try gpu.Device.initWith(.{ .gpu_timing = timed });
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 64, .gpu_timing = timed });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, 16, 16);
    defer target.deinit();
    var runner: Runner = .{ .a = a, .device = device, .drawer = &drawer, .target = target };
    if (script) |path| return runScript(&runner, init.io, path, every, resolution);
    try runBench(&runner, resolution, stamps, crowd, still, dt, frames, rim);
}
