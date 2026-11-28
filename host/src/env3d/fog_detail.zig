//! The ground fog's sampled 3D field and blue-noise threshold tile. Built by explicit preparation.
const std = @import("std");
const Rng = @import("gk_rng").Rng;

const xy = 64;
const slices = 32;
const columns = 8;
const tile = xy + 2;
pub const width = columns * tile;
pub const height = (slices / columns) * tile;
pub const dither_size = 32;

pub fn bake(a: std.mem.Allocator, out: [][4]u8) !void {
    std.debug.assert(out.len == width * height);
    const field = try a.alloc(f32, xy * xy * slices);
    defer a.free(field);
    @memset(field, 0.5);
    var rng = Rng.init(0x64657461696c);
    // At 8 m per atlas tile, the three octaves are 1.6, 0.73 and 0.35 m across before tilting.
    for ([_]usize{ 5, 11, 23 }, [_]f32{ 0.36, 0.21, 0.12 }) |cells, weight| {
        const lattice = try a.alloc(f32, cells * cells * cells);
        defer a.free(lattice);
        for (lattice) |*v| v.* = rng.float01() * 2 - 1;
        for (0..slices) |z| for (0..xy) |y| for (0..xy) |x| {
            const u = axis(x, xy, cells);
            const v = axis(y, xy, cells);
            const w = axis(z, slices, cells);
            var planes: [2]f32 = undefined;
            for ([_]usize{ w.lo, w.hi }, &planes) |plane, *value| {
                const first = (plane * cells + v.lo) * cells;
                const second = (plane * cells + v.hi) * cells;
                value.* = std.math.lerp(
                    std.math.lerp(lattice[first + u.lo], lattice[first + u.hi], u.blend),
                    std.math.lerp(lattice[second + u.lo], lattice[second + u.hi], u.blend),
                    v.blend,
                );
            }
            field[(z * xy + y) * xy + x] += weight * std.math.lerp(planes[0], planes[1], w.blend);
        };
    }
    for (0..slices) |z| for (0..tile) |row| for (0..tile) |col| {
        // Periodic one-texel gutters make hardware linear filtering continuous at each slice edge.
        const x = (col + xy - 1) % xy;
        const y = (row + xy - 1) % xy;
        const base = z * xy * xy;
        const dx = field[base + y * xy + (x + 1) % xy] - field[base + y * xy + (x + xy - 1) % xy];
        const dy = field[base + ((y + 1) % xy) * xy + x] - field[base + ((y + xy - 1) % xy) * xy + x];
        const index = ((z / columns) * tile + row) * width + (z % columns) * tile + col;
        out[index] = .{ unorm(field[base + y * xy + x]), unorm(0.5 + 1.5 * dx), unorm(0.5 + 1.5 * dy), 0 };
    };
    const thresholds = blueNoise(&rng);
    for (0..dither_size) |y| for (0..dither_size) |x| {
        out[y * width + x][3] = thresholds[y * dither_size + x];
    };
}

fn axis(i: usize, size: usize, cells: usize) struct { lo: usize, hi: usize, blend: f32 } {
    const cell = i * cells / size;
    const t = @as(f32, @floatFromInt(i * cells % size)) / @as(f32, @floatFromInt(size));
    return .{ .lo = cell, .hi = (cell + 1) % cells, .blend = t * t * (3 - 2 * t) };
}

fn unorm(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

const count = dither_size * dither_size;
const kernel_radius = 5;
const Pattern = struct {
    filled: [count]bool = @splat(false),
    energy: [count]i32 = @splat(0),

    fn set(p: *Pattern, i: usize, on: bool) void {
        p.filled[i] = on;
        const sign: i32 = if (on) 1 else -1;
        const cx = i % dither_size;
        const cy = i / dither_size;
        for (0..2 * kernel_radius + 1) |y| for (0..2 * kernel_radius + 1) |x| {
            const dx = @as(i32, @intCast(x)) - kernel_radius;
            const dy = @as(i32, @intCast(y)) - kernel_radius;
            const at = ((cy + y + dither_size - kernel_radius) % dither_size) * dither_size +
                (cx + x + dither_size - kernel_radius) % dither_size;
            p.energy[at] += sign * kernel[@intCast(dx * dx + dy * dy)];
        };
    }

    fn extreme(p: *const Pattern, comptime filled: bool) usize {
        var best: usize = undefined;
        var score: i32 = if (filled) std.math.minInt(i32) else std.math.maxInt(i32);
        for (p.filled, p.energy, 0..) |occupied, e, i| {
            if (occupied == filled and (if (filled) e > score else e < score)) {
                score = e;
                best = i;
            }
        }
        return best;
    }
};

const kernel: [2 * kernel_radius * kernel_radius + 1]i32 = weights: {
    var out: [2 * kernel_radius * kernel_radius + 1]i32 = undefined;
    for (&out, 0..) |*w, i| w.* = @intFromFloat(@round(4096 * @exp(-@as(f64, @floatFromInt(i)) / 4.5)));
    break :weights out;
};

/// Void-and-cluster ranking on a torus. Cluster removals rank the sparse tail and void fills rank the rest.
fn blueNoise(rng: *Rng) [count]u8 {
    var order: [count]u16 = undefined;
    for (&order, 0..) |*entry, i| entry.* = @intCast(i);
    rng.shuffle(u16, &order);
    const initial = count / 8;
    var pattern: Pattern = .{};
    for (order[0..initial]) |i| pattern.set(i, true);
    for (0..count) |_| {
        const cluster = pattern.extreme(true);
        pattern.set(cluster, false);
        const hole = pattern.extreme(false);
        pattern.set(hole, true);
        if (hole == cluster) break;
    }
    var out: [count]u8 = undefined;
    var sparse = pattern;
    for (0..initial) |i| {
        const cluster = sparse.extreme(true);
        sparse.set(cluster, false);
        out[cluster] = @intCast((initial - i - 1) / (count / 256));
    }
    for (initial..count) |i| {
        const hole = pattern.extreme(false);
        pattern.set(hole, true);
        out[hole] = @intCast(i / (count / 256));
    }
    return out;
}
