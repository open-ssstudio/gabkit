//! render-bench: GPU render benchmark shell. One frame = update, draw (timed), GPU wait (timed), present.
const std = @import("std");
const builtin = @import("builtin");
const rl = @import("rl");
const log = @import("log.zig");
const gfx = @import("gfx.zig");
const stats = @import("stats.zig");
const scenes_mod = @import("scenes.zig");

const scenes = scenes_mod.scenes;
const is_android = builtin.abi.isAndroid();
const window_s = 2.0;

// Static: the sample series are ~1 MiB each, far too large for a stack.
var win: stats.Frame = .{}; // 2 s window
var step: stats.Frame = .{}; // current scene phase
var hud: [4]stats.Summary = @splat(.{});
var hud_phase: scenes_mod.Phase = .{ .id = 0 };

fn now() f64 {
    return rl.GetTime();
}

fn logWindow(scene: []const u8, phase: scenes_mod.Phase, method: gfx.Method) void {
    const u = win.upd.summarize();
    const d = win.draw.summarize();
    const g = win.gpu.summarize();
    const f = win.frame.summarize();
    if (f.n == 0) return;
    hud = .{ u, d, g, f };
    hud_phase = phase;
    const fps: f32 = if (f.avg > 0) 1000.0 / f.avg else 0;
    log.print(
        "2s [{s} phase={d}] frames={d} fps={d:.1} | upd {d:.3}/{d:.3} | draw {d:.3}/{d:.3} | gpu[{s}] {d:.3}/{d:.3} | frame {d:.3}/{d:.3} ms (avg/p95)",
        .{ scene, phase.id, f.n, fps, u.avg, u.p95, d.avg, d.p95, method.name(), g.avg, g.p95, f.avg, f.p95 },
    );
    win.reset();
}

fn logStep(scene: []const u8, phase: scenes_mod.Phase, method: gfx.Method) void {
    const d = step.draw.summarize();
    const g = step.gpu.summarize();
    const f = step.frame.summarize();
    if (f.n == 0) return;
    const units: f32 = @floatFromInt(@max(phase.units, 1));
    log.print(
        "STEP {s} phase={d} units={d}: frames={d} (dropped {d}) gpu[{s}] avg={d:.3} p95={d:.3} ms => {d:.3} ms/unit | draw avg={d:.3} | frame avg={d:.3} p95={d:.3} ms",
        .{ scene, phase.id, phase.units, f.n, f.dropped, method.name(), g.avg, g.p95, g.avg / units, d.avg, f.avg, f.p95 },
    );
    step.reset();
}

fn drawHud(w: f32, h: f32, scene_name: []const u8, method: gfx.Method) void {
    const size: c_int = @intFromFloat(@max(14.0, w / 42.0));
    const line: c_int = size + @divTrunc(size, 4);
    const x: c_int = @intFromFloat(w / 54.0);
    var y: c_int = if (is_android) @intFromFloat(h / 22.0) else 6;
    const pad: c_int = @divTrunc(size, 3);
    rl.DrawRectangle(x - pad, y - pad, @intFromFloat(w * 0.62), line * 5 + pad, .{ .r = 0, .g = 0, .b = 0, .a = 150 });
    hudLine(&y, x, size, line, "{s}  phase {d}  {d:.0}x{d:.0}", .{ scene_name, hud_phase.id, w, h });
    hudLine(&y, x, size, line, "upd   {d:.2} / {d:.2}", .{ hud[0].avg, hud[0].p95 });
    hudLine(&y, x, size, line, "draw  {d:.2} / {d:.2}", .{ hud[1].avg, hud[1].p95 });
    hudLine(&y, x, size, line, "gpu   {d:.2} / {d:.2}  [{s}]", .{ hud[2].avg, hud[2].p95, if (method == .query) "query" else "finish" });
    hudLine(&y, x, size, line, "frame {d:.2} / {d:.2}  {d:.0} fps", .{ hud[3].avg, hud[3].p95, if (hud[3].avg > 0) 1000.0 / hud[3].avg else 0 });
}

fn hudLine(y: *c_int, x: c_int, size: c_int, line: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [160]u8 = undefined;
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch buf[0 .. buf.len - 1];
    buf[s.len] = 0;
    rl.DrawText(@ptrCast(&buf), x, y.*, size, .{ .r = 255, .g = 255, .b = 80, .a = 255 });
    y.* += line;
}

const Options = struct {
    start_scene: usize = 0,
    shots: bool = false,
    hud: bool = true,
};

var scene_stats: stats.Frame = .{}; // post-warm-up samples of the current scene
var summaries: [scenes.len]struct { valid: bool = false, draw: stats.Summary = .{}, gpu: stats.Summary = .{}, frame: stats.Summary = .{} } = @splat(.{});

fn leaveScene(i: usize, phase: scenes_mod.Phase, method: gfx.Method) void {
    logStep(scenes[i].name, phase, method);
    logWindow(scenes[i].name, phase, method);
    summaries[i] = .{ .valid = true, .draw = scene_stats.draw.summarize(), .gpu = scene_stats.gpu.summarize(), .frame = scene_stats.frame.summarize() };
    scene_stats.reset();
}

fn logSummary(method: gfx.Method) void {
    log.print("==== SUMMARY (ms avg/p95; gpu via {s}; scene warm-up excluded) ====", .{method.name()});
    for (scenes, 0..) |sc, i| {
        const m = summaries[i];
        if (!m.valid) continue;
        const fps: f32 = if (m.frame.avg > 0) 1000.0 / m.frame.avg else 0;
        log.print("  {d} {s}: gpu {d:.2}/{d:.2} | draw {d:.2}/{d:.2} | frame {d:.2}/{d:.2} | {d:.1} fps", .{ i, sc.name, m.gpu.avg, m.gpu.p95, m.draw.avg, m.draw.p95, m.frame.avg, m.frame.p95, fps });
    }
    log.print("==== END SUMMARY ====", .{});
}

fn takeShot(idx: usize, name: []const u8, w: c_int, h: c_int) void {
    _ = rl.MakeDirectory("artifacts/shots");
    var buf: [128]u8 = undefined;
    const n = std.fmt.bufPrint(buf[0 .. buf.len - 1], "artifacts/shots/{d}_{s}.png", .{ idx, name }) catch return;
    for (n) |*c| if (c.* == ' ') {
        c.* = '_';
    };
    buf[n.len] = 0;
    const px = rl.rlReadScreenPixels(w, h);
    if (px == null) return;
    const img = rl.Image{ .data = px, .width = w, .height = h, .mipmaps = 1, .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8 };
    const ok = rl.ExportImage(img, @ptrCast(&buf));
    rl.MemFree(px);
    log.print("screenshot {s}: {s}", .{ buf[0..n.len], if (ok) "ok" else "FAILED" });
}

fn run(o: Options) void {
    rl.InitWindow(if (is_android) 0 else 540, if (is_android) 0 else 1080, "rbench"); // 0x0 on Android = native surface size
    defer rl.CloseWindow();

    const sw = rl.GetScreenWidth();
    const sh = rl.GetScreenHeight();
    const rw = rl.GetRenderWidth();
    const rh = rl.GetRenderHeight();
    log.print("surface (screen) {d}x{d}, render {d}x{d}", .{ sw, sh, rw, rh });
    gfx.logContext();
    _ = gfx.disableVsync();
    // SetTargetFPS stays at its default (0 = uncapped).
    var gpu = gfx.GpuTimer.init(now);

    const w: f32 = @floatFromInt(rw);
    const h: f32 = @floatFromInt(rh);
    for (scenes) |s| s.init(w, h);

    var cur: usize = @min(o.start_scene, scenes.len - 1);
    var scene_t0 = now();
    var phase = scenes[cur].phase(0);
    var win_t0 = scene_t0;
    var last_swap = scene_t0;
    var prev_touch = false;
    var gpu_out: [8]f32 = undefined;
    var shot_done = false;

    log.print("{d} scenes, start at {d}; each runs for its duration, a tap advances", .{ scenes.len, cur });
    if (scenes[cur].enter) |f| f();
    log.print("scene {d}: {s}", .{ cur, scenes[cur].name });

    while (!rl.WindowShouldClose()) {
        // ---- input: tap advances the scene; scenes also end on their own
        const touching = rl.GetTouchPointCount() > 0;
        const tapped = rl.IsMouseButtonPressed(rl.MOUSE_BUTTON_LEFT) or (touching and !prev_touch);
        prev_touch = touching;
        if (tapped or now() - scene_t0 >= scenes[cur].duration) {
            leaveScene(cur, phase, gpu.method);
            cur += 1;
            if (cur == scenes.len) {
                cur = 0;
                logSummary(gpu.method);
                if (o.shots) break;
            }
            scene_t0 = now();
            win_t0 = scene_t0;
            last_swap = scene_t0;
            hud = @splat(.{});
            phase = scenes[cur].phase(0);
            shot_done = false;
            if (scenes[cur].enter) |f| f();
            log.print("scene {d}: {s}", .{ cur, scenes[cur].name });
        }
        const sc = scenes[cur];

        // ---- update (CPU)
        const ts_u0 = now();
        const t = ts_u0 - scene_t0;
        const p = sc.phase(t);
        if (p.id != phase.id) {
            logStep(sc.name, phase, gpu.method);
            logWindow(sc.name, phase, gpu.method);
            phase = p;
            win_t0 = ts_u0;
        }
        sc.update(t);
        const ts_u1 = now();

        // ---- draw (CPU) + GPU
        rl.BeginDrawing();
        const ts_d0 = now();
        gpu.beginFrame();
        sc.draw(t, w, h);
        rl.rlDrawRenderBatchActive();
        const ts_d1 = now();
        const ng = gpu.endFrame(&gpu_out);
        if (o.shots and !shot_done and t >= @min(2.5, sc.duration * 0.5)) {
            shot_done = true;
            takeShot(cur, sc.name, rw, rh);
        }
        if (o.hud) drawHud(w, h, sc.name, gpu.method); // after the measured region, flushed by EndDrawing
        rl.EndDrawing();
        const swapped = now();

        // ---- record
        const upd_ms: f32 = @floatCast((ts_u1 - ts_u0) * 1000.0);
        const draw_ms: f32 = @floatCast((ts_d1 - ts_d0) * 1000.0);
        const frame_ms: f32 = @floatCast((swapped - last_swap) * 1000.0);
        last_swap = swapped;
        win.upd.add(upd_ms);
        win.draw.add(draw_ms);
        win.frame.add(frame_ms);
        step.upd.add(upd_ms);
        step.draw.add(draw_ms);
        step.frame.add(frame_ms);
        const measured = t >= sc.warmup;
        if (measured) {
            scene_stats.draw.add(draw_ms);
            scene_stats.frame.add(frame_ms);
        }
        for (gpu_out[0..ng]) |g| {
            win.gpu.add(g);
            step.gpu.add(g);
            if (measured) scene_stats.gpu.add(g);
        }

        if (swapped - win_t0 >= window_s) {
            logWindow(sc.name, phase, gpu.method);
            win_t0 = swapped;
        }
    }
}

extern fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

/// Android has no argv: `adb shell setprop debug.rbench.scene N` picks the start scene,
/// `setprop debug.rbench.hud 0` hides the harness overlay.
fn androidOptions() Options {
    var o: Options = .{};
    var buf: [96]u8 = undefined;
    @memset(&buf, 0);
    if (__system_property_get("debug.rbench.scene", &buf) > 0) {
        o.start_scene = std.fmt.parseInt(usize, std.mem.sliceTo(&buf, 0), 10) catch 0;
    }
    @memset(&buf, 0);
    if (__system_property_get("debug.rbench.hud", &buf) > 0) o.hud = !std.mem.eql(u8, std.mem.sliceTo(&buf, 0), "0");
    return o;
}

fn androidMain(argc: c_int, argv: [*c][*c]u8) callconv(.c) c_int {
    _ = argc;
    _ = argv;
    run(androidOptions());
    return 0;
}

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;

/// raylib's Android platform declares `__wrap_fopen`, which calls `__real_fopen`; that pair only resolves under the
/// linker's --wrap=fopen. We do not wrap, so supply the real symbol and keep the .so free of unresolved imports.
fn realFopen(path: [*:0]const u8, mode: [*:0]const u8) callconv(.c) ?*anyopaque {
    return fopen(path, mode);
}

comptime {
    if (is_android) {
        @export(&androidMain, .{ .name = "main" });
        @export(&realFopen, .{ .name = "__real_fopen" });
    }
}

/// Desktop flags: `--scene N`, `--shots` (one PNG per scene into artifacts/shots/, then exit after one loop), `--nohud`.
pub fn main(init: std.process.Init.Minimal) void {
    var o: Options = .{};
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--shots")) o.shots = true;
        if (std.mem.eql(u8, a, "--nohud")) o.hud = false;
        if (std.mem.eql(u8, a, "--scene")) {
            if (it.next()) |v| o.start_scene = std.fmt.parseInt(usize, v, 10) catch 0;
        }
    }
    run(o);
}
