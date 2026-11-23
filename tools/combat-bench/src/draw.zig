//! The battle's world art as GabKit host world commands: sprites, solid rectangles, rotated bars for lines and arcs.
//! Everything is recorded into preallocated lists, so a frame allocates nothing.
const std = @import("std");
const dmath = @import("gabkit").numeric.dmath;
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui.draw;

pub const width = 600;
pub const height = 960;
pub const Rect = ui.Rect;
pub const Color = ui.Color;
pub const Point = struct { x: f32, y: f32 };

pub const Texture = enum(u32) { arena, courier, scarab, sentinel, orrery, light, courier_windup, courier_strike, courier_recover, courier_guard };
pub const art_paths = [_][:0]const u8{
    "assets/pixel/arena.png",           "assets/pixel/courier.png",       "assets/pixel/scarab.png",         "assets/pixel/sentinel.png",
    "assets/pixel/orrery.png",          "assets/light.png",               "assets/pixel/courier-windup.png", "assets/pixel/courier-strike.png",
    "assets/pixel/courier-recover.png", "assets/pixel/courier-guard.png",
};
pub const white = color(0xf8f2e4);
pub fn color(rgb: u24) Color {
    return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb), .a = 255 };
}
pub fn alpha(c: Color, a: f32) Color {
    var result = c;
    result.a = @intFromFloat(@min(1, @max(0, a)) * 255);
    return result;
}
pub fn num(i: anytype) f32 {
    return @floatFromInt(i);
}
pub fn rect(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}
pub fn clamp(t: f32) f32 {
    return @min(1, @max(0, t));
}
pub fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

pub const Number = struct {
    amount: u16,
    healing: bool,
    x: f32,
    baseline: f32,
    tint: Color,
};

/// What the siege's material scene needs the default path cannot do: an additive charge tint and an outline for the
/// big enemies' hit. Chill (a multiply tint) and the hit flash are the default path's own `tint` and `flash`.
pub const Materials = struct {
    charge: gpu.Material,
    hit_outline: gpu.Material,

    pub fn init() Materials {
        return .{
            .charge = .tint(alpha(color(0xc4aaff), 0.5), .add),
            .hit_outline = .outline(color(0xffd17d), 1.5),
        };
    }
};

pub const Draw = struct {
    a: std.mem.Allocator,
    textures: [art_paths.len]gpu.Texture = undefined,
    sizes: [art_paths.len]Rect = @splat(rect(0, 0, 1, 1)),
    solid: gpu.Texture = undefined,
    solid_size: Rect = rect(0, 0, 1, 1),
    below: []gpu.World,
    above: []gpu.World,
    below_len: usize = 0,
    above_len: usize = 0,
    on_top: bool = false,
    markers: [24]Number = undefined,
    marker_count: usize = 0,
    failure: ?anyerror = null,
    /// Set by `Rig.useMaterials`: the siege then draws enemies in per-material passes instead of with colour tints.
    materials: ?Materials = null,
    /// Set by `Rig.usePost`: the field is drawn through the post chain (bloom, grade, vignette, flash) and the HUD over it.
    post: ?gpu.Texture = null,
    /// Set by `Rig.useLights`: the field is lit at night (R4), through a world target with no post effect.
    lit: bool = false,

    pub const capacity = 8192;

    pub fn init(a: std.mem.Allocator) !Draw {
        const below = try a.alloc(gpu.World, capacity);
        errdefer a.free(below);
        return .{ .a = a, .below = below, .above = try a.alloc(gpu.World, 1024) };
    }

    pub fn deinit(self: *Draw) void {
        self.a.free(self.below);
        self.a.free(self.above);
    }

    pub fn bind(self: *Draw, slot: Texture, texture: gpu.Texture) void {
        const id = @backingInt(slot);
        self.textures[id] = texture;
        self.sizes[id] = rect(0, 0, num(texture.width), num(texture.height));
    }

    pub fn bindSolid(self: *Draw, texture: gpu.Texture) void {
        self.solid = texture;
        self.solid_size = rect(0, 0, num(texture.width), num(texture.height));
    }

    /// Width over height of a bound art texture.
    pub fn aspect(self: *const Draw, slot: Texture) f32 {
        const size = self.sizes[@backingInt(slot)];
        return size.w / size.h;
    }

    pub fn begin(self: *Draw) void {
        self.below_len = 0;
        self.above_len = 0;
        self.on_top = false;
        self.marker_count = 0;
        self.failure = null;
    }

    /// Later calls draw above the HUD.
    pub fn aboveHud(self: *Draw) void {
        self.on_top = true;
    }

    pub fn belowLayer(self: *const Draw) []const gpu.World {
        return self.below[0..self.below_len];
    }

    pub fn aboveLayer(self: *const Draw) []const gpu.World {
        return self.above[0..self.above_len];
    }

    fn push(self: *Draw, item: gpu.World) void {
        const list = if (self.on_top) self.above else self.below;
        const len = if (self.on_top) &self.above_len else &self.below_len;
        if (len.* == list.len) {
            self.failure = error.WorldCapacityExceeded;
            return;
        }
        list[len.*] = item;
        len.* += 1;
    }

    pub fn image(self: *Draw, slot: Texture, dst: Rect, tint: Color) void {
        if (tint.a == 0) return;
        const id = @backingInt(slot);
        self.push(.{ .sprite = .{ .texture = self.textures[id], .src = self.sizes[id], .dst = dst, .tint = tint } });
    }

    /// A sprite with the default path's flash (`flash` colour mixed in by `weight`) and, optionally, a material, which
    /// then reads `weight` as its per-instance amount.
    pub fn imageFx(self: *Draw, slot: Texture, dst: Rect, tint: Color, flash: Color, weight: u8, material: ?*const gpu.Material) void {
        const id = @backingInt(slot);
        self.push(.{ .sprite = .{
            .texture = self.textures[id],
            .src = self.sizes[id],
            .dst = dst,
            .tint = tint,
            .flash = .{ .r = flash.r, .g = flash.g, .b = flash.b, .a = weight },
            .material = material,
        } });
    }

    pub fn fill(self: *Draw, dst: Rect, tint: Color) void {
        if (tint.a == 0) return;
        self.push(.{ .solid = .{ .dst = dst, .tint = tint } });
    }

    pub fn number(self: *Draw, value: Number) void {
        if (self.marker_count == self.markers.len) {
            self.failure = error.TooManyDamageMarkers;
            return;
        }
        self.markers[self.marker_count] = value;
        self.marker_count += 1;
    }

    /// A bar of the given thickness between two points: one rotated solid quad.
    pub fn line(self: *Draw, a: Point, b: Point, thick: f32, c: Color) void {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        const length = dmath.sqrt(dx * dx + dy * dy);
        if (length <= 0.01 or c.a == 0) return;
        const mid = Point{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
        self.push(.{ .sprite = .{
            .texture = self.solid,
            .src = self.solid_size,
            .dst = rect(mid.x - length / 2, mid.y - thick / 2, length, thick),
            .tint = c,
            .rotation = dmath.atan2(dy, dx),
        } });
    }

    pub fn arc(self: *Draw, center: Point, rx: f32, ry: f32, from: f32, to: f32, thick: f32, tint: Color) void {
        var last = Point{ .x = center.x + rx * dmath.cos(from), .y = center.y + ry * dmath.sin(from) };
        for (1..19) |i| {
            const angle = mix(from, to, num(i) / 18);
            const end = Point{ .x = center.x + rx * dmath.cos(angle), .y = center.y + ry * dmath.sin(angle) };
            self.line(last, end, thick, tint);
            last = end;
        }
    }
};
