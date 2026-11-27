//! Polar point-light shadows on the public light contributor hook. The CPU
//! rasterizes the angular spans of world segments and uploads only the used rows.
const std = @import("std");
const host = @import("../../../root.zig");
const sdl = host.sdl;
const hl = @import("../hooklight.zig");

pub const Occluder2d = struct {
    pub const Box = struct { min: [2]f32, max: [2]f32 };
    pub const Shape = union(enum) {
        /// A simple polygon, either winding. The last vertex connects to the first.
        polygon: []const [2]f32,
        box: Box,
    };

    shape: Shape,
    /// Finite values clamp to 0..1. Non-finite values are transparent.
    opacity: f32 = 1,
    /// False leaves the interior before the first exit lit when viewed from outside.
    casts_onto_itself: bool = true,
};

pub const Shadow2d = struct {
    pub const columns = 512;
    pub const max_lights = 32;
    pub const max_occluders = 128;
    pub const max_segments = 512;
    pub const atlas_bytes = columns * max_lights * 4;
    pub const hint: hl.PrepareHint = .{ .scratch_bytes = atlas_bytes };

    pub const Settings = struct { occluders: []const Occluder2d = &.{} };

    const Vec = @Vector(2, f64);
    const Edge = struct { a: Vec, b: Vec };
    const Polygon = struct { end: usize, winding: f64, opacity: u8, casts_onto_itself: bool };
    const Texel = [4]u8;
    const bin_scale = @as(f64, columns) / (2 * std.math.pi);

    atlas: ?*sdl.SDL_GPUTexture = null,
    directions: [columns]Vec = undefined,
    boundaries: [columns]Vec = undefined,
    pixels: [max_lights][columns]Texel = undefined,
    edges: [max_segments]Edge = undefined,
    polygons: [max_occluders]Polygon = undefined,
    segment_count: usize = 0,
    polygon_count: usize = 0,

    pub fn contributor(self: *Shadow2d, settings: *const Settings) hl.LightContributor {
        return hl.contributor(Shadow2d, self, settings, 0);
    }

    pub fn ensure(self: *Shadow2d, p: *const hl.EnsureParams) !void {
        if (self.atlas != null) return;
        for (&self.directions, &self.boundaries, 0..) |*middle, *boundary, i| {
            const angle = @as(f64, @floatFromInt(i)) / bin_scale;
            boundary.* = .{ @cos(angle), @sin(angle) };
            middle.* = .{ @cos(angle + 0.5 / bin_scale), @sin(angle + 0.5 / bin_scale) };
        }
        self.atlas = try p.device.image(columns, max_lights, 1, sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
    }

    pub fn deinit(self: *Shadow2d, device: hl.Device) void {
        if (self.atlas) |atlas| sdl.SDL_ReleaseGPUTexture(device.handle, atlas);
        self.atlas = null;
    }

    pub fn accept(self: *Shadow2d, settings: *const Settings, p: *const hl.AcceptParams, out: hl.PayloadWriter) !bool {
        if (p.point_count == 0 or settings.occluders.len == 0 or p.geometry.quality == .off) return false;
        self.segment_count = 0;
        self.polygon_count = 0;
        var hash = std.hash.Fnv1a_64.init();
        for (settings.occluders[0..@min(settings.occluders.len, max_occluders)]) |o| {
            const opacity: u8 = if (std.math.isFinite(o.opacity))
                @intFromFloat(@round(std.math.clamp(o.opacity, 0, 1) * 255))
            else
                0;
            if (opacity == 0) continue;
            const box: [4][2]f32 = switch (o.shape) {
                .polygon => undefined,
                .box => |b| blk: {
                    if (!(b.min[0] < b.max[0] and b.min[1] < b.max[1])) continue;
                    break :blk .{ b.min, .{ b.max[0], b.min[1] }, b.max, .{ b.min[0], b.max[1] } };
                },
            };
            const vertices = switch (o.shape) {
                .polygon => |v| v,
                .box => &box,
            };
            if (!self.appendPolygon(vertices, opacity, o.casts_onto_itself)) continue;
            // The submitted vertices and metadata determine the atlas, together with the frame's points.
            hash.update(std.mem.sliceAsBytes(vertices));
            hash.update(&.{ opacity, @intFromBool(o.casts_onto_itself) });
            hash.update(std.mem.asBytes(&@as(u16, @intCast(vertices.len))));
        }
        if (self.polygon_count == 0) return false;
        try out.put(@as([2]u64, .{ hash.final(), @backingInt(p.geometry.quality) }));
        return true;
    }

    fn vec(point: [2]f32) Vec {
        return .{ point[0], point[1] };
    }

    fn appendPolygon(self: *Shadow2d, vertices: []const [2]f32, opacity: u8, casts_onto_itself: bool) bool {
        const start = self.segment_count;
        if (vertices.len < 3 or vertices.len > max_segments - start) return false;
        for (vertices) |p| if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) return false;
        const origin = vec(vertices[0]);
        var area: f64 = 0;
        var a = vec(vertices[vertices.len - 1]);
        for (vertices, self.edges[start..][0..vertices.len]) |point, *edge| {
            const b = vec(point);
            edge.* = .{ .a = a, .b = b };
            area += cross(a - origin, b - origin);
            a = b;
        }
        if (area == 0) return false;
        self.segment_count += vertices.len;
        self.polygons[self.polygon_count] = .{ .end = self.segment_count, .winding = if (area > 0) 1 else -1, .opacity = opacity, .casts_onto_itself = casts_onto_itself };
        self.polygon_count += 1;
        return true;
    }

    pub fn preLight(self: *Shadow2d, settings: *const Settings, payload: hl.Payload, p: *const hl.PreLightParams) ?hl.PreLightResult {
        _ = settings;
        _ = payload;
        if (p.point_occlusion != null) return null;
        const atlas = self.atlas orelse return null;
        const rows = @min(max_lights, p.light.point_count);
        var points = p.light.points();
        for (self.pixels[0..rows]) |*row| {
            const point = points.next() orelse return null;
            @memset(row, .{ 127, 255, 255, 0 });
            self.raster(row, vec(point.pos), point.radius);
        }
        p.scratch.uploadRgba8(.{ .texture = atlas, .w = columns, .h = rows, .d = 1 }, std.mem.sliceAsBytes(self.pixels[0..rows])) catch return null;
        return .{ .point_occlusion = .{
            .texture = atlas,
            .columns = columns,
            .rows = @intCast(rows),
            .filter_radius = switch (p.light.geometry.quality) {
                .off, .low => 0,
                .medium => 1,
                .high => 2,
            },
        } };
    }

    pub fn draw(_: *Shadow2d, _: hl.Payload, _: *const hl.PassParams) ?u32 {
        return 0;
    }

    fn raster(self: *const Shadow2d, row: *[columns]Texel, pos: Vec, radius: f64) void {
        var start: usize = 0;
        for (self.polygons[0..self.polygon_count]) |polygon| {
            const edges = self.edges[start..polygon.end];
            start = polygon.end;
            const sealed = polygon.opacity == 255 and contains(edges, pos);
            for (edges) |edge| {
                const a = edge.a - pos;
                const b = edge.b - pos;
                const det = cross(a, b);
                if (det == 0 or (!polygon.casts_onto_itself and det * polygon.winding < 0)) continue;
                const lo = @min(a, b);
                const hi = @max(a, b);
                if (lo[0] >= radius or lo[1] >= radius or hi[0] <= -radius or hi[1] <= -radius) continue;
                self.segment(row, a, b, det, radius, polygon.opacity, sealed);
            }
        }
    }

    fn contains(edges: []const Edge, pos: Vec) bool {
        var inside = false;
        for (edges) |edge| {
            const a = edge.a - pos;
            const b = edge.b - pos;
            if ((a[1] > 0) == (b[1] > 0)) continue;
            if ((cross(a, b) > 0) == (b[1] > a[1])) inside = !inside;
        }
        return inside;
    }

    fn segment(self: *const Shadow2d, row: *[columns]Texel, a: Vec, b: Vec, det: f64, radius: f64, opacity: u8, sealed: bool) void {
        const first, const last = if (det > 0) .{ a, b } else .{ b, a };
        const lo = std.math.atan2(first[1], first[0]) * bin_scale;
        var hi = std.math.atan2(last[1], last[0]) * bin_scale;
        if (hi < lo) hi += columns;
        const begin: i32 = @intFromFloat(if (sealed) @floor(lo) else @ceil(lo - 0.5));
        const end: i32 = @intFromFloat(@floor(hi - (if (sealed) @as(f64, 0) else 0.5)));
        const edge = b - a;
        const det_scaled = det / radius;

        var bin = begin;
        while (bin <= end) : (bin += 1) {
            const x: usize = @intCast(@mod(bin, columns));
            const d = if (sealed) self.closestInBin(x, bin, lo, hi, a, edge, det > 0) / radius else det_scaled / cross(self.directions[x], edge);
            if (!(d >= 0 and d < 1)) continue;
            if (opacity == 255) {
                const distance: u15 = @intFromFloat(@floor(d * 32767));
                const old = @as(u15, row[x][0] & 127) << 8 | row[x][1];
                const nearest = @min(distance, old);
                const hard: u8 = if (sealed) 128 else row[x][0] & 128;
                row[x][0] = @as(u8, @intCast(nearest >> 8)) | hard;
                row[x][1] = @truncate(nearest);
            } else {
                const distance: u8 = @intFromFloat(@floor(d * 255));
                if (distance > row[x][2] or (distance == row[x][2] and opacity < row[x][3])) continue;
                row[x][2] = distance;
                row[x][3] = opacity;
            }
        }
    }

    /// Conservative depth within a bin for an enclosing opaque polygon. At a
    /// corner both sides cover the bin, so no ray outside a closed box sees sky.
    fn closestInBin(self: *const Shadow2d, x: usize, bin: i32, lo: f64, hi: f64, a: Vec, edge: Vec, forward: bool) f64 {
        const f: f64 = @floatFromInt(bin);
        const ray0 = self.boundaries[x];
        const ray1 = self.boundaries[(x + 1) % columns];
        const first_u: f64 = if (f <= lo) (if (forward) 0 else 1) else cross(a, ray0) / cross(ray0, edge);
        const last_u: f64 = if (f + 1 >= hi) (if (forward) 1 else 0) else cross(a, ray1) / cross(ray1, edge);
        const nearest = -@reduce(.Add, a * edge) / @reduce(.Add, edge * edge);
        const u = std.math.clamp(nearest, std.math.clamp(@min(first_u, last_u), 0, 1), std.math.clamp(@max(first_u, last_u), 0, 1));
        const p = a + @as(Vec, @splat(u)) * edge;
        return @sqrt(@reduce(.Add, p * p));
    }

    fn cross(a: Vec, b: Vec) f64 {
        return a[0] * b[1] - a[1] * b[0];
    }
};
