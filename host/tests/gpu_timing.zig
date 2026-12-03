//! Per-pass GPU timing on a real Vulkan device (docs/host.md "GPU pass timing"): a lit, shadowed, fogged 3D scene under 2D quads rendered
//! for several frames, then the rolling statistics hold positive times for the passes the frame recorded, the passes add up to no more
//! than the frame's span, nothing allocates once warm, a frame past the per-frame cap folds into "other", and the runtime switch and the
//! split mode do what they say. The device is the first of the process, so it is the hardware GPU when there is one (an offscreen
//! process stops seeing it after about a dozen Vulkan instances).
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const base = @import("scene3d.zig");
const timing = gpu.gpu_timing;

const testing = std.testing;
const size = base.size;
const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };

fn timedDevice() !gpu.Device {
    var device = try base.gpuDeviceWith(.{ .gpu_timing = true });
    if (device.metal or timing.status() != .on) {
        device.deinit();
        sdl.SDL_Quit();
        return error.SkipZigTest;
    }
    return device;
}

fn scene(cube: gpu.MeshId, glass: gpu.MeshId, instances: []gpu.Instance3d, tick: usize) gpu.Scene3d {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 5, 8), Vec3.init(0, 0, 0), Vec3.unit_y);
    instances[0] = .{ .mesh = cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.5, 0), .scale = Vec3.init(30, 1, 30) }) };
    for (instances[1..], 0..) |*inst, i| {
        const x = @as(f32, @floatFromInt(i)) * 1.5 - 3;
        inst.* = .{ .mesh = cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, 0.5 + @as(f32, @floatFromInt(tick % 3)) * 0.01, 0), .scale = Vec3.splat(1) }) };
    }
    // The last one is a blended material: the blended phase of the main pass.
    instances[instances.len - 1].mesh = glass;
    return .{
        .camera = cam,
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.4, -1, -0.3 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } },
        .instances = instances,
        .shadows = .{ .cascades = 2, .sun_resolution = 512, .light_resolution = 256, .max_distance = 30 },
        .fog = .{ .density = 0.05, .noise = .{ .strength = 0 }, .anisotropy = 0, .ambient = 0, .sun_scale = 1, .lights_scale = 1, .history_weight = 0, .quality = .low },
    };
}

const quads = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 4, .y = 4, .w = 40, .h = 40 }, .tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } }};

fn frames(drawer: *gpu.Drawer, target: gpu.Offscreen, cube: gpu.MeshId, glass: gpu.MeshId, instances: []gpu.Instance3d, from: usize, to: usize) !void {
    for (from..to) |t| {
        const layers = [_]gpu.Layer{ .{ .scene3d = scene(cube, glass, instances, t) }, .{ .world = &quads } };
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try drawer.render(target, .{ .layers = &layers });
    }
}

fn frameOne(drawer: *gpu.Drawer, target: gpu.Offscreen, cube: gpu.MeshId, glass: gpu.MeshId, instances: []gpu.Instance3d, tick: usize, fog: bool) !void {
    var sc = scene(cube, glass, instances, tick);
    if (!fog) sc.fog = null;
    const layers = [_]gpu.Layer{ .{ .scene3d = sc }, .{ .world = &quads } };
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    _ = try drawer.render(target, .{ .layers = &layers });
}

const Fixture = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    cube: gpu.MeshId,
    glass: gpu.MeshId,
    instances: [4]gpu.Instance3d = undefined,
    counter: std.testing.FailingAllocator,

    fn init(f: *Fixture) !void {
        f.device = try timedDevice();
        errdefer sdl.SDL_Quit();
        errdefer f.device.deinit();
        f.counter = std.testing.FailingAllocator.init(testing.allocator, .{});
        f.drawer = try gpu.Drawer.init(f.counter.allocator(), f.device, .{ .max_quads = 64, .gpu_timing = true });
        errdefer f.drawer.deinit();
        f.target = try gpu.Offscreen.init(f.device, size, size);
        errdefer f.target.deinit();
        const bytes = try host.shapes.cube(testing.allocator, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
        defer testing.allocator.free(bytes);
        f.cube = try f.drawer.loadMesh(bytes, null);
        const glass_bytes = try host.shapes.cube(testing.allocator, 1, .{ .metallic = 0, .roughness = 1, .alpha_mode = .blend, .base_color = .{ 1, 0, 0, 0.5 } }, &.{});
        defer testing.allocator.free(glass_bytes);
        f.glass = try f.drawer.loadMesh(glass_bytes, null);
    }

    fn deinit(f: *Fixture) void {
        f.target.deinit();
        f.drawer.deinit();
        f.device.deinit();
        sdl.SDL_Quit();
    }
};

fn rowOf(label: timing.Label) ?timing.Row {
    return timing.stats().row(label);
}

test "GPU pass timing: a frame's passes are timed, positive, and add up to no more than the frame" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    timing.enabled = true;
    timing.scene_split = false;
    const fog_ok = f.drawer.fogInfo().state != .unsupported;
    // Warm up so pipelines, volumes and the shadow atlas exist, then start the statistics clean.
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 0, 6);
    try f.drawer.wait();
    const allocations = f.counter.allocations;
    const resizes = f.counter.resize_index;
    const before = timing.stats().total;
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 6, 6 + 40);
    try f.drawer.wait();
    const s = timing.stats();
    // Zero allocation once warm: the timing path adds none (the drawer's own counter saw nothing either).
    try testing.expectEqual(allocations, f.counter.allocations);
    try testing.expectEqual(resizes, f.counter.resize_index);
    try testing.expect(s.total >= before + 30);
    try testing.expect(s.frames() >= 20);

    const scene3d = rowOf(.scene3d) orelse return error.TestUnexpectedResult;
    try testing.expect(scene3d.median_ns > 0);
    try testing.expect(scene3d.frames >= 20);
    try testing.expect((rowOf(.shadow) orelse return error.TestUnexpectedResult).median_ns > 0);
    try testing.expect(rowOf(.ui) != null);
    try testing.expect(rowOf(.upload) != null);
    if (fog_ok) {
        try testing.expect((rowOf(.fog_inject) orelse return error.TestUnexpectedResult).median_ns > 0);
        try testing.expect((rowOf(.fog_integrate) orelse return error.TestUnexpectedResult).median_ns > 0);
    }
    try testing.expect(rowOf(.other) == null);
    // Every pass of every frame is inside that frame's span: no frame in the window has passes that outlast it, so the medians order too.
    const frame = s.frameSummary();
    const passes = s.passesSummary();
    try testing.expect(frame.median_ns > 0);
    try testing.expect(passes.median_ns > 0);
    try testing.expect(passes.median_ns <= frame.median_ns);
    for (0..s.frames()) |i| try testing.expect(s.passes_ns[i] <= s.frame_ns[i]);
    // The list is sorted slowest first and covers only labels that ran.
    var rows: [timing.label_count]timing.Row = undefined;
    const n = s.ranked(&rows);
    try testing.expect(n >= 4);
    for (rows[1..n], 1..) |r, i| try testing.expect(rows[i - 1].median_ns >= r.median_ns);

    // The JSON the control socket answers.
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{");
    try timing.writeJson(&w);
    try w.writeAll("}");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const list = parsed.value.object.get("passes").?.array;
    try testing.expect(list.items.len == n);
    const info = parsed.value.object.get("gpu_timing").?.object;
    try testing.expectEqualStrings("on", info.get("state").?.string);
    // Frames submitted back to back: an interval exists, and the GPU was busy a real share of it.
    try testing.expect(jsonNumber(info.get("interval_ms").?) > 0);
    try testing.expect(jsonNumber(info.get("busy").?) > 0);
    // No command buffer stays marked as the timed one between frames.
    try testing.expect(!timing.hasActive());
}

fn jsonNumber(v: std.json.Value) f64 {
    return switch (v) {
        .float => |x| x,
        .integer => |x| @floatFromInt(x),
        else => 0,
    };
}

test "GPU pass timing: the runtime switch stops recording, and the split mode times the opaque and blended draws apart" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    timing.scene_split = false;
    timing.enabled = true;
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 0, 8);
    try f.drawer.wait();
    const total = timing.stats().total;
    try testing.expect(total > 0);
    timing.enabled = false;
    defer timing.enabled = true;
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 8, 16);
    try f.drawer.wait();
    try testing.expectEqual(total, timing.stats().total);
    // Switched off, no command buffer is marked timed: a recycled one must not take the split or the labels of an older frame.
    try testing.expect(!timing.hasActive());
    timing.enabled = true;

    // Split: a fresh store, so only the split frames count.
    timing.resetStats();
    timing.scene_split = true;
    defer timing.scene_split = false;
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 16, 30);
    try f.drawer.wait();
    try testing.expect(rowOf(.scene3d_opaque) != null);
    try testing.expect(rowOf(.scene3d_blended) != null);
    try testing.expect(rowOf(.scene3d) == null);
}

test "GPU pass timing: a frame with more passes than the cap folds the rest into other, and warns once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    timing.enabled = true;
    timing.scene_split = false;
    var side = try gpu.Offscreen.init(f.device, 32, 32);
    defer side.deinit();
    // 90 offscreen passes over the cap of 63 per frame.
    var layers: [91 * 2]gpu.Layer = undefined;
    var n: usize = 0;
    for (0..90) |_| {
        layers[n] = .{ .offscreen = .{ .target = side, .clear = grey } };
        layers[n + 1] = .{ .world = &quads };
        n += 2;
    }
    layers[n] = .main;
    n += 1;
    timing.resetStats();
    for (0..12) |_| {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try f.drawer.render(f.target, .{ .layers = layers[0..n] });
    }
    try f.drawer.wait();
    const other = rowOf(.other) orelse return error.TestUnexpectedResult;
    try testing.expect(other.median_ns > 0);
    try testing.expectEqual(@as(f32, 1), other.per_frame);
    const offscreen = rowOf(.offscreen) orelse return error.TestUnexpectedResult;
    try testing.expect(offscreen.per_frame >= timing.max_passes - 3);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try timing.writeJson(&w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"dropped_passes\":0") == null);
}

test "GPU pass timing: a second drawer on the same device never touches the timing slots or the statistics" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    timing.enabled = true;
    timing.scene_split = false;
    var other = try gpu.Drawer.init(testing.allocator, f.device, .{ .max_quads = 64 });
    defer other.deinit();
    try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 0, 6);
    try f.drawer.wait();
    timing.resetStats();
    // The owner's frames are stored; a tool panel's or an offscreen render's, begun between them on the same device, are not.
    var other_instances: [4]gpu.Instance3d = undefined;
    var side = try gpu.Offscreen.init(f.device, size, size);
    defer side.deinit();
    const other_cube = blk: {
        const bytes = try host.shapes.cube(testing.allocator, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
        defer testing.allocator.free(bytes);
        break :blk try other.loadMesh(bytes, null);
    };
    for (0..10) |t| {
        try frames(&f.drawer, f.target, f.cube, f.glass, &f.instances, 6 + t, 7 + t);
        const layers = [_]gpu.Layer{ .{ .scene3d = scene(other_cube, other_cube, &other_instances, t) }, .{ .world = &quads } };
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        _ = try other.render(side, .{ .layers = &layers });
    }
    try f.drawer.wait();
    try other.wait();
    try testing.expectEqual(@as(u64, 10), timing.stats().total);
    // Every stored frame is the owner's: its passes (the 3D scene and the one 2D layer) and no more.
    try testing.expect(rowOf(.scene3d).?.frames == 10);
    try testing.expect(!timing.hasActive());
    try testing.expect(timing.stats().frameSummary().median_ns > 0);
}

test "GPU pass timing: splitting a scene's pass changes no pixel" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    timing.enabled = true;
    defer timing.scene_split = false;
    var plain: [size * size * 4]u8 = undefined;
    var split: [size * size * 4]u8 = undefined;
    timing.scene_split = false;
    try frameOne(&f.drawer, f.target, f.cube, f.glass, &f.instances, 4, false);
    try frameOne(&f.drawer, f.target, f.cube, f.glass, &f.instances, 4, false);
    try f.drawer.wait();
    try f.target.readRgba(&plain);
    timing.scene_split = true;
    try frameOne(&f.drawer, f.target, f.cube, f.glass, &f.instances, 4, false);
    try f.drawer.wait();
    try f.target.readRgba(&split);
    try testing.expectEqualSlices(u8, &plain, &split);
    try testing.expect(rowOf(.scene3d_blended) != null);
}
