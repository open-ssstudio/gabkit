//! Scene-only PNG captures for the scene editor and agent commands.
const std = @import("std");
const CommandError = @import("command-error.zig").CommandError;
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const model = @import("model.zig");
const nav = @import("navigation.zig");
const stage_mod = @import("stage.zig");

const gpu = host.gpu;
const sdl = host.sdl;
const A = std.mem.Allocator;
const Stage = stage_mod.Stage;
const Visual = stage_mod.Visual;
const V = g3.Vec3;

pub const Preset = enum { perspective, front, side, top, iso };

pub const Camera = struct {
    preset: ?Preset = null,
    /// Degrees, in the same orbit convention as Navigation.
    yaw: ?f32 = null,
    pitch: ?f32 = null,
    distance: ?f32 = null,
    eye: ?[3]f32 = null,
    target: ?[3]f32 = null,
};

pub const Shot = struct {
    path: []const u8,
    camera: ?Camera = null,
    size: [2]u32 = .{ 800, 600 },
};

pub const Turntable = struct {
    ref: []const u8,
    path: []const u8,
    views: u32 = 8,
    clip: ?[]const u8 = null,
    times: []const f32 = &.{},
};

const turntable_cell = [2]u32{ 320, 240 };
const label_height: u32 = 32;
const max_pixels: usize = 32 * 1024 * 1024;
const max_views: u32 = 32;
const max_times: usize = 16;

/// Apply the camera to the editor's persistent navigation state.
pub fn pose(w: anytype, args: Camera) !void {
    if (w.model.mode != .@"3d") return CommandError.UnsupportedMode;
    var next = w.stage.navigation;
    try applyCamera(&next, args, .@"3d");
    w.stage.navigation = next;
}

/// Capture the visible scene without panels, grid, gizmos, or editor selection highlighting.
pub fn shot(w: anytype, args: Shot) !void {
    if (args.path.len == 0 or !validSize(args.size)) return CommandError.InvalidArg;
    if (w.model.mode != .@"3d" and args.camera != null) return CommandError.UnsupportedMode;

    const a = w.stage.a;
    var render_stage = try RenderStage.init(a, &w.stage, args.size, true);
    defer render_stage.deinit();
    if (args.camera) |camera| try applyCamera(&render_stage.stage.navigation, camera, render_stage.stage.mode);

    var scene_model = w.model;
    scene_model.selection = null;
    var target = try gpu.Offscreen.init(w.drawer.device, args.size[0], args.size[1]);
    defer target.deinit();
    try renderStage(&w.drawer, &render_stage.stage, &scene_model, args.size, &target);
    try writeTargetPng(a, w.catalog.io, &target, args.path);
}

/// Render an isolated asset or object over an orbit and optional animation-time rows.
pub fn turntable(w: anytype, args: Turntable) !void {
    if (args.ref.len == 0 or args.path.len == 0 or args.views == 0 or args.views > max_views or args.times.len > max_times)
        return CommandError.InvalidArg;
    if (w.model.mode != .@"3d") return CommandError.UnsupportedMode;
    for (args.times) |time| if (!std.math.isFinite(time) or time < 0) return CommandError.InvalidArg;
    if (args.clip) |clip| if (clip.len == 0) return CommandError.InvalidArg;

    const object_id: ?model.Id = w.resolveObject(args.ref) catch |err| switch (err) {
        CommandError.NoSuchObject => null,
        else => return err,
    };
    const a = w.stage.a;
    const views: usize = @intCast(args.views);
    const rows_count: usize = if (args.times.len == 0) 1 else args.times.len;
    const cell_count = std.math.mul(usize, views, rows_count) catch return CommandError.InvalidArg;
    const sheet_size = [2]u32{
        std.math.mul(u32, args.views, turntable_cell[0]) catch return CommandError.InvalidArg,
        std.math.mul(u32, @intCast(rows_count), turntable_cell[1] + label_height) catch return CommandError.InvalidArg,
    };
    if (!validSize(sheet_size) or cell_count > max_views * max_times) return CommandError.InvalidArg;

    var render_stage = try RenderStage.init(a, &w.stage, turntable_cell, false);
    defer render_stage.deinit();
    var scene_model = w.model;
    scene_model.selection = null;

    var bounds: g3.Aabb = undefined;
    var animation: ?*stage_mod.Pose = null;
    if (object_id) |id| {
        const object = w.model.get(id) orelse return CommandError.NoSuchObject;
        const component = object.components.mesh orelse return CommandError.NoMesh;
        var visual = try objectVisual(w, a, id, component);
        errdefer visual.deinit(a);
        bounds = visual.bounds(w.model.world(object)) orelse return CommandError.NoMesh;
        try render_stage.stage.visuals.put(a, id, visual);
        visual.pose = null;
        animation = if (render_stage.stage.visuals.getPtr(id).?.pose) |*p| p else null;
        render_stage.stage.isolated = id;
    } else {
        const index = try w.openAsset(args.ref);
        if (w.stage.preview_index == index and w.stage.preview != null) {
            var visual = try cloneVisual(a, &w.stage.preview.?);
            errdefer visual.deinit(a);
            render_stage.stage.preview = visual;
            visual.pose = null;
        } else {
            const loaded = try w.stage.load(&w.catalog, &w.drawer, index);
            var visual = try Visual.init(a, loaded);
            errdefer visual.deinit(a);
            render_stage.stage.preview = visual;
            visual.pose = null;
        }
        const visual = &render_stage.stage.preview.?;
        bounds = visual.bounds(.identity) orelse return CommandError.NoMesh;
        animation = if (visual.pose) |*p| p else null;
        scene_model.objects.clearRetainingCapacity();
    }

    if (args.clip != null or args.times.len != 0) {
        const pose_state = animation orelse return CommandError.NoAnimation;
        if (pose_state.items.len == 0) return CommandError.NoAnimation;
    }
    if (args.clip) |name| {
        const pose_state = animation orelse return CommandError.NoAnimation;
        for (pose_state.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, name)) {
                pose_state.clip = i;
                break;
            }
        } else return CommandError.NoSuchClip;
    } else if (animation) |pose_state| {
        pose_state.clip = 0;
    }

    render_stage.stage.navigation = .{};
    render_stage.stage.viewport = .{ .width = @floatFromInt(turntable_cell[0]), .height = @floatFromInt(turntable_cell[1]) };
    render_stage.stage.frame(bounds);

    const sheet_bytes = try rgbaLen(sheet_size);
    const sheet = try a.alloc(u8, sheet_bytes);
    defer a.free(sheet);
    fill(sheet, .{ 20, 23, 30, 255 });

    var target = try gpu.Offscreen.init(w.drawer.device, turntable_cell[0], turntable_cell[1]);
    defer target.deinit();
    const pixels = try a.alloc(u8, try rgbaLen(turntable_cell));
    defer a.free(pixels);
    const times = if (args.times.len == 0) &[_]f32{0} else args.times;

    for (times, 0..) |time, row| {
        if (animation) |pose_state| {
            pose_state.time = time;
            pose_state.playing = false;
            try pose_state.evaluate(0);
        }
        for (0..args.views) |column| {
            const yaw = 360 * @as(f32, @floatFromInt(column)) / @as(f32, @floatFromInt(args.views));
            render_stage.stage.navigation.pose = .perspective;
            render_stage.stage.navigation.yaw = degrees(yaw);
            try renderStage(&w.drawer, &render_stage.stage, &scene_model, turntable_cell, &target);
            try target.readRgba(pixels);
            const x = @as(u32, @intCast(column)) * turntable_cell[0];
            const y = @as(u32, @intCast(row)) * (turntable_cell[1] + label_height);
            copyCell(sheet, sheet_size, pixels, x, y);
            const label_clip = args.clip orelse if (animation) |pose_state|
                if (pose_state.items.len != 0) pose_state.items[pose_state.clip] else null
            else
                null;
            drawCellLabel(sheet, sheet_size, x, y + turntable_cell[1], args.ref, @intCast(column), yaw, label_clip, time);
        }
    }
    try writeRgbaPng(a, w.catalog.io, args.path, sheet_size, sheet);
}

fn objectVisual(w: anytype, a: A, id: model.Id, component: model.Mesh) !Visual {
    if (w.stage.visuals.getPtr(id)) |source| return cloneVisual(a, source);
    var index: ?usize = null;
    for (w.catalog.files.items, 0..) |file, i| {
        if (file.root == component.asset_path.root and std.mem.eql(u8, file.relative, component.asset_path.relative)) {
            index = i;
            break;
        }
    }
    const asset_index = index orelse return CommandError.AssetNotFound;
    const loaded = try w.stage.load(&w.catalog, &w.drawer, asset_index);
    return Visual.init(a, loaded);
}

const RenderStage = struct {
    a: A,
    stage: Stage,

    fn init(a: A, source: *const Stage, size: [2]u32, copy_scene: bool) !RenderStage {
        var result: RenderStage = .{
            .a = a,
            .stage = .{
                .a = a,
                .scratch = .init(a),
                .mode = source.mode,
                .clip = source.clip,
                .ground = source.ground,
                .navigation = source.navigation,
                .viewport = .{ .width = @floatFromInt(size[0]), .height = @floatFromInt(size[1]) },
            },
        };
        errdefer result.deinit();
        if (!copy_scene) return result;

        result.stage.isolated = source.isolated;
        var hidden = source.hidden.iterator();
        while (hidden.next()) |entry| try result.stage.hidden.put(a, entry.key_ptr.*, {});
        if (source.previewVisible()) {
            var visual = try cloneVisual(a, &source.preview.?);
            errdefer visual.deinit(a);
            result.stage.preview = visual;
            visual.pose = null;
            result.stage.preview_index = source.preview_index;
            return result;
        }
        var visuals = source.visuals.iterator();
        while (visuals.next()) |entry| {
            var visual = try cloneVisual(a, entry.value_ptr);
            errdefer visual.deinit(a);
            try result.stage.visuals.put(a, entry.key_ptr.*, visual);
            visual.pose = null;
        }
        return result;
    }

    fn deinit(r: *RenderStage) void {
        if (r.stage.preview) |*visual| visual.deinit(r.a);
        var visuals = r.stage.visuals.valueIterator();
        while (visuals.next()) |visual| visual.deinit(r.a);
        r.stage.visuals.deinit(r.a);
        r.stage.hidden.deinit(r.a);
        r.stage.overlay_effect.deinit();
        r.stage.scratch.deinit();
    }
};

fn cloneVisual(a: A, source: *const Visual) !Visual {
    var visual = try Visual.init(a, source.loaded);
    errdefer visual.deinit(a);
    if (source.pose) |*current| if (visual.pose) |*copy| {
        copy.clip = current.clip;
        copy.time = current.time;
        copy.playing = current.playing;
        try copy.evaluate(0);
    };
    return visual;
}

fn applyCamera(navigation: *nav.Navigation, settings: Camera, mode: model.Mode) !void {
    if (settings.eye != null or settings.target != null) {
        const eye = settings.eye orelse return CommandError.InvalidCamera;
        const target = settings.target orelse return CommandError.InvalidCamera;
        if (settings.preset != null or settings.yaw != null or settings.pitch != null or settings.distance != null)
            return CommandError.InvalidCamera;
        if (!finite3(eye) or !finite3(target)) return CommandError.InvalidCamera;
        const back = V.init(eye[0] - target[0], eye[1] - target[1], eye[2] - target[2]);
        const distance = back.length();
        if (!std.math.isFinite(distance) or distance <= 1e-4) return CommandError.InvalidCamera;
        navigation.focus = V.init(target[0], target[1], target[2]);
        navigation.pose = .perspective;
        navigation.distance = distance;
        navigation.yaw = std.math.atan2(back.x, back.z);
        navigation.pitch = std.math.asin(std.math.clamp(back.y / distance, -1, 1));
        return;
    }

    if (settings.preset) |preset| switch (preset) {
        .perspective => navigation.snap(mode, .perspective),
        .front => navigation.snap(mode, .front),
        .side => navigation.snap(mode, .side),
        .top => navigation.snap(mode, .top),
        .iso => {
            navigation.snap(mode, .iso);
            navigation.yaw = degrees(45);
            navigation.pitch = degrees(35.264);
        },
    };
    if (settings.yaw != null or settings.pitch != null) {
        if (settings.yaw) |yaw| if (!std.math.isFinite(yaw)) return CommandError.InvalidCamera;
        if (settings.pitch) |pitch| if (!std.math.isFinite(pitch) or pitch <= -89.5 or pitch >= 89.5) return CommandError.InvalidCamera;
        if (navigation.pose != .perspective and navigation.pose != .iso) navigation.snap(mode, .perspective);
        if (settings.yaw) |yaw| navigation.yaw = degrees(yaw);
        if (settings.pitch) |pitch| navigation.pitch = degrees(pitch);
    }
    if (settings.distance) |distance| {
        if (!std.math.isFinite(distance) or distance <= 0) return CommandError.InvalidCamera;
        if (navigation.pose == .perspective) {
            navigation.distance = distance;
        } else {
            navigation.height = distance;
        }
    }
}

fn renderStage(drawer: *gpu.Drawer, scene_stage: *Stage, scene_model: *const model.Model, size: [2]u32, target: *gpu.Offscreen) !void {
    scene_stage.viewport = .{ .width = @floatFromInt(size[0]), .height = @floatFromInt(size[1]) };
    try scene_stage.prepare(scene_model);
    if (scene_stage.mode == .@"3d" and scene_stage.instances.len != 0) scene_stage.instances = scene_stage.instances[1..];
    scene_stage.overlay_settings.grid = &.{};
    scene_stage.overlay_settings.handles = &.{};
    const scene = Stage.view(@ptrCast(scene_stage), size[0], size[1]);
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try drawer.render(target.*, .{ .layers = &layers });
}

fn writeTargetPng(a: A, io: std.Io, target: *gpu.Offscreen, path: []const u8) !void {
    try makeParent(io, path);
    const sentinel = try a.dupeSentinel(u8, path, 0);
    defer a.free(sentinel);
    target.writePng(a, sentinel) catch |err| switch (err) {
        error.PngSurface, error.PngEncode => return error.IoFailure,
        else => return err,
    };
}

fn writeRgbaPng(a: A, io: std.Io, path: []const u8, size: [2]u32, pixels: []const u8) !void {
    try makeParent(io, path);
    const sentinel = try a.dupeSentinel(u8, path, 0);
    defer a.free(sentinel);
    const surface = sdl.SDL_CreateSurfaceFrom(@intCast(size[0]), @intCast(size[1]), sdl.SDL_PIXELFORMAT_RGBA32, @constCast(pixels.ptr), @intCast(size[0] * 4)) orelse return error.IoFailure;
    defer sdl.SDL_DestroySurface(surface);
    if (!sdl.SDL_SavePNG(surface, sentinel)) return error.IoFailure;
}

fn makeParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |directory| {
        if (directory.len != 0) std.Io.Dir.cwd().createDirPath(io, directory) catch return error.IoFailure;
    }
}

fn validSize(size: [2]u32) bool {
    if (size[0] == 0 or size[1] == 0 or size[0] > 16384 or size[1] > 16384) return false;
    const pixels = std.math.mul(usize, size[0], size[1]) catch return false;
    return pixels <= max_pixels;
}

fn rgbaLen(size: [2]u32) !usize {
    const pixels = try std.math.mul(usize, size[0], size[1]);
    return std.math.mul(usize, pixels, 4);
}

fn fill(pixels: []u8, color: [4]u8) void {
    var offset: usize = 0;
    while (offset + 4 <= pixels.len) : (offset += 4) pixels[offset..][0..4].* = color;
}

fn copyCell(sheet: []u8, sheet_size: [2]u32, cell: []const u8, x: u32, y: u32) void {
    for (0..turntable_cell[1]) |row| {
        const sheet_at = (@as(usize, y) + row) * sheet_size[0] * 4 + @as(usize, x) * 4;
        const cell_at = row * turntable_cell[0] * 4;
        @memcpy(sheet[sheet_at..][0 .. turntable_cell[0] * 4], cell[cell_at..][0 .. turntable_cell[0] * 4]);
    }
}

fn drawCellLabel(sheet: []u8, sheet_size: [2]u32, x: u32, y: u32, ref: []const u8, view: u32, yaw: f32, clip: ?[]const u8, time: f32) void {
    rect(sheet, sheet_size, x, y, turntable_cell[0], label_height, .{ 15, 17, 22, 255 });
    var first: [96]u8 = undefined;
    const basename = std.fs.path.basename(ref);
    const label_ref = basename[0..@min(basename.len, 28)];
    const first_text = std.fmt.bufPrint(&first, "{s} V{d:0>2} {d:.1}DEG", .{ label_ref, view, yaw }) catch "VIEW";
    var second: [96]u8 = undefined;
    const second_text = std.fmt.bufPrint(&second, "{s} T{d:.3}", .{ clip orelse "POSE", time }) catch "POSE";
    drawText(sheet, sheet_size, x + 4, y + 3, first_text, turntable_cell[0] - 8, .{ 221, 226, 235, 255 });
    drawText(sheet, sheet_size, x + 4, y + 17, second_text, turntable_cell[0] - 8, .{ 142, 154, 174, 255 });
}

fn rect(pixels: []u8, size: [2]u32, x: u32, y: u32, width: u32, height: u32, color: [4]u8) void {
    for (0..height) |row| {
        const start = (@as(usize, y) + row) * size[0] * 4 + @as(usize, x) * 4;
        for (0..width) |column| pixels[start + column * 4 ..][0..4].* = color;
    }
}

fn drawText(pixels: []u8, size: [2]u32, x: u32, y: u32, text: []const u8, max_width: u32, color: [4]u8) void {
    var cursor = x;
    for (text) |raw| {
        if (cursor + 5 > x + max_width) break;
        const c = if (raw >= 'a' and raw <= 'z') raw - ('a' - 'A') else raw;
        const rows = glyph(c);
        for (rows, 0..) |bits, row| for (0..5) |column| {
            if (bits & (@as(u8, 1) << @intCast(4 - column)) == 0) continue;
            const px = cursor + @as(u32, @intCast(column));
            const py = y + @as(u32, @intCast(row));
            if (px >= size[0] or py >= size[1]) continue;
            const offset = (@as(usize, py) * size[0] + px) * 4;
            pixels[offset..][0..4].* = color;
        };
        cursor += 6;
    }
}

fn glyph(c: u8) [7]u8 {
    return switch (c) {
        'A' => .{ 14, 17, 17, 31, 17, 17, 17 },
        'B' => .{ 30, 17, 17, 30, 17, 17, 30 },
        'C' => .{ 14, 17, 16, 16, 16, 17, 14 },
        'D' => .{ 30, 17, 17, 17, 17, 17, 30 },
        'E' => .{ 31, 16, 16, 30, 16, 16, 31 },
        'F' => .{ 31, 16, 16, 30, 16, 16, 16 },
        'G' => .{ 14, 17, 16, 23, 17, 17, 15 },
        'H' => .{ 17, 17, 17, 31, 17, 17, 17 },
        'I' => .{ 14, 4, 4, 4, 4, 4, 14 },
        'J' => .{ 7, 2, 2, 2, 18, 18, 12 },
        'K' => .{ 17, 18, 20, 24, 20, 18, 17 },
        'L' => .{ 16, 16, 16, 16, 16, 16, 31 },
        'M' => .{ 17, 27, 21, 21, 17, 17, 17 },
        'N' => .{ 17, 25, 25, 21, 19, 19, 17 },
        'O' => .{ 14, 17, 17, 17, 17, 17, 14 },
        'P' => .{ 30, 17, 17, 30, 16, 16, 16 },
        'Q' => .{ 14, 17, 17, 17, 21, 18, 13 },
        'R' => .{ 30, 17, 17, 30, 20, 18, 17 },
        'S' => .{ 15, 16, 16, 14, 1, 1, 30 },
        'T' => .{ 31, 4, 4, 4, 4, 4, 4 },
        'U' => .{ 17, 17, 17, 17, 17, 17, 14 },
        'V' => .{ 17, 17, 17, 17, 17, 10, 4 },
        'W' => .{ 17, 17, 17, 21, 21, 21, 10 },
        'X' => .{ 17, 17, 10, 4, 10, 17, 17 },
        'Y' => .{ 17, 17, 10, 4, 4, 4, 4 },
        'Z' => .{ 31, 1, 2, 4, 8, 16, 31 },
        '0' => .{ 14, 17, 19, 21, 25, 17, 14 },
        '1' => .{ 4, 12, 4, 4, 4, 4, 14 },
        '2' => .{ 14, 17, 1, 2, 4, 8, 31 },
        '3' => .{ 30, 1, 1, 14, 1, 1, 30 },
        '4' => .{ 2, 6, 10, 18, 31, 2, 2 },
        '5' => .{ 31, 16, 16, 30, 1, 1, 30 },
        '6' => .{ 14, 16, 16, 30, 17, 17, 14 },
        '7' => .{ 31, 1, 2, 4, 8, 8, 8 },
        '8' => .{ 14, 17, 17, 14, 17, 17, 14 },
        '9' => .{ 14, 17, 17, 15, 1, 1, 14 },
        '/' => .{ 1, 2, 2, 4, 8, 8, 16 },
        '-' => .{ 0, 0, 0, 31, 0, 0, 0 },
        '_' => .{ 0, 0, 0, 0, 0, 0, 31 },
        '.' => .{ 0, 0, 0, 0, 0, 12, 12 },
        ':' => .{ 0, 12, 12, 0, 12, 12, 0 },
        '?' => .{ 14, 17, 1, 2, 4, 0, 4 },
        '=' => .{ 0, 31, 0, 31, 0, 0, 0 },
        '+' => .{ 0, 4, 4, 31, 4, 4, 0 },
        else => .{ 0, 0, 0, 0, 0, 0, 0 },
    };
}

fn finite3(value: [3]f32) bool {
    for (value) |part| if (!std.math.isFinite(part)) return false;
    return true;
}

fn degrees(value: f32) f32 {
    return value * (@as(f32, std.math.pi) / 180);
}
