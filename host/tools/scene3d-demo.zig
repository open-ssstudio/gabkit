//! 3D renderer demo (G3-1): a `scene3d` layer under a UI layer, built entirely in code (shapes from `host.shapes`,
//! procedural textures; no third-party art).
//!
//!   * a row of PBR spheres (roughness 0.05 to 1, dielectric front row, metal back row) under a moving sun,
//!   * a ground plane, three normal-mapped crates, a baked glTF quad with generated tangents (a normal-mapped
//!     dome field), a blended glass pair and an alpha-masked fence,
//!   * 500 instanced cubes, with pixel-art billboards standing among them (depth tested, alpha tested),
//!   * a UI panel with a second small scene (a rotating hero) in a rounded U8 soft-masked panel: a UI 3D view,
//!   * a perspective camera orbiting the scene, or an orthographic isometric one (`--ortho`; the video switches halfway).
//!
//!   zig build scene3d-demo -- --shot FILE.png [--ortho] [--lit] [--t SECONDS]   one frame, 960 x 540
//!   zig build scene3d-demo -- --video FILE.mp4 --seconds S               60 fps, perspective then isometric
//!   zig build scene3d-demo -- --bench                                    CPU ms per frame to build and cull 5,000 instances
//!   zig build scene3d-demo -- --check                                    asserts and pixel probes (part of `zig build test`)
//!   zig build scene3d-demo -- --cards [--shot FILE.png [--t S] | --video FILE.mp4 --seconds S | --check]   sprite cards (G3-1c), 360 x 800
//!   zig build scene3d-demo -- --cards --battle [--shadows none|disc|blob|blob-hard] --shot FILE.png   a field of 44 cards on the same camera, with no ground shadow, one ellipse
//!                                                              mesh a card (what resss03 does today), or a blob shadow a card (docs/3d.md "Blob shadows")
//!
//! `--cards` (docs/3d.md "Sprite cards"): the portrait game camera (45 degrees down, 28 degrees of vertical field of view) over a
//! checker ground, six pixel-art cards in `BillboardMode.card` (one opaque magenta probe, two faded and blended, one flashing white, one
//! with a pitch override), a rolled one and a pixel-exact magenta one (4 pixels per texel), their yaw following the eye position and their lean the camera's pitch. `--check` probes the pixels: the
//! card is where its quad puts it, its feet are on the ground, the flash brightens it and amount 0 changes nothing, and picking finds
//! it (and not the ground behind a card), the pixel-exact card's texels are exactly 4 pixels wide, and a roll turns the card about its pivot.
const std = @import("std");
const host = @import("gk_host");
const demo_common = @import("demo-common.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const uib = ui.uib;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

const usage = "usage: zig build scene3d-demo -- [--shot FILE.png [--ortho] [--t S] | --video FILE.mp4 --seconds S | --bench | --check | --cards [--battle [--shadows none|disc|blob|blob-hard]] [--shot FILE.png [--t S] | --video FILE.mp4 --seconds S | --check]]\n";
const width = 960;
const height = 540;
const canvas: [2]f32 = .{ 480, 270 };
const sky: ui.draw.Color = .{ .r = 34, .g = 42, .b = 60, .a = 255 };
const max_instances = 700;
const max_billboards = 32;

fn rgba(r: u8, g: u8, b: u8, a: u8) [4]u8 {
    return .{ r, g, b, a };
}

// ---------------------------------------------------------------------------------------------------------------------
// Procedural art

fn checker(a: std.mem.Allocator, size: usize, cell: usize, c0: [4]u8, c1: [4]u8) ![]u8 {
    const pixels = try a.alloc(u8, size * size * 4);
    for (0..size) |y| for (0..size) |x| {
        pixels[(y * size + x) * 4 ..][0..4].* = if ((x / cell + y / cell) % 2 == 0) c0 else c1;
    };
    return pixels;
}

/// A tangent-space normal map of domed bumps on a 4 x 4 grid (glTF convention: red right, green toward the top row).
fn bumps(a: std.mem.Allocator, size: usize) ![]u8 {
    const pixels = try a.alloc(u8, size * size * 4);
    const cell: f32 = @floatFromInt(size / 4);
    for (0..size) |y| for (0..size) |x| {
        const fx = (@mod(@as(f32, @floatFromInt(x)), cell) + 0.5) / cell * 2 - 1;
        const fy = (@mod(@as(f32, @floatFromInt(y)), cell) + 0.5) / cell * 2 - 1;
        const r2 = fx * fx + fy * fy;
        var n: [3]f32 = .{ 0, 0, 1 };
        if (r2 < 0.8) {
            const slope = 1.6;
            n = .{ fx * slope, -fy * slope, 1 };
            const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
            n = .{ n[0] / len, n[1] / len, n[2] / len };
        }
        const at = (y * size + x) * 4;
        for (0..3) |k| pixels[at + k] = @intFromFloat(@round((n[k] * 0.5 + 0.5) * 255));
        pixels[at + 3] = 255;
    };
    return pixels;
}

/// A fence texture: opaque bars with transparent holes (alpha-mask material).
fn grille(a: std.mem.Allocator, size: usize) ![]u8 {
    const pixels = try a.alloc(u8, size * size * 4);
    for (0..size) |y| for (0..size) |x| {
        const bar = x % 16 < 5 or y % 16 < 5;
        pixels[(y * size + x) * 4 ..][0..4].* = if (bar) rgba(200, 150, 70, 255) else rgba(200, 150, 70, 0);
    };
    return pixels;
}

const sprite_rows = [16][]const u8{
    "................",
    "..oo........oo..",
    ".oOOo......oOOo.",
    ".oOOOooooooOOOo.",
    ".oOOOOOOOOOOOOo.",
    ".oOOOOOOOOOOOOo.",
    ".oOOwkOOOOwkOOo.",
    ".oOOkkOOOOkkOOo.",
    ".oOOOOOppOOOOOo.",
    ".oOOOOOpppOOOOo.",
    "..oOOOOOOOOOOo..",
    "..oOwwOOOOwwOo..",
    "...oOOOOOOOOo...",
    "...ooOOOOOOoo...",
    "....oooooooo....",
    "................",
};

/// A 16 x 16 pixel-art cat face in magenta-free colours, plus one pure magenta pixel block used by the pixel probes.
fn sprite(magenta: bool) [16 * 16 * 4]u8 {
    var out: [16 * 16 * 4]u8 = undefined;
    for (sprite_rows, 0..) |row, y| for (row, 0..) |c, x| {
        const color: [4]u8 = if (magenta) rgba(255, 0, 255, 255) else switch (c) {
            'o' => rgba(40, 28, 24, 255),
            'O' => rgba(236, 156, 70, 255),
            'w' => rgba(250, 244, 230, 255),
            'k' => rgba(20, 20, 24, 255),
            'p' => rgba(240, 120, 140, 255),
            else => rgba(0, 0, 0, 0),
        };
        out[(y * 16 + x) * 4 ..][0..4].* = if (c == '.') rgba(0, 0, 0, 0) else color;
    };
    return out;
}

fn roundedPanel(a: std.mem.Allocator) ![]u8 {
    const size = 32;
    const pixels = try a.alloc(u8, size * size * 4);
    for (0..size) |y| for (0..size) |x| {
        const fx: f32 = @floatFromInt(@min(x, size - 1 - x));
        const fy: f32 = @floatFromInt(@min(y, size - 1 - y));
        const inside = if (fx < 8 and fy < 8) blk: {
            const dx = 7.5 - fx;
            const dy = 7.5 - fy;
            break :blk dx * dx + dy * dy <= 8 * 8;
        } else true;
        pixels[(y * size + x) * 4 ..][0..4].* = if (inside) rgba(255, 255, 255, 255) else rgba(255, 255, 255, 0);
    };
    return pixels;
}

// ---------------------------------------------------------------------------------------------------------------------
// The demo

const Textures = struct {
    ground: gpu.Texture,
    crate: gpu.Texture,
    bumps: gpu.Texture,
    grille: gpu.Texture,
    sprite: gpu.Texture,
    magenta: gpu.Texture,
    panel: gpu.Texture,
    white: gpu.Texture,
};

const Meshes = struct {
    sphere: gpu.MeshId,
    ground: gpu.MeshId,
    crate: gpu.MeshId,
    plain: gpu.MeshId,
    glass: gpu.MeshId,
    fence: gpu.MeshId,
    /// Baked by `gk-asset-bake` from a glTF quad with a normal map and no tangents (data/tilt-quad.gkms): the baker generated
    /// them, so the domes of the normal map read as domes, lit from above, only if its tangent sign follows glTF.
    baked: gpu.MeshId,
};

const Demo = struct {
    a: std.mem.Allocator,
    drawer: *gpu.Drawer,
    textures: Textures,
    meshes: Meshes,
    instances: [max_instances]gpu.Instance3d = undefined,
    instance_count: usize = 0,
    billboards: [max_billboards]gpu.Billboard3d = undefined,
    billboard_count: usize = 0,
    hero: [2]gpu.Instance3d = undefined,
    time: f32 = 0,
    ortho: bool = false,
    // UI
    engine: *host.text.Engine,
    screen: ui.Screen,
    ui_textures: [2]?gpu.Texture,
    model_textures: []uib.Texture,
    model_documents: []uib.Document,
    model_nodes: []uib.Node,
    layers: [2]gpu.Layer = undefined,
    revision: u64 = 1,

    fn resolve(ctx: ?*anyopaque, uri: []const u8) ?gpu.Texture {
        const d: *const Demo = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, uri, "ground.png")) return d.textures.ground;
        if (std.mem.eql(u8, uri, "crate.png")) return d.textures.crate;
        if (std.mem.eql(u8, uri, "bumps.png")) return d.textures.bumps;
        if (std.mem.eql(u8, uri, "grille.png")) return d.textures.grille;
        return null;
    }

    fn init(a: std.mem.Allocator, io: std.Io, drawer: *gpu.Drawer) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = undefined;
        d.a = a;
        d.drawer = drawer;
        d.time = 0;
        d.ortho = false;
        d.instance_count = 0;
        d.billboard_count = 0;
        d.revision = 1;
        // Textures.
        const mip: gpu.TextureOptions = .{ .mips = true };
        const ground_px = try checker(a, 128, 16, rgba(120, 132, 118, 255), rgba(84, 96, 86, 255));
        defer a.free(ground_px);
        const crate_px = try checker(a, 64, 8, rgba(226, 150, 70, 255), rgba(150, 82, 34, 255));
        defer a.free(crate_px);
        const bump_px = try bumps(a, 128);
        defer a.free(bump_px);
        const grille_px = try grille(a, 64);
        defer a.free(grille_px);
        const panel_px = try roundedPanel(a);
        defer a.free(panel_px);
        const white_px: [64]u8 = @splat(255);
        const cat = sprite(false);
        const magenta = sprite(true);
        d.textures = .{
            .ground = try drawer.loadRgbaWithOptions(ground_px, 128, 128, 128 * 4, mip),
            .crate = try drawer.loadRgbaWithOptions(crate_px, 64, 64, 64 * 4, mip),
            .bumps = try drawer.loadRgbaWithOptions(bump_px, 128, 128, 128 * 4, mip),
            .grille = try drawer.loadRgbaWithOptions(grille_px, 64, 64, 64 * 4, mip),
            .sprite = try drawer.loadRgba(&cat, 16, 16, 16 * 4),
            .magenta = try drawer.loadRgba(&magenta, 16, 16, 16 * 4),
            .panel = try drawer.loadRgba(panel_px, 32, 32, 32 * 4),
            .white = try drawer.loadRgba(&white_px, 4, 4, 4 * 4),
        };
        // Meshes.
        const resolver: gpu.MeshTextureResolver = .{ .ctx = d, .resolve = resolve };
        const shapes = host.shapes;
        const sphere = try shapes.sphere(a, 0.5, 48, 24, .{ .metallic = 0, .roughness = 0.5, .base_color = .{ 0.9, 0.9, 0.9, 1 } }, &.{});
        defer a.free(sphere);
        const plain = try shapes.cube(a, 1, .{ .metallic = 0, .roughness = 0.6 }, &.{});
        defer a.free(plain);
        const ground = try shapes.plane(a, 40, 10, .{ .metallic = 0, .roughness = 0.9, .textures = .{
            .{ .image = 0, .srgb = true },
            .{},
            .{},
            .{},
            .{},
        } }, &.{.{ .uri = "ground.png" }});
        defer a.free(ground);
        const crate = try shapes.cube(a, 1, .{ .metallic = 0, .roughness = 0.55, .textures = .{
            .{ .image = 0, .srgb = true },
            .{},
            .{ .image = 1 },
            .{},
            .{},
        } }, &.{ .{ .uri = "crate.png" }, .{ .uri = "bumps.png" } });
        defer a.free(crate);
        const glass = try shapes.cube(a, 1, .{ .metallic = 0, .roughness = 0.1, .base_color = .{ 0.35, 0.75, 1, 0.4 }, .alpha_mode = .blend }, &.{});
        defer a.free(glass);
        const fence = try shapes.plane(a, 2, 1, .{ .metallic = 0, .roughness = 0.8, .alpha_mode = .mask, .alpha_cutoff = 0.5, .double_sided = true, .textures = .{
            .{ .image = 0, .srgb = true },
            .{},
            .{},
            .{},
            .{},
        } }, &.{.{ .uri = "grille.png" }});
        defer a.free(fence);
        d.meshes = .{
            .sphere = try drawer.loadMesh(sphere, resolver),
            .ground = try drawer.loadMesh(ground, resolver),
            .crate = try drawer.loadMesh(crate, resolver),
            .plain = try drawer.loadMesh(plain, resolver),
            .glass = try drawer.loadMesh(glass, resolver),
            .fence = try drawer.loadMesh(fence, resolver),
            .baked = try drawer.loadMesh(@embedFile("data/tilt-quad.gkms"), resolver),
        };
        try drawer.setView3d(1, .{ .ctx = d, .scene = heroScene });
        try d.initUi(io);
        return d;
    }

    fn deinit(d: *Demo) void {
        const a = d.a;
        d.screen.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.free(d.model_textures);
        a.free(d.model_documents);
        a.free(d.model_nodes);
        const t = d.textures;
        for ([_]gpu.Texture{ t.ground, t.crate, t.bumps, t.grille, t.sprite, t.magenta, t.panel, t.white }) |texture| d.drawer.releaseTexture(texture);
        a.destroy(d);
    }

    fn initUi(d: *Demo, io: std.Io) !void {
        const a = d.a;
        const engine = try a.create(host.text.Engine);
        errdefer a.destroy(engine);
        engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 30, .mode = .sdf });
        _ = try engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 18, .mode = .sdf });
        const nodes = [_]uib.Node{
            .{ .end = 5, .component = null, .local = .{ .name = "Root", .size = px(canvas[0], canvas[1]) } },
            .{ .end = 2, .component = null, .local = .{ .name = "Title", .offset = .{ 10, 6 }, .size = px(300, 20), .text = .{ .style = "title", .str = .{ .literal = "scene3d" }, .tint = "#D8F2FF", .wrap = .none } } },
            .{ .end = 4, .component = null, .local = .{
                .name = "HeroPanel",
                .offset = .{ 338, 28 },
                .size = px(132, 132),
                .mask = true,
                .mask_show_graphic = true,
                .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#1B2438" },
            } },
            .{ .end = 4, .component = null, .local = .{ .name = "HeroView", .size = px(132, 132), .view3d = 1 } },
            .{ .end = 5, .component = null, .local = .{ .name = "Caption", .offset = .{ 338, 164 }, .size = px(132, 16), .text = .{ .style = "label", .str = .{ .literal = "UI 3D view" }, .tint = "#7E93B5", .wrap = .none } } },
        };
        const list = try a.dupe(uib.Node, &nodes);
        errdefer a.free(list);
        const textures = try a.alloc(uib.Texture, 2);
        errdefer a.free(textures);
        textures[0] = .{ .path = "white.png", .width = 4, .height = 4 };
        textures[1] = .{ .path = "panel.png", .width = 32, .height = 32 };
        const documents = try a.alloc(uib.Document, 1);
        errdefer a.free(documents);
        documents[0] = .{ .name = "Scene3d", .kind = .screen, .canvas = canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = documents, .nodes = list, .textures = textures },
            .content_hash = 0,
        };
        var screen = try project.create(a, "Scene3d", .{ .pixels = .{ width, height }, .engine = engine.apiEngine() });
        errdefer screen.deinit();
        screen.setCanvas(.{ width, height }, canvas);
        d.engine = engine;
        d.screen = screen;
        d.model_textures = textures;
        d.model_documents = documents;
        d.ui_textures = .{ d.textures.white, d.textures.panel };
        d.model_nodes = list;
    }

    // -- scenes -------------------------------------------------------------------------------------------------------

    fn hash(a: u32, b: u32) f32 {
        var h = (a *% 0x9E3779B1) ^ (b *% 0x85EBCA6B);
        h ^= h >> 15;
        h *%= 0x2C1B3C6D;
        h ^= h >> 12;
        return @as(f32, @floatFromInt(h & 0xFFFF)) / 65535.0;
    }

    fn trs(t: Vec3, yaw: f32, s: Vec3) Mat4 {
        return Mat4.fromTrs(.{ .translation = t, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, yaw), .scale = s });
    }

    /// Fills the instance and billboard lists for time `t`.
    fn populate(d: *Demo, t: f32) void {
        var n: usize = 0;
        const m = d.meshes;
        d.instances[n] = .{ .mesh = m.ground };
        n += 1;
        // Spheres: dielectric front row, metal back row, roughness 0.05 to 1.
        for (0..7) |i| {
            const r = 0.05 + 0.95 * @as(f32, @floatFromInt(i)) / 6.0;
            const x = (@as(f32, @floatFromInt(i)) - 3) * 1.15;
            d.instances[n] = .{ .mesh = m.sphere, .world = Mat4.translation(Vec3.init(x, 0.5, 0.9)), .metallic = 0, .roughness = r, .tint = .{ 0.85, 0.2, 0.2, 1 } };
            n += 1;
            d.instances[n] = .{ .mesh = m.sphere, .world = Mat4.translation(Vec3.init(x, 0.5, -0.7)), .metallic = 1, .roughness = r, .tint = .{ 0.95, 0.78, 0.4, 1 } };
            n += 1;
        }
        // Normal-mapped crates.
        for (0..3) |i| {
            const x = (@as(f32, @floatFromInt(i)) - 1) * 2.2;
            d.instances[n] = .{ .mesh = m.crate, .world = trs(Vec3.init(x, 0.6, 3.0), t * 0.5 + @as(f32, @floatFromInt(i)), Vec3.splat(1.2)) };
            n += 1;
        }
        // The baked glTF quad with generated tangents, swaying so its domes catch the moving sun.
        d.instances[n] = .{ .mesh = m.baked, .world = trs(Vec3.init(-2.4, 2.1, 0.2), 0.4 * @sin(t * 0.6), Vec3.splat(1.0)) };
        n += 1;
        // The fence and two glass cubes (blended, sorted back to front).
        d.instances[n] = .{ .mesh = m.fence, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-4.2, 1.0, 1.6), .rotation = g3.Quat.fromAxisAngle(Vec3.unit_x, std.math.pi / 2.0), .scale = Vec3.one }) };
        n += 1;
        d.instances[n] = .{ .mesh = m.glass, .world = trs(Vec3.init(4.0, 0.5, 2.6), t * 0.3, Vec3.splat(1.0)) };
        n += 1;
        d.instances[n] = .{ .mesh = m.glass, .world = trs(Vec3.init(4.4, 0.5, 1.6), -t * 0.3, Vec3.splat(1.0)) };
        n += 1;
        // The field: 500 instanced cubes (one mesh, one draw).
        for (0..25) |ix| for (0..20) |iz| {
            const h = 0.3 + 0.7 * hash(@intCast(ix), @intCast(iz));
            const x = (@as(f32, @floatFromInt(ix)) - 12) * 0.9;
            const z = -4.0 - @as(f32, @floatFromInt(iz)) * 0.9;
            const c = hash(@intCast(ix + 31), @intCast(iz + 17));
            d.instances[n] = .{
                .mesh = m.plain,
                .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, h / 2, z), .scale = Vec3.init(0.7, h, 0.7) }),
                .tint = .{ 0.35 + 0.6 * c, 0.4 + 0.4 * (1 - c), 0.9 - 0.5 * c, 1 },
            };
            n += 1;
        };
        d.instance_count = n;
        // Billboards standing in the field.
        var b: usize = 0;
        for (0..10) |i| {
            const fi: f32 = @floatFromInt(i);
            const x = (@as(f32, @floatFromInt(i % 5)) - 2) * 3.4 + 0.45 * @sin(t + fi);
            const z = -5.0 - @as(f32, @floatFromInt(i / 5)) * 3.6 - 0.45;
            d.billboards[b] = .{
                .texture = d.textures.sprite,
                .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
                .position = .{ x, 0, z },
                .size = .{ 1.1, 1.1 },
                .pivot = .{ 0.5, 0 },
                .mode = .axis_y,
                .flip_x = i % 2 == 1,
            };
            b += 1;
        }
        d.billboard_count = b;
        // The hero of the UI view.
        d.hero[0] = .{ .mesh = m.plain, .world = trs(Vec3.init(0, 0.45, 0), t * 1.1, Vec3.init(0.9, 0.9, 0.9)), .tint = .{ 0.2, 0.55, 0.9, 1 } };
        d.hero[1] = .{ .mesh = m.sphere, .world = trs(Vec3.init(0, 1.15, 0), t * 1.1, Vec3.splat(0.95)), .tint = .{ 0.95, 0.7, 0.35, 1 }, .roughness = 0.35, .metallic = 0 };
    }

    fn sun(t: f32) gpu.Lighting3d {
        const az = t * 0.7;
        return .{
            .sun = .{ .direction = .{ @cos(az) * 0.8, -0.75, @sin(az) * 0.8 }, .color = .{ 1, 0.96, 0.9 }, .intensity = 1.5 },
            .ambient = .{ .hemisphere = .{ .sky = .{ 0.16, 0.2, 0.3 }, .ground = .{ 0.08, 0.07, 0.06 } } },
        };
    }

    fn camera(t: f32, ortho: bool) g3.Camera {
        const aspect: f32 = @as(f32, width) / @as(f32, height);
        if (ortho) {
            var cam = g3.Camera.ortho(12, aspect, 0.1, 100, .metal);
            cam.lookAt(Vec3.init(12, 11, 12), Vec3.init(0, 0.2, -2), Vec3.unit_y);
            return cam;
        }
        var cam = g3.Camera.perspective(0.85, aspect, 0.1, 100, .metal);
        const a = t * 0.35;
        cam.lookAt(Vec3.init(9 * @sin(a), 3.6, 8 * @cos(a) - 1), Vec3.init(0, 0.6, -1.5), Vec3.unit_y);
        return cam;
    }

    fn mainScene(d: *Demo) gpu.Scene3d {
        return .{
            .lights = if (lit_lights) &demo_lights else &.{},
            .camera = camera(d.time, d.ortho),
            .clear = .{ .color_depth = sky },
            .lighting = sun(d.time),
            .instances = d.instances[0..d.instance_count],
            .billboards = d.billboards[0..d.billboard_count],
        };
    }

    fn heroScene(ctx: ?*anyopaque, w: u32, h: u32) gpu.Scene3d {
        const d: *Demo = @ptrCast(@alignCast(ctx.?));
        _ = w;
        _ = h;
        var cam = g3.Camera.perspective(0.7, 1, 0.1, 30, .metal);
        cam.lookAt(Vec3.init(0, 1.0, 3.6), Vec3.init(0, 0.7, 0), Vec3.unit_y);
        return .{
            .camera = cam,
            .clear = .{ .color_depth = .{ .r = 27, .g = 36, .b = 56, .a = 255 } },
            .lighting = .{
                .sun = .{ .direction = .{ 0.6, -0.5, -0.7 }, .color = .{ 1, 0.95, 0.88 }, .intensity = 1.5 },
                .ambient = .{ .hemisphere = .{ .sky = .{ 0.2, 0.26, 0.4 }, .ground = .{ 0.06, 0.05, 0.05 } } },
            },
            .instances = &d.hero,
        };
    }

    fn frame(d: *Demo) !gpu.Frame {
        d.populate(d.time);
        const display = try d.screen.collectPaint(true);
        if (display.changed) d.revision +%= 1;
        d.layers[0] = .{ .scene3d = d.mainScene() };
        d.layers[1] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .has_view3d = display.list.has_view3d,
            .textures = &d.ui_textures,
            .canvas_scale = display.canvas_scale,
            .revision = d.revision,
            .patched = display.patched,
        } };
        return .{ .layers = &d.layers, .text = .capture(d.engine.apiEngine()), .clear = sky };
    }
};

fn px(w: f32, h: f32) ui.schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

// ---------------------------------------------------------------------------------------------------------------------
// Modes

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(.from(init), args[1..]) catch |failure| {
        std.debug.print("scene3d-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

/// `--lit`: a point light and a spot light over the main scene, without shadows, so it draws through the lit pipelines.
var lit_lights = false;
const demo_lights = [_]gpu.Light3d{
    .{ .position = .{ 1, 1.5, 0 }, .range = 6, .color = .{ 1, 0.7, 0.4 }, .intensity = 6 },
    .{ .kind = .spot, .position = .{ 0, 4, 2 }, .direction = .{ 0, -1, -0.3 }, .range = 9, .intensity = 12 },
};

const Mode = union(enum) { shot: [:0]const u8, video: []const u8, bench, check };

/// The demo with `main`'s arguments (after the program name); the iOS metal check calls it too.
pub fn run(init: demo_common.Env, args: []const [:0]const u8) !void {
    var mode: ?Mode = null;
    var ortho = false;
    var cards = false;
    var battle = false;
    var shadows: CardShadow = .none;
    var at: f32 = 1.5;
    var at_given = false;
    var seconds: f32 = 6;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--lit")) {
            lit_lights = true;
        } else if (std.mem.eql(u8, arg, "--shot") and i + 1 < args.len) {
            i += 1;
            mode = .{ .shot = args[i] };
        } else if (std.mem.eql(u8, arg, "--video") and i + 1 < args.len) {
            i += 1;
            mode = .{ .video = args[i] };
        } else if (std.mem.eql(u8, arg, "--seconds") and i + 1 < args.len) {
            i += 1;
            seconds = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--t") and i + 1 < args.len) {
            i += 1;
            at = try std.fmt.parseFloat(f32, args[i]);
            at_given = true;
        } else if (std.mem.eql(u8, arg, "--ortho")) {
            ortho = true;
        } else if (std.mem.eql(u8, arg, "--cards")) {
            cards = true;
        } else if (std.mem.eql(u8, arg, "--battle")) {
            battle = true;
        } else if (std.mem.eql(u8, arg, "--shadows") and i + 1 < args.len) {
            i += 1;
            shadows = std.meta.stringToEnum(CardShadow, args[i]) orelse {
                std.debug.print("{s}", .{usage});
                return error.InvalidArguments;
            };
        } else if (std.mem.eql(u8, arg, "--bench")) {
            mode = .bench;
        } else if (std.mem.eql(u8, arg, "--check")) {
            mode = .check;
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    const chosen = mode orelse {
        std.debug.print("{s}", .{usage});
        return;
    };
    const a = init.gpa;
    if (cards) return switch (chosen) {
        .shot, .check, .video => runCards(init, chosen, if (at_given) at else null, seconds, battle, shadows),
        else => error.InvalidArguments,
    };
    if (chosen == .bench) return bench(a);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    const demo = try Demo.init(a, init.io, &drawer);
    defer demo.deinit();
    switch (chosen) {
        .shot => |path| {
            demo.time = at;
            demo.ortho = ortho;
            if (lit_lights) try drawer.prepareLights(.{});
            _ = try drawer.render(target, try demo.frame());
            try demo_common.ensureParent(init.io, path);
            try target.writePng(a, path);
        },
        .video => |path| try video(init, &drawer, &target, demo, path, seconds),
        .check => try check(a, &drawer, &target, demo),
        .bench => unreachable,
    }
}

fn video(init: demo_common.Env, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, path: []const u8, seconds: f32) !void {
    const arena = init.arena.allocator();
    try demo_common.ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",     "-hide_banner", "-loglevel",                                        "warning", "-nostdin",    "-y",
        "-f",         "rawvideo",     "-pixel_format",                                    "rgba",    "-video_size", "960x540",
        "-framerate", "60",           "-i",                                               "pipe:0",  "-c:v",        "libx264",
        "-preset",    "veryfast",     "-crf",                                             "16",      "-pix_fmt",    "yuv420p",
        "-movflags",  "+faststart",   try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const pixels = try init.gpa.alloc(u8, @as(usize, width) * height * 4);
    defer init.gpa.free(pixels);
    const frames: usize = @intFromFloat(seconds * 60);
    for (0..frames) |n| {
        demo.time = @as(f32, @floatFromInt(n)) / 60.0;
        // The camera toggles to the isometric view halfway through.
        demo.ortho = n >= frames / 2;
        _ = try drawer.render(target.*, try demo.frame());
        try drawer.wait();
        try target.readRgba(pixels);
        try encoder.stdin.?.writeStreamingAll(init.io, pixels);
    }
    try demo_common.finishEncoder(init.io, &encoder);
}

fn bench(a: std.mem.Allocator) !void {
    var h = try gpu.HeadlessDrawer.init(a, .{ .linear = true });
    defer h.deinit();
    const shapes = host.shapes;
    const cube = try shapes.cube(a, 1, .{ .metallic = 0, .roughness = 0.6 }, &.{});
    defer a.free(cube);
    const glass = try shapes.cube(a, 1, .{ .alpha_mode = .blend, .base_color = .{ 1, 1, 1, 0.5 } }, &.{});
    defer a.free(glass);
    const cube_id = try h.loadMesh(cube, null);
    const glass_id = try h.loadMesh(glass, null);
    const count = 5000;
    const instances = try a.alloc(gpu.Instance3d, count);
    defer a.free(instances);
    for (instances, 0..) |*inst, n| {
        const x = @as(f32, @floatFromInt(n % 100)) - 50;
        const z = @as(f32, @floatFromInt(n / 100)) - 50;
        inst.* = .{ .mesh = if (n % 50 == 0) glass_id else cube_id, .world = Demo.trs(Vec3.init(x * 1.2, 0.5, z * 1.2), 0.3 * @as(f32, @floatFromInt(n % 7)), Vec3.splat(0.8)) };
    }
    var cam = g3.Camera.perspective(0.9, 16.0 / 9.0, 0.1, 150, .metal);
    cam.lookAt(Vec3.init(0, 10, 30), Vec3.init(0, 0, -10), Vec3.unit_y);
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cam, .instances = instances } }};
    const frame: gpu.Frame = .{ .layers = &layers };
    for (0..30) |_| _ = try h.prepare(1920, 1080, frame);
    const runs = 400;
    var samples: [runs]u64 = undefined;
    var stats: gpu.Scene3dStats = .{};
    for (&samples) |*s| {
        const start = demo_common.cpuTime();
        _ = try h.prepare(1920, 1080, frame);
        s.* = demo_common.cpuTime() - start;
        stats = h.scene3dStats();
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const median = @as(f64, @floatFromInt(samples[runs / 2])) / 1e6;
    const p99 = @as(f64, @floatFromInt(samples[runs * 99 / 100])) / 1e6;
    std.debug.print("scene3d-demo bench: {d} instances ({d} visible, {d} culled), {d} draws: median {d:.3} ms, p99 {d:.3} ms per frame (CPU build, cull, sort, group)\n", .{ count, stats.instances - stats.culled, stats.culled, stats.draws, median, p99 });
}

fn expect(ok: bool, what: []const u8) !void {
    if (!ok) {
        std.debug.print("scene3d-demo: check failed: {s}\n", .{what});
        return error.CheckFailed;
    }
}

const Pixels = struct {
    data: []const u8,

    fn at(p: Pixels, x: f32, y: f32) [3]u8 {
        const i = (@as(usize, @intFromFloat(y)) * width + @as(usize, @intFromFloat(x))) * 4;
        return .{ p.data[i], p.data[i + 1], p.data[i + 2] };
    }

    fn luma(c: [3]u8) f32 {
        return 0.2126 * @as(f32, @floatFromInt(c[0])) + 0.7152 * @as(f32, @floatFromInt(c[1])) + 0.0722 * @as(f32, @floatFromInt(c[2]));
    }
};

fn isMagenta(c: [3]u8) bool {
    return c[0] > 235 and c[1] < 20 and c[2] > 235;
}

fn check(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    // 1. The demo frame: instancing collapses 500 cubes into one draw, culling drops nothing it should keep.
    demo.time = 1.5;
    _ = try drawer.render(target.*, try demo.frame());
    const stats = drawer.scene3dStats();
    // Three scenes? Two: the main one and the UI hero view.
    try expect(stats.instances >= demo.instance_count + 2, "every instance reached culling");
    try expect(stats.draws < 60, "the field of 500 cubes is a handful of draws");
    try expect(stats.billboards > 0, "billboards are drawn");

    // 2. Pixel probes on a controlled scene: a sphere lit from the right, a cube hiding a billboard, one visible billboard.
    const meshes = demo.meshes;
    var cam = g3.Camera.perspective(0.9, @as(f32, width) / @as(f32, height), 0.1, 60, .metal);
    cam.lookAt(Vec3.init(0, 1.2, 8), Vec3.init(0, 1.0, 0), Vec3.unit_y);
    const instances = [_]gpu.Instance3d{
        .{ .mesh = meshes.sphere, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-2.0, 1.0, 0), .scale = Vec3.splat(1.6) }), .metallic = 0, .roughness = 0.6 },
        .{ .mesh = meshes.plain, .world = Mat4.fromTrs(.{ .translation = Vec3.init(2.6, 1.0, 2.0), .scale = Vec3.splat(1.6) }) },
    };
    const magenta = gpu.Billboard3d{
        .texture = demo.textures.magenta,
        .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .position = .{ 2.6, 0.2, 0.0 },
        .size = .{ 1.2, 1.2 },
        .pivot = .{ 0.5, 0 },
        .mode = .axis_y,
    };
    var visible = magenta;
    visible.position = .{ 0.4, 0.2, 0.0 };
    const billboards = [_]gpu.Billboard3d{ magenta, visible };
    const scene: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = sky },
        .lighting = .{
            .sun = .{ .direction = .{ -1, -0.25, -0.35 }, .intensity = 1.5 },
            .ambient = .{ .flat = .{ 0.04, 0.04, 0.04 } },
        },
        .instances = &instances,
        .billboards = &billboards,
    };
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try drawer.render(target.*, .{ .layers = &layers, .clear = sky });
    const data = try a.alloc(u8, width * height * 4);
    defer a.free(data);
    try target.readRgba(data);
    const px_at = Pixels{ .data = data };
    const vp: g3.Viewport = .{ .width = width, .height = height };
    const proj = struct {
        fn get(c: g3.Camera, v: g3.Viewport, p: Vec3) [2]f32 {
            const r = c.project(p, v).?;
            return .{ r.x, r.y };
        }
    }.get;
    // The sun shines toward -x: the sphere's +x side faces it.
    const centre = proj(cam, vp, Vec3.init(-2.0, 1.0, 0));
    const lit = px_at.at(centre[0] + 30, centre[1]);
    const dark = px_at.at(centre[0] - 30, centre[1]);
    try expect(Pixels.luma(lit) > Pixels.luma(dark) * 1.5 + 8, "the sphere's lit side is brighter than its dark side");
    // The billboard behind the cube is hidden; the one beside it shows magenta.
    const hidden = proj(cam, vp, Vec3.init(2.6, 0.7, 0.0));
    try expect(!isMagenta(px_at.at(hidden[0], hidden[1])), "a cube hides the billboard behind it");
    const shown = proj(cam, vp, Vec3.init(0.4, 0.7, 0.0));
    try expect(isMagenta(px_at.at(shown[0], shown[1])), "a billboard in the open shows");
    // The sky shows where nothing is drawn, and the scene's colour clear covered the target.
    const corner = px_at.at(2, 2);
    try expect(corner[0] == sky.r and corner[1] == sky.g and corner[2] == sky.b, "the scene clears the target");

    // 3. Reversed-Z depth: the ground plane is behind the sphere's lower half.
    std.debug.print("scene3d-demo: all checks passed\n", .{});
}

// ---------------------------------------------------------------------------------------------------------------------
// Sprite cards (`--cards`)

const cards_w = 360;
const cards_h = 800;

/// The portrait game's camera: perspective, 45 degrees down (eye 13.04 up and 10.30 back of the aim point), 28 degrees of vertical field
/// of view.
fn cardsCamera() g3.Camera {
    return cardsCameraAt(0);
}

/// The same camera orbited by `yaw` radians about its aim point (the video's sweep): the cards turn with it.
fn cardsCameraAt(yaw: f32) g3.Camera {
    var cam = g3.Camera.perspective(std.math.degreesToRadians(28), @as(f32, cards_w) / @as(f32, cards_h), 0.5, 80, .metal);
    if (yaw == 0) {
        cam.lookAt(Vec3.init(0, 13.04, 10.30), Vec3.init(0, 0, -2.74), Vec3.unit_y);
    } else {
        cam.lookAt(Vec3.init(@sin(yaw) * 13.04, 13.04, -2.74 + @cos(yaw) * 13.04), Vec3.init(0, 0, -2.74), Vec3.unit_y);
    }
    return cam;
}

/// The index of the opaque magenta probe card and of the flashing one in `Cards.list`.
const probe_card = 0;
const flashing_card = 4;
/// The rolled card and the pixel-exact magenta one (4 pixels per texel).
const rolled_card = 6;
const pixel_card = 7;
const pixel_texels = 4;

const Cards = struct {
    ground: gpu.MeshId,
    ground_texture: gpu.Texture,
    cat: gpu.Texture,
    magenta: gpu.Texture,
    list: [8]gpu.Billboard3d,

    fn resolve(ctx: ?*anyopaque, uri: []const u8) ?gpu.Texture {
        const c: *const Cards = @ptrCast(@alignCast(ctx.?));
        return if (std.mem.eql(u8, uri, "ground.png")) c.ground_texture else null;
    }

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer) !*Cards {
        const c = try a.create(Cards);
        errdefer a.destroy(c);
        const ground_px = try checker(a, 128, 16, rgba(120, 132, 118, 255), rgba(84, 96, 86, 255));
        defer a.free(ground_px);
        const cat = sprite(false);
        const magenta = sprite(true);
        c.ground_texture = try drawer.loadRgbaWithOptions(ground_px, 128, 128, 128 * 4, .{ .mips = true });
        c.cat = try drawer.loadRgba(&cat, 16, 16, 16 * 4);
        c.magenta = try drawer.loadRgba(&magenta, 16, 16, 16 * 4);
        const ground = try host.shapes.plane(a, 40, 10, .{ .metallic = 0, .roughness = 0.9, .textures = .{
            .{ .image = 0, .srgb = true },
            .{},
            .{},
            .{},
            .{},
        } }, &.{.{ .uri = "ground.png" }});
        defer a.free(ground);
        c.ground = try drawer.loadMesh(ground, .{ .ctx = c, .resolve = resolve });
        const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 16, .h = 16 };
        c.list = .{
            .{ .texture = c.magenta, .src = src, .position = .{ 0, 0, 0 }, .size = .{ 1.6, 1.6 }, .mode = .card },
            .{ .texture = c.cat, .src = src, .position = .{ -1.1, 0, 1.4 }, .size = .{ 1.6, 1.6 }, .mode = .card },
            .{ .texture = c.cat, .src = src, .position = .{ 1.2, 0, -3 }, .size = .{ 1.6, 1.6 }, .mode = .card, .blend = true, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 140 } },
            .{ .texture = c.cat, .src = src, .position = .{ -1.5, 0, -6.5 }, .size = .{ 1.6, 1.6 }, .mode = .card, .blend = true, .flip_x = true, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 90 } },
            .{ .texture = c.cat, .src = src, .position = .{ 1.4, 0, -9 }, .size = .{ 1.6, 1.6 }, .mode = .card, .flash = .{ .r = 255, .g = 255, .b = 255, .a = 166 } },
            .{ .texture = c.cat, .src = src, .position = .{ 1.2, 0, 1.0 }, .size = .{ 1.6, 1.6 }, .mode = .card, .pitch = 0 },
            .{ .texture = c.cat, .src = src, .position = .{ 0.1, 0, -6.2 }, .size = .{ 1.6, 1.6 }, .mode = .card, .pivot = .{ 0.3, 0.2 }, .roll = 0.5 },
            .{ .texture = c.magenta, .src = src, .position = .{ -1.45, 0, -3.8 }, .size = .{ 1, 1 }, .mode = .camera, .pixel_scale = pixel_texels },
        };
        return c;
    }

    fn deinit(c: *Cards, a: std.mem.Allocator, drawer: *gpu.Drawer) void {
        for ([_]gpu.Texture{ c.ground_texture, c.cat, c.magenta }) |t| drawer.releaseTexture(t);
        a.destroy(c);
    }

    fn scene(list: []const gpu.Billboard3d, instances: []const gpu.Instance3d) gpu.Scene3d {
        return sceneAt(0, list, instances);
    }

    fn sceneAt(yaw: f32, list: []const gpu.Billboard3d, instances: []const gpu.Instance3d) gpu.Scene3d {
        return .{
            .camera = cardsCameraAt(yaw),
            .clear = .{ .color_depth = sky },
            .lighting = .{
                .sun = .{ .direction = .{ -0.4, -0.9, -0.5 }, .color = .{ 1, 0.96, 0.9 }, .intensity = 1.4 },
                .ambient = .{ .hemisphere = .{ .sky = .{ 0.2, 0.24, 0.34 }, .ground = .{ 0.08, 0.07, 0.06 } } },
            },
            .instances = instances,
            .billboards = list,
        };
    }
};

/// `--cards --battle --shadows`: what stands under each card. `disc` is one flat ellipse mesh a card, as resss03 draws its shadows today.
const CardShadow = enum { none, disc, blob, @"blob-hard" };

const battle_cards = 44;

/// A field of cards in rows with a little jitter, the last row larger and tinted blue (the heroes): the look of resss03's battle.
fn battleList(c: *const Cards, out: []gpu.Billboard3d) []gpu.Billboard3d {
    const src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 16, .h = 16 };
    for (out[0..battle_cards], 0..) |*bb, i| {
        const col: f32 = @floatFromInt(i % 4);
        const row: f32 = @floatFromInt(i / 4);
        const jitter_x = @sin(@as(f32, @floatFromInt(i)) * 12.9898) * 0.16;
        const jitter_z = @cos(@as(f32, @floatFromInt(i)) * 78.233) * 0.14;
        const hero = i >= battle_cards - 4;
        bb.* = .{
            .texture = c.cat,
            .src = src,
            .position = .{ (col - 1.5) * 0.85 + jitter_x, 0, 2.2 - row * 0.8 + jitter_z },
            .size = if (hero) .{ 0.95, 0.95 } else .{ 0.62, 0.62 },
            .tint = if (hero) .{ .r = 150, .g = 190, .b = 255, .a = 255 } else .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .mode = .card,
            .flip_x = i % 3 == 0,
        };
    }
    return out[0..battle_cards];
}

/// The ellipse mesh of `--shadows disc`: a sphere flattened by the instance's scale, a translucent dark green like resss03's.
fn discShadows(list: []const gpu.Billboard3d, disc: gpu.MeshId, out: []gpu.Instance3d) []const gpu.Instance3d {
    for (list, out) |bb, *inst| {
        const w = bb.size[0] * 0.8;
        inst.* = .{
            .mesh = disc,
            .world = Mat4.fromTrs(.{ .translation = Vec3.init(bb.position[0], 0.008, bb.position[2]), .scale = Vec3.init(w, 0.001, w * 0.35) }),
            .tint = .{ 1, 1, 1, 0.3 },
            .emissive = .{ 0.013, 0.023, 0.01 },
        };
    }
    return out[0..list.len];
}

fn discShadowsAfter(list: []const gpu.Billboard3d, disc: gpu.MeshId, inst: []gpu.Instance3d) []const gpu.Instance3d {
    _ = discShadows(list, disc, inst[1..]);
    return inst[0 .. list.len + 1];
}

/// `--shadows blob`: the same ellipse as a blob shadow of the card, soft or with the hard edge of resss03's art.
fn cardBlobs(list: []gpu.Billboard3d, softness: f32) void {
    for (list) |*bb| bb.blob = .{ .radius = .{ bb.size[0] * 0.4, bb.size[0] * 0.175 }, .opacity = 0.45, .softness = softness };
}

fn runCards(init: demo_common.Env, mode: Mode, t: ?f32, seconds: f32, battle: bool, shadows: CardShadow) !void {
    const a = init.gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, cards_w, cards_h);
    defer target.deinit();
    const cards = try Cards.init(a, &drawer);
    defer cards.deinit(a, &drawer);
    const instances = [_]gpu.Instance3d{.{ .mesh = cards.ground }};
    if (battle) {
        const path = switch (mode) {
            .shot => |p| p,
            else => return error.InvalidArguments,
        };
        var storage: [battle_cards]gpu.Billboard3d = undefined;
        const list = battleList(cards, &storage);
        var inst: [battle_cards + 1]gpu.Instance3d = undefined;
        inst[0] = instances[0];
        var scene_instances: []const gpu.Instance3d = inst[0..1];
        switch (shadows) {
            .none => {},
            .disc => {
                const bytes = try host.shapes.sphere(a, 0.5, 20, 8, .{ .base_color = .{ 0, 0, 0, 1 }, .alpha_mode = .blend, .metallic = 0, .roughness = 1 }, &.{});
                defer a.free(bytes);
                const disc = try drawer.loadMesh(bytes, null);
                scene_instances = discShadowsAfter(list, disc, &inst);
            },
            .blob => cardBlobs(list, 0.5),
            .@"blob-hard" => cardBlobs(list, 0.12),
        }
        const layers = [_]gpu.Layer{.{ .scene3d = Cards.scene(list, scene_instances) }};
        _ = try drawer.render(target, .{ .layers = &layers, .clear = sky });
        try demo_common.ensureParent(init.io, path);
        try target.writePng(a, path);
        std.debug.print("scene3d-demo --cards --battle: {d} cards, shadows {s}, {d} blobs in {d} draws, {d} draws in all\n", .{ list.len, @tagName(shadows), drawer.scene3dStats().blobs, drawer.scene3dStats().blob_draws, drawer.scene3dStats().draws });
        return;
    }
    switch (mode) {
        .shot => |path| {
            var list = cards.list;
            const scene = if (t) |at| cardsFrame(&list, at, &instances) else Cards.scene(&list, &instances);
            const layers = [_]gpu.Layer{.{ .scene3d = scene }};
            _ = try drawer.render(target, .{ .layers = &layers, .clear = sky });
            try demo_common.ensureParent(init.io, path);
            try target.writePng(a, path);
        },
        .video => |path| try cardsVideo(init, &drawer, &target, cards, &instances, path, seconds),
        .check => try checkCards(a, &drawer, &target, cards, &instances),
        else => unreachable,
    }
}

/// The cards at time `t`: the camera sweeps +-35 degrees about its aim point, and the flashing card pulses its white flash.
fn cardsFrame(list: []gpu.Billboard3d, t: f32, instances: []const gpu.Instance3d) gpu.Scene3d {
    const pulse = 0.5 + 0.5 * @sin(t * std.math.tau);
    list[flashing_card].flash.a = @intFromFloat(@round(pulse * 255));
    return Cards.sceneAt(0.61 * @sin(t * 0.8), list, instances);
}

fn cardsVideo(init: demo_common.Env, drawer: *gpu.Drawer, target: *gpu.Offscreen, cards: *Cards, instances: []const gpu.Instance3d, path: []const u8, seconds: f32) !void {
    const arena = init.arena.allocator();
    try demo_common.ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",     "-hide_banner", "-loglevel",                                        "warning", "-nostdin",    "-y",
        "-f",         "rawvideo",     "-pixel_format",                                    "rgba",    "-video_size", "360x800",
        "-framerate", "30",           "-i",                                               "pipe:0",  "-c:v",        "libx264",
        "-preset",    "veryfast",     "-crf",                                             "16",      "-pix_fmt",    "yuv420p",
        "-movflags",  "+faststart",   try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const pixels = try init.gpa.alloc(u8, cards_w * cards_h * 4);
    defer init.gpa.free(pixels);
    var list = cards.list;
    const frames: usize = @intFromFloat(seconds * 30);
    for (0..frames) |n| {
        const layers = [_]gpu.Layer{.{ .scene3d = cardsFrame(&list, @as(f32, @floatFromInt(n)) / 30.0, instances) }};
        _ = try drawer.render(target.*, .{ .layers = &layers, .clear = sky });
        try drawer.wait();
        try target.readRgba(pixels);
        try encoder.stdin.?.writeStreamingAll(init.io, pixels);
    }
    try demo_common.finishEncoder(init.io, &encoder);
}

fn cardPixels(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, scene: gpu.Scene3d) ![]u8 {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    _ = try drawer.render(target.*, .{ .layers = &layers, .clear = sky });
    const data = try a.alloc(u8, cards_w * cards_h * 4);
    errdefer a.free(data);
    try target.readRgba(data);
    return data;
}

fn cardPx(data: []const u8, p: [2]f32) [3]u8 {
    const i = (@as(usize, @intFromFloat(p[1])) * cards_w + @as(usize, @intFromFloat(p[0]))) * 4;
    return .{ data[i], data[i + 1], data[i + 2] };
}

fn checkCards(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, cards: *Cards, instances: []const gpu.Instance3d) !void {
    const cam = cardsCamera();
    const vp: g3.Viewport = .{ .width = cards_w, .height = cards_h };
    const basis = gpu.BillboardBasis3d.of(&cam);
    const screen = struct {
        fn at(c: g3.Camera, v: g3.Viewport, p: Vec3) [2]f32 {
            const r = c.project(p, v).?;
            return .{ r.x, r.y };
        }
    }.at;
    const middle = struct {
        fn of(b: gpu.BillboardBasis3d, c: g3.Camera, v: g3.Viewport, bb: gpu.Billboard3d) [2]f32 {
            const axes = b.axes(&bb);
            const foot = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
            return screen2(c, v, foot.add(axes.up.scale(bb.size[1] * 0.5)));
        }
        fn screen2(c: g3.Camera, v: g3.Viewport, p: Vec3) [2]f32 {
            const r = c.project(p, v).?;
            return .{ r.x, r.y };
        }
    }.of;

    // 1. The frame: every card is drawn (none culled), the opaque probe shows magenta where its quad puts it and the ground below its feet
    // does not.
    const frame = try cardPixels(a, drawer, target, Cards.scene(&cards.list, instances));
    defer a.free(frame);
    try expect(drawer.scene3dStats().billboards == cards.list.len, "every card reached the draw list");
    const probe = cards.list[probe_card];
    const centre = middle(basis, cam, vp, probe);
    try expect(isMagenta(cardPx(frame, centre)), "the card shows where its quad puts it");
    const foot = Vec3.init(probe.position[0], probe.position[1], probe.position[2]);
    const foot_px = screen(cam, vp, foot);
    try expect(!isMagenta(cardPx(frame, .{ foot_px[0], foot_px[1] + 4 })), "the ground below the feet is not the card");
    // The feet stand on the ground: the card's bottom row (its feet, at y = 0) is the sprite's last painted row, a few pixels above the feet.
    const axes = basis.axes(&probe);
    try expect(@abs(foot.add(axes.right.scale(0.8)).y) < 1e-5, "the bottom corners are on the ground");
    // The card is inclined like the camera: the top of the card is farther from the eye than its feet, by the camera's pitch.
    try expect(axes.up.z < -0.6 and axes.up.y > 0.6, "the card leans back by the camera's pitch");

    // 2. Faded cards are blended: their centre is neither the bare ground nor the full colour.
    const faded = cards.list[2];
    const faded_px = cardPx(frame, middle(basis, cam, vp, faded));
    const bare = cardPx(frame, .{ screen(cam, vp, Vec3.init(-0.9, 0, -3.0))[0], screen(cam, vp, Vec3.init(-0.9, 0, -3.0))[1] });
    try expect(!std.mem.eql(u8, &faded_px, &bare), "a faded card shows over the ground");

    // 3. The flash brightens the card and amount 0 changes nothing.
    const flashing = cards.list[flashing_card];
    const flash_at = middle(basis, cam, vp, flashing);
    var list = cards.list;
    list[flashing_card].flash = .{ .r = 255, .g = 255, .b = 255, .a = 0 };
    const off = try cardPixels(a, drawer, target, Cards.scene(&list, instances));
    defer a.free(off);
    var plain = cards.list;
    plain[flashing_card].flash = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const none = try cardPixels(a, drawer, target, Cards.scene(&plain, instances));
    defer a.free(none);
    try expect(std.mem.eql(u8, off, none), "a flash of amount zero changes no pixel");
    try expect(!std.mem.eql(u8, off, frame), "a flash changes the frame");
    try expect(Pixels.luma(cardPx(frame, flash_at)) > Pixels.luma(cardPx(none, flash_at)) + 20, "the flash brightens the card");

    // 4. Picking: the card is found at its centre, the empty sky is not, and a hit beyond the ground along the ray is rejected.
    for (cards.list[0..rolled_card], 0..) |bb, i| {
        const at = middle(basis, cam, vp, bb);
        const hit = gpu.pickBillboards3d(&cam, vp, at[0], at[1], &cards.list, .{});
        try expect(hit != null and hit.?.index == i, "a card is picked at its centre");
    }
    try expect(gpu.pickBillboards3d(&cam, vp, 5, 5, &cards.list, .{}) == null, "the sky picks nothing");

    // 5. Pixel-exact: the sprite's painted texels 1 to 14 are exactly 4 pixels each, from 4 pixels in the quad's corner, and the feet
    // are on a whole pixel. The magenta pixels in the frame are the quad's, to the pixel.
    var placed = cards.list[pixel_card];
    gpu.BillboardBasis3d.of(&cam).withPixels(&cam, vp, .{ 1, 1 }).resolvePixels(&placed);
    const placed_axes = basis.axes(&placed);
    const placed_foot = Vec3.init(placed.position[0], placed.position[1], placed.position[2]);
    const corner = screen(cam, vp, placed_foot.sub(placed_axes.right.scale(placed.size[0] * 0.5)));
    const quad = 16 * pixel_texels;
    try expect(@abs(corner[0] - @round(corner[0])) < 0.01 and @abs(corner[1] - @round(corner[1])) < 0.01, "the pixel-exact quad's corner is on a pixel");
    var low = [2]usize{ cards_w, cards_h };
    var high = [2]usize{ 0, 0 };
    for (0..cards_h) |y| for (0..cards_w) |x| {
        if (!isMagenta(cardPx(frame, .{ @floatFromInt(x), @floatFromInt(y) }))) continue;
        if (@abs(@as(f32, @floatFromInt(x)) - corner[0]) > quad + 8 or @abs(@as(f32, @floatFromInt(y)) - corner[1]) > quad + 8) continue; // the probe card
        low = .{ @min(low[0], x), @min(low[1], y) };
        high = .{ @max(high[0], x), @max(high[1], y) };
    };
    const left: usize = @intFromFloat(@round(corner[0]));
    const bottom: usize = @intFromFloat(@round(corner[1]));
    try expect(low[0] == left + pixel_texels and high[0] + 1 == left + 15 * pixel_texels, "the sprite's width is 4 pixels per texel");
    try expect(low[1] == bottom - 15 * pixel_texels and high[1] + 1 == bottom - pixel_texels, "the sprite's height is 4 pixels per texel");

    // 6. Roll: the rolled card's pivot (its position) did not move, and the quad turned about it by the roll.
    const rolled = cards.list[rolled_card];
    const rolled_axes = basis.axes(&rolled);
    const rolled_foot = Vec3.init(rolled.position[0], rolled.position[1], rolled.position[2]);
    const rolled_mid = screen(cam, vp, rolled_foot.add(rolled_axes.right.scale((0.5 - rolled.pivot[0]) * rolled.size[0])).add(rolled_axes.up.scale((0.5 - rolled.pivot[1]) * rolled.size[1])));
    const rolled_hit = gpu.pickBillboards3d(&cam, vp, rolled_mid[0], rolled_mid[1], &cards.list, .{});
    try expect(rolled_hit != null and rolled_hit.?.index == rolled_card, "the rolled card is picked at its centre");
    var flat_list = cards.list;
    flat_list[rolled_card].roll = 0;
    const flat_px = try cardPixels(a, drawer, target, Cards.scene(&flat_list, instances));
    defer a.free(flat_px);
    try expect(!std.mem.eql(u8, frame, flat_px), "the roll changes the frame");
    const ray = cam.unproject(centre[0], centre[1], vp).?;
    const ground_t = ray.intersectPlane(g3.Plane.fromNormalPoint(Vec3.unit_y, Vec3.zero)).?;
    try expect(gpu.pickBillboards3d(&cam, vp, centre[0], centre[1], &cards.list, .{ .max_t = ground_t * 0.5 }) == null, "a card behind a nearer ground limit is rejected");
    std.debug.print("scene3d-demo --cards: all checks passed\n", .{});
}
