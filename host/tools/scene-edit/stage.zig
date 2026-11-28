//! Viewport state, per-object playback, and the render list that the UI view consumes.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const anim = @import("gk_anim3d");
const importer = @import("importer.zig");
const model = @import("model.zig");
const nav = @import("navigation.zig");
const giz = @import("gizmo.zig");
const picking = @import("picking.zig");
const overlay = @import("overlay.zig");

const gpu = host.gpu;
const A = std.mem.Allocator;
const V = g3.Vec3;

pub const Pose = struct {
    instances: []anim.Instance,
    palettes: []picking.Palette,
    items: [][]const u8,
    clip: usize = 0,
    time: f32 = 0,
    playing: bool = false,

    fn init(a: A, rig: *const anim.Rig, asset: *const importer.Asset) !Pose {
        const instances = try a.alloc(anim.Instance, rig.skeletons.len);
        errdefer a.free(instances);
        const palettes = try a.alloc(picking.Palette, rig.skeletons.len);
        errdefer a.free(palettes);
        var count: usize = 0;
        errdefer for (instances[0..count]) |*s| s.deinit(a);
        for (instances, palettes, 0..) |*instance, *palette, i| {
            instance.* = try anim.Instance.init(a, rig, @intCast(i), .{ .mesh = asset.mesh, .max_layers = 1 });
            count += 1;
            palette.* = .{ .skin = rig.skeletons[i].skin, .matrices = instance.skinMatrices() };
        }
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(a);
        for (rig.clips) |clip| {
            for (names.items) |name| {
                if (std.mem.eql(u8, name, clip.name)) break;
            } else try names.append(a, clip.name);
        }
        return .{ .instances = instances, .palettes = palettes, .items = try names.toOwnedSlice(a) };
    }

    fn deinit(p: *Pose, a: A) void {
        for (p.instances) |*instance| instance.deinit(a);
        a.free(p.instances);
        a.free(p.palettes);
        a.free(p.items);
    }

    pub fn evaluate(p: *Pose, dt: f32) !void {
        if (p.items.len == 0) return;
        if (p.playing) p.time += dt;
        for (p.instances) |*instance| {
            const i = instance.rig.findClip(instance.skeleton, p.items[p.clip]) orelse {
                try instance.evaluate(&.{});
                continue;
            };
            try instance.evaluate(&.{.{ .clip = i, .time = @mod(p.time, instance.rig.clips[i].duration) }});
        }
    }
};

const Loaded = struct { asset: *importer.Asset, parts: []picking.Part };

pub const Visual = struct {
    loaded: Loaded,
    pose: ?Pose = null,

    pub fn init(a: A, loaded: Loaded) !Visual {
        return .{
            .loaded = loaded,
            .pose = if (loaded.asset.rig) |*rig| try Pose.init(a, rig, loaded.asset) else null,
        };
    }

    pub fn deinit(v: *Visual, a: A) void {
        if (v.pose) |*pose| pose.deinit(a);
    }

    fn palettes(v: *const Visual) []const picking.Palette {
        return if (v.pose) |*pose| pose.palettes else &.{};
    }

    pub fn bounds(v: *const Visual, world: g3.Mat4) ?g3.Aabb {
        return picking.bounds(v.loaded.parts, v.loaded.asset.mesh, world, v.palettes());
    }
};

pub const Stage = struct {
    a: A,
    scratch: std.heap.ArenaAllocator,
    loaded: std.AutoHashMapUnmanaged(*importer.Asset, Loaded) = .empty,
    visuals: std.AutoHashMapUnmanaged(model.Id, Visual) = .empty,
    preview: ?Visual = null,
    preview_index: ?usize = null,
    suspended_preview_nav: ?nav.Navigation = null,
    scene_nav: ?nav.Navigation = null,
    navigation: nav.Navigation = .{},
    tool: giz.Tool = .move,
    snap: giz.Snap = .{},
    local: bool = false,
    hovered: ?giz.Handle = null,
    hidden: std.AutoHashMapUnmanaged(model.Id, void) = .empty,
    isolated: ?model.Id = null,
    overlay_effect: overlay.Overlay = .{},
    overlay_settings: overlay.OverlaySettings = .{},
    effects: [1]gpu.hooks3d.SceneEffect = undefined,
    instances: []const gpu.Instance3d = &.{},
    viewport: g3.Viewport = .{ .width = 706, .height = 618 },
    mode: model.Mode,
    clip: g3.ClipSpace,
    ground: gpu.MeshId,

    pub fn init(a: A, drawer: *gpu.Drawer, mode: model.Mode, clip: g3.ClipSpace) !Stage {
        const ground = try host.shapes.plane(a, 2048, 1, .{ .base_color = .{ 0.014, 0.018, 0.026, 1 }, .metallic = 0 }, &.{});
        defer a.free(ground);
        return .{ .a = a, .mode = mode, .clip = clip, .scratch = .init(a), .ground = try drawer.loadMesh(ground, null) };
    }

    pub fn deinit(s: *Stage, drawer: *gpu.Drawer) void {
        s.overlay_effect.deinit();
        if (s.preview) |*v| v.deinit(s.a);
        var visuals = s.visuals.valueIterator();
        while (visuals.next()) |v| v.deinit(s.a);
        s.visuals.deinit(s.a);
        var it = s.loaded.valueIterator();
        while (it.next()) |v| s.a.free(v.parts);
        s.loaded.deinit(s.a);
        s.scratch.deinit();
        s.hidden.deinit(s.a);
        drawer.unloadMesh(s.ground);
    }

    pub fn load(s: *Stage, catalog: *importer.Catalog, drawer: *gpu.Drawer, index: usize) !Loaded {
        const asset = try catalog.open(index, drawer);
        if (s.loaded.get(asset)) |loaded| return loaded;
        try s.loaded.ensureUnusedCapacity(s.a, 1);
        const part_list = try picking.parts(s.a, asset.mesh);
        const loaded: Loaded = .{ .asset = asset, .parts = part_list };
        s.loaded.putAssumeCapacity(asset, loaded);
        return loaded;
    }

    pub fn discardUnusedVersions(s: *Stage, catalog: *importer.Catalog, drawer: *gpu.Drawer) void {
        const preview_asset = if (s.preview) |v| v.loaded.asset else null;
        var i: usize = 0;
        while (i < catalog.retired.items.len) {
            const asset = &catalog.retired.items[i].asset.?;
            if (asset == preview_asset or asset.placed) {
                i += 1;
                continue;
            }
            if (s.loaded.fetchRemove(asset)) |old| s.a.free(old.value.parts);
            catalog.discardRetired(i, drawer);
        }
    }

    pub fn openPreview(s: *Stage, loaded: Loaded, index: usize) !void {
        if (s.preview_index == index and s.preview.?.loaded.asset == loaded.asset) {
            s.resumePreview();
            return;
        }
        s.resumePreview();
        const v = try Visual.init(s.a, loaded);
        if (s.preview) |*old| old.deinit(s.a);
        if (s.scene_nav == null) s.scene_nav = s.navigation;
        s.preview = v;
        s.preview_index = index;
        s.frame(v.bounds(.identity) orelse g3.Aabb.fromCenterHalf(.zero, V.splat(0.5)));
    }

    pub fn closePreview(s: *Stage) void {
        if (s.preview) |*v| v.deinit(s.a);
        s.preview = null;
        s.preview_index = null;
        if (s.scene_nav) |camera_home| s.navigation = camera_home;
        s.scene_nav = null;
        s.suspended_preview_nav = null;
    }

    pub fn previewVisible(s: *const Stage) bool {
        return s.preview != null and s.suspended_preview_nav == null;
    }

    pub fn suspendPreview(s: *Stage) void {
        if (!s.previewVisible()) return;
        s.suspended_preview_nav = s.navigation;
        s.navigation = s.scene_nav.?;
    }

    pub fn resumePreview(s: *Stage) void {
        if (s.suspended_preview_nav) |camera_home| {
            s.navigation = camera_home;
            s.suspended_preview_nav = null;
        }
    }

    pub fn makeVisual(s: *Stage, loaded: Loaded, index: usize) !Visual {
        var v = try Visual.init(s.a, loaded);
        errdefer v.deinit(s.a);
        if (s.preview_index == index and s.preview.?.loaded.asset == loaded.asset) if (s.preview.?.pose) |p| {
            if (v.pose) |*next| {
                next.clip = p.clip;
                next.playing = p.playing;
                next.time = p.time;
                try next.evaluate(0);
            }
        };
        return v;
    }

    pub fn pose(s: *Stage, selection: ?model.Id) ?*Pose {
        const v = if (s.previewVisible()) &s.preview.? else if (selection) |i| s.visuals.getPtr(i) orelse return null else return null;
        return if (v.pose) |*p| p else null;
    }

    pub fn step(s: *Stage, m: *const model.Model, dt: f32) !bool {
        var animated = false;
        if (s.preview) |*v| if (v.pose) |*p| {
            try p.evaluate(dt);
            animated = p.playing;
        };
        var it = s.visuals.iterator();
        while (it.next()) |entry| {
            if (m.get(entry.key_ptr.*) == null) continue;
            if (entry.value_ptr.pose) |*p| {
                if (p.playing) {
                    try p.evaluate(dt);
                    animated = true;
                }
            }
        }
        return animated;
    }

    pub fn camera(s: *const Stage) g3.Camera {
        return s.navigation.camera(s.mode, s.viewport, s.clip);
    }

    pub fn ray(s: *const Stage, p: [2]f32) ?g3.Ray {
        return s.camera().unproject(p[0], p[1], s.viewport);
    }

    pub fn frame(s: *Stage, bounds: g3.Aabb) void {
        s.navigation.frame(s.viewport, bounds);
    }

    pub fn visible(s: *const Stage, m: *const model.Model, id: model.Id) bool {
        if (s.hidden.contains(id)) return false;
        if (s.isolated) |only| if (m.get(only) != null) return only == id;
        return true;
    }

    pub fn frameSelected(s: *Stage, m: *const model.Model) void {
        if (s.previewVisible()) {
            if (s.preview.?.bounds(.identity)) |bounds| s.frame(bounds);
            return;
        }
        var bounds: ?g3.Aabb = null;
        for (m.objects.items) |slot| {
            const obj = slot orelse continue;
            if (!s.visible(m, obj.id)) continue;
            if (m.selection) |id| if (!m.belongsTo(obj.id, id)) continue;
            const v = s.visuals.getPtr(obj.id) orelse continue;
            const b = v.bounds(m.world(obj)) orelse continue;
            bounds = if (bounds) |merged| picking.unionBounds(merged, b) else b;
        }
        if (bounds) |b| s.frame(b);
    }

    pub fn pick(s: *Stage, m: *const model.Model, r: g3.Ray) ?model.Id {
        var distance: f32 = std.math.inf(f32);
        var selected: ?model.Id = null;
        for (m.objects.items) |slot| {
            const obj = slot orelse continue;
            if (!s.visible(m, obj.id)) continue;
            const v = s.visuals.getPtr(obj.id) orelse continue;
            const t = picking.intersect(r, v.loaded.asset.mesh, v.loaded.parts, m.world(obj), v.palettes(), distance) orelse continue;
            distance = t;
            selected = obj.id;
        }
        return selected;
    }

    pub fn gizmo(s: *const Stage, a: A, m: *const model.Model) !?giz.Gizmo {
        if (s.previewVisible()) return null;
        const obj = m.get(m.selection orelse return null) orelse return null;
        if (!s.visible(m, obj.id)) return null;
        return try giz.Gizmo.build(a, s.tool, s.mode, m.world(obj).transformPoint(.zero), if (s.local) m.worldRotation(obj) else .identity, s.camera(), s.viewport);
    }

    fn addVisual(a: A, list: *std.ArrayList(gpu.Instance3d), v: *const Visual, world: g3.Mat4, selected: bool, component: ?model.Mesh) !void {
        const instance: gpu.Instance3d = .{
            .mesh = v.loaded.asset.handle,
            .world = world,
            .flash = if (selected) .{ 0.20, 0.62, 1, 0.24 } else .{ 0, 0, 0, 0 },
            .metallic = if (component) |mesh| mesh.metallic else null,
            .roughness = if (component) |mesh| mesh.roughness else null,
        };
        const palettes = v.palettes();
        if (palettes.len == 0) return list.append(a, instance);
        for (palettes) |palette| {
            var item = instance;
            item.skin = palette.matrices;
            item.skin_index = palette.skin;
            try list.append(a, item);
        }
    }

    pub fn prepare(s: *Stage, m: *const model.Model) !void {
        _ = s.scratch.reset(.retain_capacity);
        const a = s.scratch.allocator();
        var list: std.ArrayList(gpu.Instance3d) = .empty;
        if (s.mode == .@"3d") try list.append(a, .{ .mesh = s.ground });
        if (s.previewVisible()) {
            try addVisual(a, &list, &s.preview.?, .identity, false, null);
        } else {
            for (m.objects.items) |slot| {
                const obj = slot orelse continue;
                if (!s.visible(m, obj.id)) continue;
                const component = obj.components.mesh orelse continue;
                const v = s.visuals.getPtr(obj.id) orelse continue;
                try addVisual(a, &list, v, m.world(obj), m.selection == obj.id, component);
            }
        }
        var handles: std.ArrayList(overlay.Line) = .empty;
        if (try s.gizmo(a, m)) |g| for (g.segments.items) |line| {
            var color: [4]f32 = if (line.handle == s.hovered) .{ 1, 0.84, 0.34, 1 } else switch (line.handle) {
                .x => .{ 1, 0.29, 0.27, 1 },
                .y => .{ 0.42, 0.93, 0.39, 1 },
                .z => .{ 0.31, 0.62, 1, 1 },
                .xy => .{ 0.86, 0.81, 0.38, 0.85 },
                .xz => .{ 0.91, 0.51, 0.85, 0.85 },
                .yz => .{ 0.34, 0.84, 0.83, 0.85 },
                .uniform => .{ 0.86, 0.88, 0.93, 1 },
            };
            if (line.faded and line.handle != s.hovered) color[3] *= 0.5;
            try handles.append(a, .{ .a = line.a, .b = line.b, .color = color });
        };
        s.instances = list.items;
        s.overlay_settings = .{ .grid = try s.grid(a), .handles = handles.items };
        s.effects[0] = s.overlay_effect.effect(&s.overlay_settings);
    }

    fn grid(s: *const Stage, a: A) ![]const overlay.Line {
        const v = s.navigation.focus;
        const camera_ = s.camera();
        const units = nav.unitsPerPixel(camera_, v, s.viewport.height);
        const raw_step = @max(0.001, units * 28);
        const spacing = std.math.pow(f32, 10, @round(@log10(raw_step)));
        const major = spacing * 10;
        const radius = 35 * spacing;
        const planar = s.mode == .@"2d";
        const second = if (planar) v.y else v.z;
        const center_x = @round(v.x / spacing) * spacing;
        const center_y = @round(second / spacing) * spacing;
        const layer_z: f32 = if (planar) 0 else 0.002;
        var lines: std.ArrayList(overlay.Line) = .empty;
        for (0..71) |i| {
            const offset = (@as(f32, @floatFromInt(i)) - 35) * spacing;
            const fade = 1 - @abs(offset) / radius;
            const x = center_x + offset;
            const y = center_y + offset;
            const x_major = @abs(x - @round(x / major) * major) < spacing * 0.2;
            const y_major = @abs(y - @round(y / major) * major) < spacing * 0.2;
            const minor_alpha = std.math.clamp(spacing / raw_step * 2.4, 0.12, 1);
            try lines.append(a, .{ .a = gridPoint(planar, x, center_y - radius, layer_z), .b = gridPoint(planar, x, center_y + radius, layer_z), .color = .{ 0.44, 0.49, 0.56, fade * (if (x_major) @as(f32, 0.55) else 0.35 * minor_alpha) } });
            try lines.append(a, .{ .a = gridPoint(planar, center_x - radius, y, layer_z), .b = gridPoint(planar, center_x + radius, y, layer_z), .color = .{ 0.44, 0.49, 0.56, fade * (if (y_major) @as(f32, 0.55) else 0.35 * minor_alpha) } });
        }
        return lines.items;
    }

    fn gridPoint(planar: bool, x: f32, y: f32, z: f32) V {
        return if (planar) V.init(x, y, z) else V.init(x, z, y);
    }

    pub fn view(context: ?*anyopaque, width: u32, height: u32) gpu.Scene3d {
        const s: *Stage = @ptrCast(@alignCast(context.?));
        var camera_ = s.camera();
        camera_.setAspect(@as(f32, @floatFromInt(width)) / @max(1, @as(f32, @floatFromInt(height))));
        return .{
            .camera = camera_,
            .clear = .{ .color_depth = .{ .r = 30, .g = 35, .b = 45, .a = 255 } },
            .lighting = .{ .sun = .{ .direction = .{ -0.48, -0.81, -0.32 }, .intensity = 2.2 }, .ambient = .{ .flat = .{ 0.34, 0.38, 0.45 } } },
            .shadows = if (s.mode == .@"3d") .{ .sun_resolution = 1024, .max_distance = 40 } else null,
            .instances = s.instances,
            .effects = &s.effects,
        };
    }
};
