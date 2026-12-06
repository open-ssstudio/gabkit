//! Turns `gk_particles` draw instances into the host's sprite draws: `particleLayers` fills `gpu.ParticleInstance`s for
//! the instanced particle layer (the default path), `world` fills `gpu.World` commands, `spriteInstances` fills
//! `gpu.SpriteInstance`s for the army sprite layer. The caller submits the result in a layer.
//!
//! Like `Drawer.loadSpriteSet`, it takes the instances and the sprite set structurally (`particles.Instance`,
//! `anim.SpriteSet`), so the host package imports neither module and a game keeps one build of each.
//!
//! Built-in shapes (`Instance.builtin`, `particles.Builtin`) need no sprite: `shapes` writes them as `gpu.Shape`s, and `world` puts
//! them into the command list in place. The particle layer, the army layer and UI particle nodes skip them. Draw them with
//! `Drawer.enableShapes()` on.
//!
//! A particle's position is the centre of its untrimmed sprite frame, and `Instance.size` is the longer edge of that
//! frame in pixels, so trimmed and off-centre-pivot sprites still rotate and scale about the same point.

const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const draw = host.ui.draw;

/// `anim.Alpha.premultiplied` in a sprite set's page records. The host does not import `gk_anim`, so tools that do
/// (the preview) assert at compile time that this still equals the enum.
pub const alpha_premultiplied: u32 = 0;

/// Caller-owned counters, so the adapter holds no global state. An instance naming a region the set does not have is a
/// bug in the effect or the wrong set: it is counted here for the caller to report, and `world` draws it as a solid
/// square while `particleInstances` and `spriteInstances` skip it.
/// `solids` counts region-less instances that `particleInstances` skipped because the particle layer cannot draw them;
/// draw those with `solids`.
pub const Diag = struct {
    unknown_regions: u32 = 0,
    solids: u32 = 0,
    /// Built-in shape instances that `particleInstances`, `uiParticles` or `spriteInstances` skipped: draw them with `shapes`.
    shapes: u32 = 0,
};

/// Whether `i` is a built-in shape. An instance type without the field (a game's own) never is.
fn isBuiltin(i: anytype) bool {
    return @hasField(@TypeOf(i), "builtin") and @intFromEnum(i.builtin) != 0;
}

/// The height over the width of `i`; 1 for an instance type without the field.
fn yScale(i: anytype) f32 {
    return if (@hasField(@TypeOf(i), "scale_y")) i.scale_y else 1;
}

/// Whether a sprite instance has something to draw: a size and a height above zero. A zero height must be skipped, because a
/// `ParticleInstance.scale_y` of 0 means "same as the width" and would pop the flattened particle to a full square.
fn drawable(i: anytype) bool {
    const y = yScale(i);
    return i.size > 0 and y > 0 and std.math.isFinite(y);
}

fn badRegion(diag: ?*Diag) void {
    if (diag) |d| d.unknown_regions +|= 1;
}

/// Layer units to target pixels: pixel = origin + p * scale (the same contract as `gpu.SpriteLayer`).
pub const View = struct {
    origin: [2]f32 = .{ 0, 0 },
    scale: f32 = 1,
    diag: ?*Diag = null,
    /// The material `particleLayers` gives every layer it returns (`gpu.ParticleLayer.material`); `world` and
    /// `spriteInstances` ignore it. The per-instance amount stays 0 (`gk_particles` instances carry none).
    material: gpu.Material = .default,
};

/// The host blend for an effect blend on a page of the given alpha mode. `alpha` and `additive` follow the page;
/// `premultiplied` always means premultiplied-over, so use it only with premultiplied art.
pub fn hostBlend(blend: anytype, premultiplied_page: bool) gpu.Blend {
    return switch (blend) {
        .alpha => if (premultiplied_page) .premultiplied_alpha else .straight_alpha,
        .additive => if (premultiplied_page) .additive_premultiplied else .additive,
        .premultiplied => .premultiplied_alpha,
    };
}

fn isPremultiplied(blend: gpu.Blend) bool {
    return blend == .premultiplied_alpha or blend == .additive_premultiplied;
}

/// Tint bytes for `color`; premultiplied by alpha for the premultiplied blends, as the host expects.
fn tint(color: [4]f32, blend: gpu.Blend) draw.Color {
    const a = std.math.clamp(color[3], 0, 1);
    const k: f32 = if (isPremultiplied(blend)) a else 1;
    return .{
        .r = byte(color[0] * k),
        .g = byte(color[1] * k),
        .b = byte(color[2] * k),
        .a = byte(a),
    };
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

fn solidSquare(i: anytype, view: View) gpu.World {
    const size = i.size * view.scale;
    const height = size * yScale(i);
    const cx = view.origin[0] + i.x * view.scale;
    const cy = view.origin[1] + i.y * view.scale;
    const blend = hostBlend(i.blend, false);
    return .{ .solid = .{
        .dst = .{ .x = cx - size / 2, .y = cy - height / 2, .w = size, .h = height },
        .tint = tint(i.color, blend),
        .blend = blend,
    } };
}

/// Writes one solid square `gpu.World` per region-less instance (`no_region`), in order, and returns how many fit in
/// `out`: the particles `particleInstances` skips. Submit them as a `.world` layer after the particle layers; they do
/// not interleave with the sprites by emit order, and they do not rotate: a solid square cannot follow `renderer.stretch`, so a
/// stretched effect needs a sprite or a built-in shape (it keeps the height from `scale_y`).
pub fn solids(out: []gpu.World, instances: anytype, view: View) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (i.region != @TypeOf(i).no_region or isBuiltin(i)) continue;
        if (n == out.len) break;
        out[n] = solidSquare(i, view);
        n += 1;
    }
    return n;
}

/// Writes one `gpu.World` command per instance, in order, and returns how many fit in `out`. Region ids index
/// `set`; `no_region` instances become solid squares (which do not rotate). `texture` is the set's texture array
/// (from `Drawer.loadSpriteSet` or `SpriteSheet.texture`).
pub fn world(out: []gpu.World, instances: anytype, set: anytype, texture: gpu.Texture, view: View) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (n == out.len) break;
        if (isBuiltin(i)) {
            var buf: [max_shapes_per_instance]gpu.Shape = undefined;
            const k = builtinShapes(i, view, &buf);
            if (n + k > out.len) break;
            for (buf[0..k]) |sh| {
                out[n] = .{ .shape = sh };
                n += 1;
            }
            continue;
        }
        const size = i.size * view.scale;
        const cx = view.origin[0] + i.x * view.scale;
        const cy = view.origin[1] + i.y * view.scale;
        const unknown = i.region != @TypeOf(i).no_region and i.region >= set.regions.len;
        if (unknown) badRegion(view.diag);
        if (i.region == @TypeOf(i).no_region or unknown) {
            out[n] = solidSquare(i, view);
            n += 1;
            continue;
        }
        const r = set.regions[i.region];
        const blend = hostBlend(i.blend, set.pages[r.page].alpha == alpha_premultiplied);
        const k = size / @as(f32, @floatFromInt(@max(r.source_w, r.source_h)));
        const ky = k * yScale(i);
        const w: f32 = @as(f32, @floatFromInt(r.w)) * k;
        const h: f32 = @as(f32, @floatFromInt(r.h)) * ky;
        // The trimmed tile's centre relative to the frame centre, turned with the particle.
        const ox = (@as(f32, @floatFromInt(r.trim_x)) + @as(f32, @floatFromInt(r.w)) / 2 - @as(f32, @floatFromInt(r.source_w)) / 2) * k;
        const oy = (@as(f32, @floatFromInt(r.trim_y)) + @as(f32, @floatFromInt(r.h)) / 2 - @as(f32, @floatFromInt(r.source_h)) / 2) * ky;
        const s = @sin(i.rotation);
        const c = @cos(i.rotation);
        const mx = cx + ox * c - oy * s;
        const my = cy + ox * s + oy * c;
        out[n] = .{ .sprite = .{
            .texture = texture,
            .layer = r.page,
            .src = .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) },
            .dst = .{ .x = mx - w / 2, .y = my - h / 2, .w = w, .h = h },
            .tint = tint(i.color, blend),
            .blend = blend,
            .rotation = i.rotation,
        } };
        n += 1;
    }
    return n;
}

/// Most shapes one built-in particle needs (`glow` and `comet` take two).
pub const max_shapes_per_instance = 2;

/// Writes the `gpu.Shape`s of the built-in instances (`Instance.builtin` not `none`), in order, and returns how many fit in `out`;
/// an instance whose shapes do not all fit is left out. Give `out` room for `max_shapes_per_instance` per instance. Submit them as
/// `.shape` commands of a `.world` layer, after the particle layers (`Drawer.enableShapes()` once, first). They do not interleave
/// with the sprites by emit order; `world` does.
///
/// The width is `size`, the height `size * scale_y`, and the shape's x axis points along `rotation`. A glow is two additive-style
/// radial discs that fall off to nothing at the edge, a comet an ellipse that fades toward its tail under a round head, a pill a
/// rounded rectangle, a ring an outline with `stroke` of its radius, and a disc a filled ellipse.
pub fn shapes(out: []gpu.Shape, instances: anytype, view: View) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (!isBuiltin(i)) continue;
        var buf: [max_shapes_per_instance]gpu.Shape = undefined;
        const k = builtinShapes(i, view, &buf);
        if (n + k > out.len) break;
        @memcpy(out[n..][0..k], buf[0..k]);
        n += k;
    }
    return n;
}

fn builtinShapes(i: anytype, view: View, out: *[max_shapes_per_instance]gpu.Shape) usize {
    const w = i.size * view.scale;
    const h = w * yScale(i);
    if (!(w > 0 and h > 0)) return 0;
    const cx = view.origin[0] + i.x * view.scale;
    const cy = view.origin[1] + i.y * view.scale;
    const additive = i.blend == .additive;
    // A shape's colour is straight alpha, whatever the blend.
    const c = tint(i.color, .straight_alpha);
    const clear: draw.Color = .{ .r = c.r, .g = c.g, .b = c.b, .a = 0 };
    const at: [2]f32 = .{ cx, cy };
    // A glow adds two radial discs that sum to roughly a squared falloff: a wide one at half strength, a core half as wide.
    const half: draw.Color = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a / 2 };
    const sin = @sin(i.rotation);
    const cos = @cos(i.rotation);
    switch (i.builtin) {
        .none => return 0,
        .glow => {
            out[0] = .ellipse(at, w / 2, h / 2, half);
            out[1] = .ellipse(at, w / 4, h / 4, half);
            for (out[0..2]) |*s| {
                s.gradient = .{ .radial = .{ .r = c.r, .g = c.g, .b = c.b, .a = 0 } };
                s.rotation = i.rotation;
                s.additive = additive;
            }
            return 2;
        },
        .disc => out[0] = .ellipse(at, w / 2, h / 2, c),
        .ring => {
            out[0] = .ellipse(at, w / 2, h / 2, c);
            out[0].stroke = i.stroke * @min(w, h) / 2;
        },
        .pill => {
            out[0] = .rect(.{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h }, @min(w, h) / 2, c);
        },
        .comet => {
            // The tail is an ellipse that is clear at -x and full at +x; the head is a disc as wide as the particle is high.
            out[0] = .ellipse(at, w / 2, h / 2, clear);
            out[0].gradient = .{ .horizontal = c };
            const head = @min(w, h) / 2;
            const reach = w / 2 - head;
            out[1] = .disc(.{ cx + reach * cos, cy + reach * sin }, head, c);
        },
    }
    for (out[0..if (i.builtin == .comet) 2 else 1]) |*s| s.additive = additive;
    out[0].rotation = i.rotation;
    return if (i.builtin == .comet) 2 else 1;
}

/// Writes one `gpu.ParticleInstance` per sprite instance whose host blend (`hostBlend`, which depends on the
/// instance's page) is `blend`, for a `gpu.ParticleLayer` of that blend (`SpriteSheet` loaded from the same set).
/// Solid squares are skipped and counted in `diag.solids` (draw them with `solids`). Returns the count written. The record anchors the sprite's pivot
/// and rotates about it, so the anchor is the pivot's position after turning the frame about its centre: the quad lands
/// exactly where `world` puts it. Size becomes the horizontal scale and `scale_y` the vertical one (0 when the instance is
/// square). Built-in shapes are skipped and counted in `diag.shapes` (draw them with `shapes`).
pub fn particleInstances(out: []gpu.ParticleInstance, instances: anytype, set: anytype, diag: ?*Diag, blend: gpu.Blend) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (isBuiltin(i)) {
            if (diag) |d| d.shapes +|= 1;
            continue;
        }
        if (i.region != @TypeOf(i).no_region and i.region >= set.regions.len) badRegion(diag);
        if (i.region == @TypeOf(i).no_region) {
            if (diag) |d| d.solids +|= 1;
            continue;
        }
        if (i.region >= set.regions.len or !drawable(i)) continue;
        const r = set.regions[i.region];
        if (hostBlend(i.blend, set.pages[r.page].alpha == alpha_premultiplied) != blend) continue;
        if (n == out.len) break;
        out[n] = particleRecord(i, r);
        n += 1;
    }
    return n;
}

/// One sprite instance as a `gpu.ParticleInstance` (see `particleInstances`).
fn particleRecord(i: anytype, r: anytype) gpu.ParticleInstance {
    const k = i.size / @as(f32, @floatFromInt(@max(r.source_w, r.source_h)));
    const ky = k * yScale(i);
    const px = (r.pivot_x - @as(f32, @floatFromInt(r.source_w)) / 2) * k;
    const py = (r.pivot_y - @as(f32, @floatFromInt(r.source_h)) / 2) * ky;
    const s = @sin(i.rotation);
    const c = @cos(i.rotation);
    return .{
        .x = i.x + px * c - py * s,
        .y = i.y + px * s + py * c,
        .scale = k,
        .scale_y = if (ky == k) 0 else ky,
        .rotation = i.rotation,
        .region = i.region,
        // Straight: the shader premultiplies for premultiplied blends.
        .tint = gpu.ParticleInstance.packColor(.{
            .r = byte(i.color[0]),
            .g = byte(i.color[1]),
            .b = byte(i.color[2]),
            .a = byte(i.color[3]),
        }),
    };
}

/// The blends a particle layer can carry, in the order `particleLayers` emits them.
pub const layer_blends = [_]gpu.Blend{ .straight_alpha, .premultiplied_alpha, .additive, .additive_premultiplied };

/// Fills `out` with `particleInstances` for each blend in `layer_blends` and returns one `gpu.ParticleLayer` per blend
/// that has any, in that order, as a prefix of `layers`. `out` needs room for every sprite instance (an instance has
/// exactly one blend); the instances it cannot hold are dropped. Draw order is blend by blend, not the emit order: a
/// frame that mixes blends and needs exact interleaving uses `world`. `View.diag` counts each unknown region and skipped solid once; the
/// layers borrow `out`.
pub fn particleLayers(layers: *[layer_blends.len]gpu.Layer, out: []gpu.ParticleInstance, instances: anytype, set: anytype, sheet: gpu.SpriteSheet, view: View) []const gpu.Layer {
    var n: usize = 0;
    var used: usize = 0;
    for (layer_blends) |blend| {
        // Every pass scans every instance, so only the first reports unknown regions and solids.
        const w = particleInstances(out[n..], instances, set, if (blend == layer_blends[0]) view.diag else null, blend);
        if (w == 0) continue;
        layers[used] = .{ .particles = .{
            .sheet = sheet,
            .instances = out[n..][0..w],
            .origin = view.origin,
            .scale = view.scale,
            .blend = blend,
            .material = view.material,
        } };
        n += w;
        used += 1;
    }
    return layers[0..used];
}

/// The per-node batches of a UI frame (`gk_ui_fx.Fx.batches`: anything with a `node` index and an `instances` slice) as
/// `gpu.UiParticles`, one entry per node and blend that has any, node by node, for `gpu.UiLayer.particles`. Instances
/// stay in the node's local space (canvas pixels from its rectangle centre); the drawer places them. `scratch` needs room
/// for every sprite instance (an instance has exactly one blend; the ones it cannot hold are dropped), `out` for up to
/// `layer_blends.len` entries per batch (entries past its end are dropped). Both are borrowed by the result. `diag`
/// counts each unknown region and skipped solid once.
pub fn uiParticles(out: []gpu.UiParticles, scratch: []gpu.ParticleInstance, batches: anytype, set: anytype, sheet: gpu.SpriteSheet, diag: ?*Diag) []const gpu.UiParticles {
    var n: usize = 0;
    var used: usize = 0;
    for (batches) |b| {
        const list: []const std.meta.Elem(@TypeOf(b.instances)) = b.instances;
        // Pass one: each blend's count (and the diagnostics, once). Pass two: every instance into its blend's window.
        var counts: [layer_blends.len]usize = @splat(0);
        for (list) |i| {
            if (isBuiltin(i)) {
                if (diag) |d| d.shapes +|= 1;
                continue;
            }
            if (i.region != @TypeOf(i).no_region and i.region >= set.regions.len) badRegion(diag);
            if (i.region == @TypeOf(i).no_region) {
                if (diag) |d| d.solids +|= 1;
                continue;
            }
            if (i.region >= set.regions.len or !drawable(i)) continue;
            const r = set.regions[i.region];
            counts[blendIndex(hostBlend(i.blend, set.pages[r.page].alpha == alpha_premultiplied))] += 1;
        }
        // Windows in blend order; a batch the scratch or `out` cannot hold is cut at the end, like before.
        var starts: [layer_blends.len]usize = undefined;
        var fill: [layer_blends.len]usize = @splat(0);
        var at = used;
        for (&starts, counts) |*start, count| {
            start.* = at;
            at += count;
        }
        for (list) |i| {
            if (isBuiltin(i) or i.region == @TypeOf(i).no_region or i.region >= set.regions.len or !drawable(i)) continue;
            const r = set.regions[i.region];
            const bi = blendIndex(hostBlend(i.blend, set.pages[r.page].alpha == alpha_premultiplied));
            const slot = starts[bi] + fill[bi];
            if (slot >= scratch.len or fill[bi] == counts[bi]) continue;
            scratch[slot] = particleRecord(i, r);
            fill[bi] += 1;
        }
        for (layer_blends, 0..) |blend, bi| {
            if (fill[bi] == 0) continue;
            if (n == out.len) return out[0..n];
            out[n] = .{ .node = b.node, .sheet = sheet, .blend = blend, .instances = scratch[starts[bi]..][0..fill[bi]] };
            n += 1;
        }
        used = at;
    }
    return out[0..n];
}

fn blendIndex(blend: gpu.Blend) usize {
    return std.mem.indexOfScalar(gpu.Blend, &layer_blends, blend).?;
}

/// Writes one `gpu.SpriteInstance` per sprite instance for a `gpu.SpriteLayer` (`SpriteSheet` loaded from the
/// same set); solid squares are skipped. Returns the count written. The layer has one blend, tint and flash for
/// all instances, and an instance has no rotation or colour, so those are dropped: use this for crowds of upright,
/// uniformly coloured particles (the layer's `tint` can carry a shared colour); the height scale (`scale_y`) is dropped too. Rotated, fading particles use
/// `particleLayers`.
pub fn spriteInstances(out: []gpu.SpriteInstance, instances: anytype, set: anytype, diag: ?*Diag) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (n == out.len) break;
        if (isBuiltin(i)) {
            if (diag) |d| d.shapes +|= 1;
            continue;
        }
        if (i.region != @TypeOf(i).no_region and i.region >= set.regions.len) badRegion(diag);
        if (i.region == @TypeOf(i).no_region or i.region >= set.regions.len or i.size <= 0) continue;
        const r = set.regions[i.region];
        const k = i.size / @as(f32, @floatFromInt(@max(r.source_w, r.source_h)));
        // `SpriteInstance` anchors the pivot, so shift from the frame centre.
        out[n] = .{
            .x = i.x - (@as(f32, @floatFromInt(r.source_w)) / 2 - r.pivot_x) * k,
            .y = i.y - (@as(f32, @floatFromInt(r.source_h)) / 2 - r.pivot_y) * k,
            .scale = k,
            .region = i.region,
        };
        n += 1;
    }
    return n;
}
