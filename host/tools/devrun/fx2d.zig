//! The 2D effects scene of the device run (GKIT-116.19, docs/host.md "2D effects on a phone"): the worst case of a 2D effects game
//! made from GabKit's own pieces. 63 blocks with sprite materials (cracks, outline, and two custom shaders: an ember edge and a ward
//! shell), 30 shots with stretched comet trails, 30 critical hits (stretched sparks, a ring and a glow, each a built-in particle shape),
//! beams, lightning bolts, aim lines and polylines, floating damage numbers and block counts, a shower of sprite debris on the instanced
//! particle layer, and a reward flight with its counter.
//!
//! Everything is a pure function of the time `t`: particles use `particles.stateless`, text uses labels with an age, beams take the clock.
//! Positions are in a 720 x 1600 canvas that `View2d.fit` maps onto the drawable.
const std = @import("std");
const host = @import("gk_host");
const particles = @import("gk_particles");
const motion = @import("gk_motion");
const gpu = host.gpu;
const draw = host.ui.draw;
const Color = draw.Color;

pub const canvas: [2]f32 = .{ 720, 1600 };
const cols = 7;
const rows = 9;
pub const max_blocks = cols * rows;
const pitch = 96;
const block_size = 88;
const grid_x = 28;
const grid_y = 300;
const max_trails = 30;
const max_crits = 30;
pub const max_debris = 256;
const shape_capacity = 4096;
const particle_capacity = 2048;
const world_capacity = shape_capacity + 2 * max_blocks + 8;
const reward_icons = 8;

/// What the scene draws. Every part can be switched off to see its cost alone.
pub const Options = struct {
    blocks: u32 = max_blocks,
    /// Blocks wear their state materials. False draws every block with the default material.
    materials: bool = true,
    /// Which materials `materials` allows, one bit each: `kind.heat`, `kind.cracks`, `kind.outline`, `kind.ward`.
    kinds: u4 = 15,
    trails: u32 = max_trails,
    crits: u32 = max_crits,
    beams: bool = true,
    text: bool = true,
    /// How many block numbers `text` draws, over the first blocks' places even when `blocks` is 0. Null draws one per block.
    /// It lets a variant measure the labels alone.
    labels: ?u32 = null,
    reward: bool = true,
    debris: u32 = 128,
};

pub const kind = struct {
    pub const heat: u4 = 1;
    pub const cracks: u4 = 2;
    pub const outline: u4 = 4;
    pub const ward: u4 = 8;
};

/// What one frame held, for the report.
pub const Counts = struct {
    blocks: u32 = 0,
    materials: u32 = 0,
    particles: u32 = 0,
    shapes: u32 = 0,
    debris: u32 = 0,
    labels: u32 = 0,
};

const gold: [4]f32 = .{ 1, 0.8, 0.3, 1 };
const ember: [4]f32 = .{ 1, 0.55, 0.2, 1 };

// The effects. Sizes and speeds are canvas pixels.
const trail_fx: particles.Effect = .{
    .duration = 0.4,
    .looping = true,
    .lifetime = .{ .range = .{ 0.18, 0.3 } },
    .emission = .{ .rate = 40 },
    .speed = .{ .range = .{ 40, 120 } },
    .size = .{ .range = .{ 14, 26 } },
    .size_y = .{ .constant = 5 },
    .color = .{ .constant = ember },
    .shape = .{ .kind = .point, .angle = 90, .spread = 25 },
    .over_lifetime = .{ .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
    .texture = .{ .builtin = .comet },
    .renderer = .{ .blend = .additive, .stretch = .{ .length = 1, .speed = 0.03 } },
    .max_particles = 32,
};
const sparks_fx: particles.Effect = .{
    .duration = 0.7,
    .looping = true,
    .lifetime = .{ .range = .{ 0.25, 0.4 } },
    .emission = .{ .bursts = &.{.{ .time = 0, .count = 10 }} },
    .speed = .{ .range = .{ 180, 320 } },
    .drag = 3,
    .size = .{ .constant = 22 },
    .size_y = .{ .constant = 4 },
    .color = .{ .constant = gold },
    .shape = .{ .kind = .circle, .radius = 6, .random_direction = true },
    .over_lifetime = .{ .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
    .texture = .{ .builtin = .pill },
    .renderer = .{ .blend = .additive, .stretch = .{ .length = 1.5, .speed = 0.02 } },
    .max_particles = 16,
};
const ring_fx: particles.Effect = .{
    .duration = 0.7,
    .looping = true,
    .lifetime = .{ .constant = 0.35 },
    .emission = .{ .bursts = &.{.{ .time = 0, .count = 1 }} },
    .size = .{ .constant = 70 },
    .color = .{ .constant = .{ 1, 0.9, 0.5, 1 } },
    .over_lifetime = .{ .size = .{ .curve = &.{ .{ 0, 0.2 }, .{ 1, 1 } } }, .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
    .texture = .{ .builtin = .ring, .stroke = 0.15 },
    .renderer = .{ .blend = .additive },
    .max_particles = 2,
};
const glow_fx: particles.Effect = .{
    .duration = 0.7,
    .looping = true,
    .lifetime = .{ .constant = 0.3 },
    .emission = .{ .bursts = &.{.{ .time = 0, .count = 1 }} },
    .size = .{ .constant = 110 },
    .color = .{ .constant = gold },
    .over_lifetime = .{ .alpha = .{ .curve = &.{ .{ 0, 1 }, .{ 1, 0 } } } },
    .texture = .{ .builtin = .glow },
    .renderer = .{ .blend = .additive },
    .max_particles = 2,
};

fn hash(n: u32) u32 {
    var h = n *% 0x9e3779b1;
    h ^= h >> 15;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    return h;
}

fn unit(n: u32) f32 {
    return @as(f32, @floatFromInt(hash(n) >> 8)) / 16777216.0;
}

fn px(r: u8, g: u8, b: u8, a: u8) [4]u8 {
    return .{ r, g, b, a };
}

/// A 32 x 32 block: a rounded face with a light top edge and a dark bottom edge.
fn blockArt() [32 * 32 * 4]u8 {
    var out: [32 * 32 * 4]u8 = undefined;
    for (0..32) |y| for (0..32) |x| {
        const fx: f32 = @as(f32, @floatFromInt(x)) + 0.5 - 16;
        const fy: f32 = @as(f32, @floatFromInt(y)) + 0.5 - 16;
        const dx = @abs(fx) - 11;
        const dy = @abs(fy) - 11;
        const d = @sqrt(@max(dx, 0) * @max(dx, 0) + @max(dy, 0) * @max(dy, 0)) + @min(@max(dx, dy), 0) - 4;
        var c: [4]u8 = px(0, 0, 0, 0);
        if (d < 0.5) {
            const edge = d > -2;
            const shade: f32 = if (fy < -8) 1.15 else if (fy > 8) 0.75 else 1;
            const v: u8 = @intFromFloat(std.math.clamp((if (edge) @as(f32, 235) else 200) * shade, 0, 255));
            c = px(v, v, v, 255);
        }
        out[(y * 32 + x) * 4 ..][0..4].* = c;
    };
    return out;
}

/// A tiling crack mask: a few thin lines, 255 for early cracks and 128 for heavy ones.
fn crackArt() [32 * 32 * 4]u8 {
    var out: [32 * 32 * 4]u8 = undefined;
    for (0..32) |y| for (0..32) |x| {
        const i: i32 = @intCast(x);
        const j: i32 = @intCast(y);
        const early = @abs(i - j) < 1 or @abs(i + j - 31) < 1 and j < 16;
        const heavy = @abs(i - 2 * j + 8) < 1 or @abs(2 * i - j - 6) < 1;
        const v: u8 = if (early) 255 else if (heavy) 128 else 0;
        out[(y * 32 + x) * 4 ..][0..4].* = px(v, v, v, 255);
    };
    return out;
}

const HeatParams = extern struct { ink: [4]f32, timing: [4]f32 };
const WardParams = extern struct { ink: [4]f32, shell: [4]f32 };

fn code(comptime name: []const u8) [2][]const u8 {
    return .{ @embedFile("fx2d/" ++ name ++ ".spv"), @embedFile("fx2d/" ++ name ++ ".msl") };
}

pub const Fx2d = struct {
    a: std.mem.Allocator,
    drawer: gpu.Drawer,
    engine: host.text.Engine,
    text: host.WorldText,
    pop_style: host.ui.text_api.StyleId,
    small_style: host.ui.text_api.StyleId,
    block_tex: gpu.Texture,
    crack_tex: gpu.Texture,
    sheet: gpu.SpriteSheet,
    heat_id: gpu.MaterialId,
    ward_id: gpu.MaterialId,
    outline: gpu.Material,
    base_mats: [max_blocks]gpu.Material = undefined,
    ward_mats: [max_blocks]gpu.Material = undefined,
    has_base: [max_blocks]bool = @splat(false),
    has_ward: [max_blocks]bool = @splat(false),
    world: []gpu.World,
    shape_buf: []gpu.Shape,
    parts: []particles.Instance,
    debris: []gpu.ParticleInstance,
    layers: [3]gpu.Layer = undefined,
    counts: Counts = .{},

    pub fn create(a: std.mem.Allocator, io: std.Io, device: gpu.Device) !*Fx2d {
        const f = try a.create(Fx2d);
        errdefer a.destroy(f);
        f.a = a;
        f.counts = .{};
        f.has_base = @splat(false);
        f.has_ward = @splat(false);
        f.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 4096, .linear = true, .gpu_timing = true });
        errdefer f.drawer.deinit();
        try f.drawer.enableMaterials();
        try f.drawer.enableShapes();
        f.heat_id = try f.drawer.registerMaterial(.{
            .name = "heat",
            .abi = gpu.material_abi,
            .samplers = 1,
            .fragment = code("heat.frag"),
            .fragment_array = code("heat-array.frag"),
            .fragment_straight = code("heat-straight.frag"),
            .fragment_straight_array = code("heat-straight-array.frag"),
        });
        f.ward_id = try f.drawer.registerMaterial(.{
            .name = "ward",
            .abi = gpu.material_abi,
            .samplers = 1,
            .fragment = code("ward.frag"),
            .fragment_array = code("ward-array.frag"),
            .fragment_straight = code("ward-straight.frag"),
            .fragment_straight_array = code("ward-straight-array.frag"),
        });
        const block = blockArt();
        f.block_tex = try f.drawer.loadRgba(&block, 32, 32, 32 * 4);
        errdefer f.drawer.releaseTexture(f.block_tex);
        const crack = crackArt();
        f.crack_tex = try f.drawer.loadRgba(&crack, 32, 32, 32 * 4);
        errdefer f.drawer.releaseTexture(f.crack_tex);
        f.outline = .outline(.{ .r = 255, .g = 230, .b = 120, .a = 255 }, 2);

        const Region = extern struct { page: u16, x: u16, y: u16, w: u16, h: u16, trim_x: u16, trim_y: u16, source_w: u16, source_h: u16, reserved: u16 = 0, pivot_x: f32, pivot_y: f32 };
        const Set = struct {
            pages: [1]struct { width: u32, height: u32 } = .{.{ .width = 48, .height = 64 }},
            regions: []const Region,
        };
        const regions = [_]Region{
            .{ .page = 0, .x = 0, .y = 0, .w = 48, .h = 64, .trim_x = 0, .trim_y = 0, .source_w = 48, .source_h = 64, .pivot_x = 24, .pivot_y = 32 },
            .{ .page = 0, .x = 4, .y = 6, .w = 20, .h = 24, .trim_x = 0, .trim_y = 0, .source_w = 20, .source_h = 24, .pivot_x = 10, .pivot_y = 12 },
        };
        f.sheet = try f.drawer.loadSpriteSheet(Set{ .regions = &regions }, &.{@embedFile("sheet.png")}, .{});
        errdefer f.drawer.releaseSpriteSheet(f.sheet);

        f.engine = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer f.engine.deinit();
        f.pop_style = try f.engine.addStyle(.{ .name = "pop", .fonts = host.text.bundled_fonts, .size = 28, .mode = .sdf });
        f.small_style = try f.engine.addStyle(.{ .name = "small", .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
        try f.engine.reserveText(.{ .classes = &.{host.WorldText.layout_class}, .atlas_entries = 256 });
        _ = try f.engine.prewarmSet(.{ .glyphs = "0123456789+-x" });
        f.text = try .init(a, .{ .pops = 4, .labels = 192, .glyphs = 2048 });
        errdefer f.text.deinit();

        f.world = try a.alloc(gpu.World, world_capacity);
        errdefer a.free(f.world);
        f.shape_buf = try a.alloc(gpu.Shape, shape_capacity);
        errdefer a.free(f.shape_buf);
        f.parts = try a.alloc(particles.Instance, particle_capacity);
        errdefer a.free(f.parts);
        f.debris = try a.alloc(gpu.ParticleInstance, max_debris);
        errdefer a.free(f.debris);
        return f;
    }

    pub fn destroy(f: *Fx2d) void {
        const a = f.a;
        a.free(f.debris);
        a.free(f.parts);
        a.free(f.shape_buf);
        a.free(f.world);
        f.text.deinit();
        f.engine.deinit();
        f.drawer.releaseSpriteSheet(f.sheet);
        f.drawer.releaseTexture(f.crack_tex);
        f.drawer.releaseTexture(f.block_tex);
        f.drawer.deinit();
        a.destroy(f);
    }

    fn blockCentre(i: usize) [2]f32 {
        const c: f32 = @floatFromInt(i % cols);
        const r: f32 = @floatFromInt(i / cols);
        return .{ grid_x + c * pitch + block_size / 2, grid_y + r * pitch + block_size / 2 };
    }

    /// Builds the frame for time `t` (seconds) in a drawable of `pixels`. The frame points into the scene's own buffers and stays valid
    /// until the next call.
    pub fn frame(f: *Fx2d, t: f32, pixels: [2]f32, o: Options) !gpu.Frame {
        var whole = host.profiler.scope("fx2d.build");
        defer whole.end();
        const v = host.View2d.fit(pixels, canvas, .{});
        const view: host.particles.View = .{ .origin = v.origin, .scale = v.scale };
        f.counts = .{};
        f.text.clear();
        var n: usize = 0;
        n += f.blocks(t, v, o, f.world[n..]);
        var shape_n: usize = 0;
        var part_n: usize = 0;
        {
            var s = host.profiler.scope("fx2d.particles");
            defer s.end();
            part_n = f.emitParticles(t, o);
            f.counts.particles = @intCast(part_n);
            shape_n += host.particles.shapes(f.shape_buf[shape_n..], f.parts[0..part_n], view);
            for (0..@min(o.trails, max_trails)) |j| {
                f.shape_buf[shape_n] = .disc(v.toScreen(shotPos(@intCast(j), t)), 6 * v.scale, .{ .r = 255, .g = 235, .b = 190, .a = 255 });
                shape_n += 1;
            }
        }
        {
            var s = host.profiler.scope("fx2d.beams");
            defer s.end();
            if (o.beams) shape_n += beams(t, v, f.shape_buf[shape_n..]);
            if (o.reward) shape_n += rewardShapes(t, v, f.shape_buf[shape_n..]);
        }
        f.counts.shapes = @intCast(shape_n);
        for (f.shape_buf[0..shape_n]) |s| {
            f.world[n] = .{ .shape = s };
            n += 1;
        }
        var layers: usize = 0;
        f.layers[layers] = .{ .world = f.world[0..n] };
        layers += 1;
        const debris_n = f.debrisInstances(t, v, o);
        f.counts.debris = @intCast(debris_n);
        if (debris_n != 0) {
            f.layers[layers] = .{ .particles = .{ .sheet = f.sheet, .instances = f.debris[0..debris_n], .filter = .point } };
            layers += 1;
        }
        if (o.text) {
            var s = host.profiler.scope("fx2d.text");
            defer s.end();
            f.texts(t, o);
            f.counts.labels = @intCast(f.text.label_len);
            f.layers[layers] = try f.text.layer(f.engine.apiEngine(), v);
            layers += 1;
        }
        return .{ .clear = .{ .r = 22, .g = 26, .b = 42, .a = 255 }, .layers = f.layers[0..layers], .text = gpu.Text.capture(f.engine.apiEngine()) };
    }

    /// The blocks, each drawn in grid order with the material its state asks for. Returns the world entries written.
    fn blocks(f: *Fx2d, t: f32, v: host.View2d, o: Options, out: []gpu.World) usize {
        var s = host.profiler.scope("fx2d.blocks");
        defer s.end();
        var n: usize = 0;
        const count = @min(o.blocks, max_blocks);
        for (0..count) |i| {
            const idx: u32 = @intCast(i);
            const h = hash(idx);
            const rect = v.rect(.{ .x = grid_x + @as(f32, @floatFromInt(i % cols)) * pitch, .y = grid_y + @as(f32, @floatFromInt(i / cols)) * pitch, .w = block_size, .h = block_size });
            const hue: [3]u8 = .{ @intCast(120 + (h & 127)), @intCast(120 + ((h >> 7) & 127)), @intCast(120 + ((h >> 14) & 127)) };
            var sprite: gpu.Sprite = .{
                .texture = f.block_tex,
                .src = .{ .x = 0, .y = 0, .w = 32, .h = 32 },
                .dst = rect,
                .tint = .{ .r = hue[0], .g = hue[1], .b = hue[2], .a = 255 },
            };
            // A block that is hit flashes white; the weight is per sprite, so it never breaks a run.
            if (unit(idx + 900) < 0.1) sprite.flash = .{ .r = 255, .g = 255, .b = 255, .a = @intFromFloat(255 * (0.5 + 0.5 * @sin(t * 12 + @as(f32, @floatFromInt(i))))) };
            f.has_base[i] = false;
            f.has_ward[i] = false;
            if (o.materials) {
                const seconds = t;
                const phase = unit(idx + 31) * 6.28;
                if (i % 7 == 3 and o.kinds & kind.heat != 0) {
                    f.base_mats[i] = .custom(f.heat_id, HeatParams{ .ink = .{ 1, 0.5, 0.15, 1.2 }, .timing = .{ seconds, phase, 0, 0 } }, 0, null);
                    f.has_base[i] = true;
                } else if (i % 6 == 1 and i != 61 and o.kinds & kind.cracks != 0) {
                    const damage: f32 = if (i % 12 == 1) 0.8 else 0.4;
                    f.base_mats[i] = .cracks(f.crack_tex, damage, .{ .r = 30, .g = 20, .b = 20, .a = 220 }, .{ .r = 255, .g = 255, .b = 255, .a = 90 }, .{ @floatFromInt(h % 32), @floatFromInt((h >> 5) % 32) });
                    f.has_base[i] = true;
                } else if (i % 5 == 2 and o.kinds & kind.outline != 0) {
                    f.base_mats[i] = f.outline;
                    f.has_base[i] = true;
                }
                if (i % 10 == 4 and o.kinds & kind.ward != 0) {
                    f.ward_mats[i] = .custom(f.ward_id, WardParams{ .ink = .{ 0.4, 0.9, 1, 0.8 }, .shell = .{ @floatFromInt(1 + i % 3), seconds, phase, 0 } }, 0, null);
                    f.has_ward[i] = true;
                }
            }
            if (f.has_base[i]) {
                sprite.material = &f.base_mats[i];
                f.counts.materials += 1;
            }
            out[n] = .{ .sprite = sprite };
            n += 1;
            if (f.has_ward[i]) {
                var shell = sprite;
                shell.flash = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
                shell.material = &f.ward_mats[i];
                out[n] = .{ .sprite = shell };
                n += 1;
                f.counts.materials += 1;
            }
            f.counts.blocks += 1;
        }
        return n;
    }

    fn shotPos(j: u32, t: f32) [2]f32 {
        const x = 40 + @as(f32, @floatFromInt(j)) * 21.5;
        const travel = @mod(t * 640 + unit(j + 70) * 1100, 1180);
        return .{ x, 1480 - travel };
    }

    fn emitParticles(f: *Fx2d, t: f32, o: Options) usize {
        var n: usize = 0;
        const view_trails = @min(o.trails, max_trails);
        for (0..view_trails) |j| {
            const at = shotPos(@intCast(j), t);
            n += particles.stateless.emit(&trail_fx, .{ .seed = j, .at = at }, t + unit(@intCast(j)) * 0.4, f.parts[n..]);
        }
        const view_crits = @min(o.crits, max_crits);
        for (0..view_crits) |j| {
            const at = blockCentre((j * 2) % @max(o.blocks, 1));
            const now = t + unit(@intCast(j + 200)) * 0.7;
            const opts: particles.stateless.Options = .{ .seed = 1000 + j, .at = at };
            n += particles.stateless.emit(&sparks_fx, opts, now, f.parts[n..]);
            n += particles.stateless.emit(&ring_fx, opts, now, f.parts[n..]);
            n += particles.stateless.emit(&glow_fx, opts, now, f.parts[n..]);
        }
        return n;
    }

    fn pt(v: host.View2d, p: [2]f32) [2]f32 {
        return v.toScreen(p);
    }

    /// Three beams, four lightning bolts, two aim lines and two polylines. Returns the shapes written.
    fn beams(t: f32, v: host.View2d, out: []gpu.Shape) usize {
        var n: usize = 0;
        const s = v.scale;
        const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        const targets = [_]usize{ 10, 24, 38 };
        for (targets, 0..) |target, k| {
            const kk: f32 = @floatFromInt(k);
            const beam: gpu.Beam = .{
                .from = pt(v, .{ 120 + kk * 240, 1560 }),
                .to = pt(v, blockCentre(target)),
                .width = 8 * s,
                .core = white,
                .glow = .{ .r = 80, .g = 160, .b = 255, .a = 200 },
                .scroll = .{ .color = .{ .r = 200, .g = 230, .b = 255, .a = 255 }, .on = 24 * s, .off = 30 * s, .speed = 260 * s },
                .time = t,
            };
            n += beam.emit(out[n..][0..gpu.Beam.max_shapes]).len;
        }
        for (0..4) |k| {
            const bolt: gpu.Bolt = .{
                .from = pt(v, blockCentre(3 + k * 14)),
                .to = pt(v, blockCentre(31 + k * 7)),
                .width = 5 * s,
                .core = white,
                .glow = .{ .r = 190, .g = 120, .b = 255, .a = 220 },
                .seed = @intCast(k + 1),
                .time = t,
                .detail = 3,
            };
            n += bolt.emit(out[n..][0..gpu.Bolt.max_shapes]).len;
        }
        for (0..2) |k| {
            const kk: f32 = @floatFromInt(k);
            const aim: gpu.AimLine = .{
                .from = pt(v, .{ 200 + kk * 320, 1500 }),
                .to = pt(v, blockCentre(52 + k * 5)),
                .width = 4 * s,
                .color = .{ .r = 255, .g = 90, .b = 90, .a = 220 },
                .on = 16 * s,
                .off = 12 * s,
                .speed = 90 * s,
                .time = t,
                .end_gap = 30 * s,
                .target_radius = 34 * s,
            };
            n += aim.emit(out[n..][0..gpu.AimLine.max_shapes]).len;
        }
        for (0..2) |k| {
            var pts: [10][2]f32 = undefined;
            for (&pts, 0..) |*p, i| {
                const fi: f32 = @floatFromInt(i);
                p.* = pt(v, .{ 80 + fi * 62 + @as(f32, @floatFromInt(k)) * 30, 1230 + @as(f32, @floatFromInt(k)) * 70 + 26 * @sin(t * 3 + fi * 0.9) });
            }
            const line: gpu.Polyline = .{ .points = &pts, .width = 10 * s, .width_end = 3 * s, .color = .{ .r = 255, .g = 200, .b = 80, .a = 255 }, .color_end = .{ .r = 255, .g = 80, .b = 40, .a = 160 } };
            n += line.emit(out[n..][0..gpu.Polyline.max_shapes]).len;
        }
        return n;
    }

    fn flightAge(t: f32, flight: motion.RewardFlight) f32 {
        return @mod(t, flight.settledAt() + 1.2);
    }

    fn rewardFlight() motion.RewardFlight {
        return .{ .count = reward_icons, .to = .{ 600, 150 } };
    }

    fn rewardShapes(t: f32, v: host.View2d, out: []gpu.Shape) usize {
        const flight = rewardFlight();
        const age = flightAge(t, flight);
        var n: usize = 0;
        const s = v.scale;
        for (0..reward_icons) |i| {
            const rest: [2]f32 = .{ 200 + @as(f32, @floatFromInt(i)) * 40, 1000 };
            const icon = flight.icon(i, age, rest);
            if (!icon.visible) continue;
            const p = pt(v, icon.pos);
            const r = 22 * icon.scale * s;
            out[n] = .disc(p, r, .{ .r = 255, .g = 205, .b = 60, .a = 255 });
            out[n + 1] = .ring(p, r, 3 * s, .{ .r = 150, .g = 90, .b = 20, .a = 255 });
            n += 2;
        }
        return n;
    }

    fn debrisInstances(f: *Fx2d, t: f32, v: host.View2d, o: Options) usize {
        const count = @min(o.debris, max_debris);
        for (f.debris[0..count], 0..) |*p, i| {
            const k: u32 = @intCast(i);
            const life = @mod(t * 0.8 + unit(k), 1.0);
            const origin = blockCentre((i * 5) % max_blocks);
            const dir = unit(k + 50) * 6.28;
            const speed = 80 + 220 * unit(k + 90);
            const x = origin[0] + @cos(dir) * speed * life;
            const y = origin[1] + @sin(dir) * speed * life + 400 * life * life;
            const at = v.toScreen(.{ x, y });
            p.* = .{
                .x = at[0],
                .y = at[1],
                .scale = (0.35 + 0.3 * unit(k + 7)) * v.scale,
                .rotation = life * 9 + unit(k + 3) * 6.28,
                .region = @intCast(i % 2),
                .tint = gpu.ParticleInstance.packColor(.{ .r = 255, .g = @intCast(150 + (i * 3) % 100), .b = 90, .a = @intFromFloat(255 * (1 - life)) }),
                .reserved = 0,
            };
        }
        return count;
    }

    /// Block numbers, a damage number over each critical hit and the reward counter.
    fn texts(f: *Fx2d, t: f32, o: Options) void {
        const ink: Color = .{ .r = 20, .g = 20, .b = 30, .a = 255 };
        const small: host.WorldText.Look = .{ .style = f.small_style, .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .outline = .{ .width = 1.5, .color = ink } };
        for (0..@min(o.labels orelse o.blocks, max_blocks)) |i| {
            const c = blockCentre(i);
            f.text.label(.{ .at = c, .value = @intCast(10 + hash(@intCast(i)) % 900), .look = small });
        }
        const crit: host.WorldText.Look = .{ .style = f.pop_style, .color = .{ .r = 255, .g = 205, .b = 60, .a = 255 }, .outline = .{ .width = 2, .color = ink }, .life = 0.9, .rise = 60 };
        for (0..@min(o.crits, max_crits)) |j| {
            const c = blockCentre((j * 2) % @max(o.blocks, 1));
            const age = @mod(t + unit(@intCast(j + 400)) * 0.9, 1.0);
            f.text.label(.{ .at = .{ c[0], c[1] - 30 }, .value = @intCast(1000 + j * 77), .age = age, .look = crit });
        }
        if (o.reward) {
            const flight = rewardFlight();
            const age = flightAge(t, flight);
            const shown = flight.counter(age, 4000, 5200);
            const counter: host.WorldText.Look = .{ .style = f.pop_style, .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .outline = .{ .width = 2, .color = ink }, .scale = flight.ring(age), .prefix = "x" };
            f.text.label(.{ .at = flight.to, .value = shown, .look = counter });
        }
    }
};
