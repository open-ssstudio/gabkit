//! Turns `gk_particles` draw instances into the host's sprite draws. No drawer changes: it fills `gpu.World` commands
//! (or `gpu.SpriteInstance`s) that the caller submits in a layer.
//!
//! Like `Drawer.loadSpriteSet`, it takes the instances and the sprite set structurally (`particles.Instance`,
//! `anim.SpriteSet`), so the host package imports neither module and a game keeps one build of each.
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

var warned_region = false;

/// An instance naming a region the set does not have is a bug in the effect or the wrong set; say so once.
fn badRegion(region: u16, count: usize) void {
    if (warned_region) return;
    warned_region = true;
    std.log.scoped(.particles).warn("particle instance names region {d} but the sprite set has {d}; drawing a solid square", .{ region, count });
}

/// Layer units to target pixels: pixel = origin + p * scale (the same contract as `gpu.SpriteLayer`).
pub const View = struct {
    origin: [2]f32 = .{ 0, 0 },
    scale: f32 = 1,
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

/// Writes one `gpu.World` command per instance, in order, and returns how many fit in `out`. Region ids index
/// `set`; `no_region` instances become solid squares (which do not rotate). `texture` is the set's texture array
/// (from `Drawer.loadSpriteSet` or `SpriteSheet.texture`).
pub fn world(out: []gpu.World, instances: anytype, set: anytype, texture: gpu.Texture, view: View) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    const n = @min(out.len, list.len);
    for (list[0..n], out[0..n]) |i, *o| {
        const size = i.size * view.scale;
        const cx = view.origin[0] + i.x * view.scale;
        const cy = view.origin[1] + i.y * view.scale;
        const unknown = i.region != @TypeOf(i).no_region and i.region >= set.regions.len;
        if (unknown) badRegion(i.region, set.regions.len);
        if (i.region == @TypeOf(i).no_region or unknown) {
            const blend = hostBlend(i.blend, false);
            o.* = .{ .solid = .{
                .dst = .{ .x = cx - size / 2, .y = cy - size / 2, .w = size, .h = size },
                .tint = tint(i.color, blend),
                .blend = blend,
            } };
            continue;
        }
        const r = set.regions[i.region];
        const blend = hostBlend(i.blend, set.pages[r.page].alpha == alpha_premultiplied);
        const k = size / @as(f32, @floatFromInt(@max(r.source_w, r.source_h)));
        const w: f32 = @as(f32, @floatFromInt(r.w)) * k;
        const h: f32 = @as(f32, @floatFromInt(r.h)) * k;
        // The trimmed tile's centre relative to the frame centre, turned with the particle.
        const ox = (@as(f32, @floatFromInt(r.trim_x)) + @as(f32, @floatFromInt(r.w)) / 2 - @as(f32, @floatFromInt(r.source_w)) / 2) * k;
        const oy = (@as(f32, @floatFromInt(r.trim_y)) + @as(f32, @floatFromInt(r.h)) / 2 - @as(f32, @floatFromInt(r.source_h)) / 2) * k;
        const s = @sin(i.rotation);
        const c = @cos(i.rotation);
        const mx = cx + ox * c - oy * s;
        const my = cy + ox * s + oy * c;
        o.* = .{ .sprite = .{
            .texture = texture,
            .layer = r.page,
            .src = .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) },
            .dst = .{ .x = mx - w / 2, .y = my - h / 2, .w = w, .h = h },
            .tint = tint(i.color, blend),
            .blend = blend,
            .rotation = i.rotation,
        } };
    }
    return n;
}

/// Writes one `gpu.SpriteInstance` per sprite instance for a `gpu.SpriteLayer` (`SpriteSheet` loaded from the
/// same set); solid squares are skipped. Returns the count written. The layer has one blend, tint and flash for
/// all instances, and an instance has no rotation or colour, so those are dropped: use this for crowds of upright,
/// uniformly coloured particles (the layer's `tint` can carry a shared colour), and `world` for everything else.
pub fn spriteInstances(out: []gpu.SpriteInstance, instances: anytype, set: anytype) usize {
    const list: []const std.meta.Elem(@TypeOf(instances)) = instances;
    var n: usize = 0;
    for (list) |i| {
        if (n == out.len) break;
        if (i.region != @TypeOf(i).no_region and i.region >= set.regions.len) badRegion(i.region, set.regions.len);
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
