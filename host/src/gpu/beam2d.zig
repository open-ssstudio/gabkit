//! Beams, lightning, aim lines and polylines (docs/host.md, "Beams, lightning and polylines"). Each one is a helper that
//! fills a caller's slice with ordinary 2D shapes (`gpu.Shape`), so it adds no `gpu.World` variant: the game puts the shapes
//! in the world list like any other. Nothing here allocates, keeps state or reads a clock. The shape counts have fixed
//! caps (`Polyline.max_points`, `Bolt.max_detail`). Give `emit` a slice of at least the type's `max_shapes`: a shorter one is
//! a mistake and fails an assertion in debug builds, and in release builds it keeps the first shapes that fit. The glow of a
//! beam or bolt is written before its core, so a short slice loses the core.
const std = @import("std");
const shape2d = @import("shape2d.zig");

/// The 2D shape the helpers write (`gpu.Shape`).
pub const Shape = shape2d.Shape;
/// The colour type of a shape (`gpu.Shape.color`).
pub const Color = shape2d.Color;
const Vec = [2]f32;

fn sub(a: Vec, b: Vec) Vec {
    return .{ a[0] - b[0], a[1] - b[1] };
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn mixColor(a: Color, b: Color, t: f32) Color {
    var out: Color = undefined;
    inline for (.{ "r", "g", "b", "a" }) |c| {
        @field(out, c) = @intFromFloat(std.math.clamp(@round(lerp(@floatFromInt(@field(a, c)), @floatFromInt(@field(b, c)), t)), 0, 255));
    }
    return out;
}

fn faded(c: Color, k: f32) Color {
    var out = c;
    out.a = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(c.a)) * k), 0, 255));
    return out;
}

/// Where emitted shapes go: a caller's slice that stops taking shapes when it is full.
const Sink = struct {
    out: []Shape,
    n: usize = 0,
    pixel: f32 = 0,
    additive: bool = false,

    fn add(s: *Sink, shape: Shape) void {
        if (s.n >= s.out.len) return;
        var sh = shape;
        sh.pixel = s.pixel;
        sh.additive = sh.additive or s.additive;
        s.out[s.n] = sh;
        s.n += 1;
    }

    fn done(s: Sink) []Shape {
        return s.out[0..s.n];
    }
};

/// How the corners of a `Polyline` look.
pub const Join = enum {
    /// A disc at each corner. With round caps the polyline is a chain of capsules.
    round,
    /// The outer corner is a sharp point, unless the turn is so sharp that the point would reach past `miter_limit` times
    /// half the width. That corner is round instead.
    miter,
    /// Flat segments that just meet. The outer side of a corner shows a notch.
    none,
};

/// A line through several points, with corners. Colour and width can change along it, like Godot's `Line2D` gradient and
/// width curve, but linearly and by whole segments: each segment has one width and one colour.
///
/// It is drawn as one shape per segment plus one disc per round corner or cap, so a translucent or additive polyline shows
/// a brighter spot where two shapes overlap. Use an opaque colour when that matters.
pub const Polyline = struct {
    /// The points in order. Only the first `max_points` count. A point that is not finite or that repeats the one before is skipped.
    points: []const Vec,
    /// The width at the first point.
    width: f32,
    /// The colour at the first point.
    color: Color,
    /// The colour at the last point, or null for one colour. It changes along the length.
    color_end: ?Color = null,
    /// The width at the last point, or null for the same width. It changes along the length.
    width_end: ?f32 = null,
    /// The look of the corners. Round by default.
    join: Join = .round,
    /// For `.miter`: the longest point of a corner as a multiple of half the width. Godot's default is 2. Zero, a negative
    /// number or NaN makes every corner round.
    miter_limit: f32 = 2,
    /// Round ends. Otherwise the ends are flat.
    round_caps: bool = true,
    /// Draws every shape additively, so overlaps get brighter.
    additive: bool = false,
    /// The `pixel` of every shape (see `gpu.Shape.pixel`).
    pixel: f32 = 0,

    /// The most points. Further points are ignored.
    pub const max_points = 64;
    /// The most shapes `emit` can write.
    pub const max_shapes = 2 * max_points;

    /// Writes the shapes into `out`, which should hold `max_shapes`, and returns the part that is used.
    pub fn emit(p: Polyline, out: []Shape) []Shape {
        std.debug.assert(out.len >= max_shapes);
        var sink: Sink = .{ .out = out, .pixel = p.pixel, .additive = p.additive };
        p.write(&sink);
        return sink.done();
    }

    fn write(p: Polyline, sink: *Sink) void {
        const path = Path.of(p.points);
        if (path.n == 0) return;
        const end_width = p.width_end orelse p.width;
        if (path.n == 1) {
            if (p.round_caps) sink.add(.disc(path.pts[0], p.width * 0.5, p.color));
            return;
        }
        const capsules = p.join == .round and p.round_caps;
        for (0..path.n - 1) |i| {
            const mid = path.midArc(i);
            const w = lerp(p.width, end_width, mid);
            const half = w * 0.5;
            const color = if (p.color_end) |e| mixColor(p.color, e, mid) else p.color;
            var a = path.pts[i];
            var b = path.pts[i + 1];
            if (p.join == .miter) {
                if (i > 0) if (path.miter(i, p.miter_limit)) |t| {
                    a = sub(a, scaleVec(path.dir[i], half * t));
                };
                if (i + 2 < path.n) if (path.miter(i + 1, p.miter_limit)) |t| {
                    b = .{ b[0] + path.dir[i][0] * half * t, b[1] + path.dir[i][1] * half * t };
                };
            }
            sink.add(if (capsules) .capsule(a, b, half, color) else .line(a, b, w, color));
        }
        for (0..path.n) |i| {
            const interior = i > 0 and i + 1 < path.n;
            const disc = if (interior)
                (p.join == .round and !p.round_caps and path.turns(i)) or (p.join == .miter and path.miter(i, p.miter_limit) == null)
            else
                p.round_caps and p.join != .round;
            if (!disc) continue;
            // The disc is as wide as the wider of the segments that meet there, so a taper never shows a step.
            var half: f32 = 0;
            if (i > 0) half = @max(half, lerp(p.width, end_width, path.midArc(i - 1)) * 0.5);
            if (i + 1 < path.n) half = @max(half, lerp(p.width, end_width, path.midArc(i)) * 0.5);
            const s = path.arc(i);
            sink.add(.disc(path.pts[i], half, if (p.color_end) |e| mixColor(p.color, e, s) else p.color));
        }
    }
};

fn scaleVec(a: Vec, k: f32) Vec {
    return .{ a[0] * k, a[1] * k };
}

/// A polyline cleaned for drawing: no repeated or non-finite points, and each segment's direction and length.
const Path = struct {
    pts: [Polyline.max_points]Vec = undefined,
    /// The unit direction of segment `i`, from point `i` to point `i + 1`.
    dir: [Polyline.max_points]Vec = undefined,
    /// The length along the path up to point `i`.
    at: [Polyline.max_points]f32 = undefined,
    n: usize = 0,

    fn of(points: []const Vec) Path {
        var path: Path = .{};
        for (points) |p| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) continue;
            if (path.n > 0) {
                const d = sub(p, path.pts[path.n - 1]);
                const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
                if (!(len > 1e-4)) continue;
                path.dir[path.n - 1] = .{ d[0] / len, d[1] / len };
                path.at[path.n] = path.at[path.n - 1] + len;
            } else {
                path.at[0] = 0;
            }
            path.pts[path.n] = p;
            path.n += 1;
            if (path.n == Polyline.max_points) break;
        }
        return path;
    }

    fn length(path: Path) f32 {
        return path.at[path.n - 1];
    }

    /// How far along the path (0 to 1) point `i` is.
    fn arc(path: Path, i: usize) f32 {
        return path.at[i] / path.length();
    }

    /// How far along the path (0 to 1) the middle of segment `i` is.
    fn midArc(path: Path, i: usize) f32 {
        return (path.at[i] + path.at[i + 1]) * 0.5 / path.length();
    }

    /// Whether the path bends at interior point `i`.
    fn turns(path: Path, i: usize) bool {
        const a = path.dir[i - 1];
        const b = path.dir[i];
        return a[0] * b[0] + a[1] * b[1] < 1 - 1e-4;
    }

    /// How far, in half widths, each segment reaches past interior point `i` to make a sharp corner, or null when the
    /// corner is too sharp for `limit` and is drawn round. The reach is tan(turn / 2): both segments extend to the point
    /// where their outer edges meet.
    fn miter(path: Path, i: usize, limit: f32) ?f32 {
        if (!(limit > 0)) return null;
        const a = path.dir[i - 1];
        const b = path.dir[i];
        const c = a[0] * b[0] + a[1] * b[1];
        if (c >= 1 - 1e-6) return 0;
        const half_cos_sq = (1 + c) * 0.5;
        // The corner's point is half a width over cos(turn / 2) long.
        if (!(half_cos_sq > 1e-6) or 1 / half_cos_sq > limit * limit) return null;
        return @sqrt((1 - c) / (1 + c));
    }
};

/// One glowing beam: a bright core in a soft glow, with optional pulses that run along it. At most `max_shapes` shapes.
/// The glow is additive. In `pixel` mode it is one flat band at half strength, since a soft falloff would not match the art.
pub const Beam = struct {
    /// Where the beam starts.
    from: Vec,
    /// Where the beam ends.
    to: Vec,
    /// The width of the core, with round ends.
    width: f32,
    /// The colour of the bright core.
    core: Color,
    /// The glow's colour at its brightest. Its alpha is the strength.
    glow: Color,
    /// The width of the glow as a multiple of `width`.
    glow_scale: f32 = 3,
    /// Pulses that run along the beam, or null for none.
    scroll: ?Scroll = null,
    /// The game's clock in seconds. It only moves the pulses.
    time: f32 = 0,
    /// A glow disc at each end. Turn it off for a beam that leaves a sprite.
    glow_caps: bool = true,
    /// The `pixel` of every shape (see `gpu.Shape.pixel`).
    pixel: f32 = 0,

    /// Pulses that run along a beam: dashes of `color` in a band `scale` times as wide as the core, added over the glow.
    pub const Scroll = struct {
        /// The colour of the pulses.
        color: Color,
        /// The length of a pulse and the wanted gap (the gap adjusts so whole pulses fit, see `gpu.Dash`).
        on: f32,
        /// The wanted gap between pulses.
        off: f32,
        /// How fast the pulses run from `from` to `to`, in units per second. Negative runs the other way.
        speed: f32,
        /// How wide the pulse band is, as a multiple of the core width.
        scale: f32 = 1.8,
    };

    /// The most shapes `emit` can write.
    pub const max_shapes = 6;

    /// Writes the shapes into `out`, which should hold `max_shapes`, and returns the part that is used. The glow comes
    /// first and the core last, so a slice that is too short loses the core.
    pub fn emit(b: Beam, out: []Shape) []Shape {
        std.debug.assert(out.len >= max_shapes);
        var sink: Sink = .{ .out = out, .pixel = b.pixel };
        const glow_half = b.width * 0.5 * b.glow_scale;
        glowSegment(&sink, b.from, b.to, glow_half, b.glow);
        if (b.glow_caps and b.pixel <= 0) {
            const d = sub(b.to, b.from);
            const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
            if (len > 1e-4) {
                const u: Vec = .{ d[0] / len, d[1] / len };
                glowCap(&sink, b.from, scaleVec(u, -1), glow_half, b.glow);
                glowCap(&sink, b.to, u, glow_half, b.glow);
            }
        }
        if (b.scroll) |s| {
            var pulses = Shape.line(b.from, b.to, b.width * s.scale, s.color);
            pulses.dash = .{ .on = s.on, .off = s.off, .shift = b.time * s.speed };
            pulses.additive = true;
            sink.add(pulses);
        }
        sink.add(.capsule(b.from, b.to, b.width * 0.5, b.core));
        return sink.done();
    }
};

/// The glow of one straight stretch: two bands that fade out toward their outer edges, so the strength is a tent across the
/// width. A flat end. Zero length draws nothing.
fn glowSegment(sink: *Sink, a: Vec, b: Vec, half: f32, glow: Color) void {
    const d = sub(b, a);
    const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
    if (!(len > 1e-4) or !(half > 0)) return;
    if (sink.pixel > 0) {
        var flat = Shape.line(a, b, half * 2, faded(glow, 0.5));
        flat.additive = true;
        sink.add(flat);
        return;
    }
    // The shape's own frame has its y axis along (-dy, dx): the first band is on the -y side, fading outward toward -y.
    const n: Vec = .{ -d[1] / len, d[0] / len };
    const q = half * 0.5;
    const clear = faded(glow, 0);
    var near = Shape.line(.{ a[0] - n[0] * q, a[1] - n[1] * q }, .{ b[0] - n[0] * q, b[1] - n[1] * q }, half, clear);
    near.gradient = .{ .vertical = glow };
    near.additive = true;
    sink.add(near);
    var far = Shape.line(.{ a[0] + n[0] * q, a[1] + n[1] * q }, .{ b[0] + n[0] * q, b[1] + n[1] * q }, half, glow);
    far.gradient = .{ .vertical = clear };
    far.additive = true;
    sink.add(far);
}

/// The rounded end of a glow: a soft disc a little past the end of the band, `out` being the way the beam leaves the end.
/// It is dimmer than the band and mostly outside it, so the overlap does not show as a bright knob.
fn glowCap(sink: *Sink, at: Vec, out: Vec, half: f32, glow: Color) void {
    const shift = half * 0.4;
    glowDisc(sink, .{ at[0] + out[0] * shift, at[1] + out[1] * shift }, half * 0.9, faded(glow, 0.6));
}

/// A soft round glow that is strongest in the middle.
fn glowDisc(sink: *Sink, at: Vec, radius: f32, glow: Color) void {
    if (!(radius > 0)) return;
    var disc = Shape.disc(at, radius, glow);
    disc.gradient = .{ .radial = faded(glow, 0) };
    disc.additive = true;
    sink.add(disc);
}

/// A jagged lightning bolt from `from` to `to`, with a core and a glow. Its shape comes from recursive midpoint
/// displacement: the middle of the line is pushed to the side, then the middle of each half, with half the push each round.
/// Every push is a hash of `seed`, the time step and the point's index, so the same `seed` and `time` always give the same
/// bolt: no random generator is kept, and a still frame and a replay match. The shape changes `rate` times a second and
/// holds between changes. At most `max_shapes` shapes.
pub const Bolt = struct {
    /// Where the bolt starts.
    from: Vec,
    /// Where the bolt ends.
    to: Vec,
    /// The width of the core at `from`.
    width: f32,
    /// The colour of the bright core.
    core: Color,
    /// The colour of the glow around the core. Its alpha is the strength.
    glow: Color,
    /// The width of the glow as a multiple of `width`.
    glow_scale: f32 = 3,
    /// Tells one bolt from another. Give each bolt its own, such as its entity id.
    seed: u32 = 0,
    /// The game's clock in seconds.
    time: f32 = 0,
    /// How many times a second the shape changes. Zero holds one shape.
    rate: f32 = 20,
    /// How many rounds of splitting the line: `2^detail` segments, from 1 to `max_detail`.
    detail: u8 = 3,
    /// The first push, as a fraction of the length. Later pushes are half, a quarter, and so on, so no point is ever farther
    /// from the straight line than twice this fraction of the length. The points never move along the line, so the bolt
    /// never doubles back.
    jitter: f32 = 0.12,
    /// The width at `to` as a fraction of `width`.
    taper: f32 = 1,
    /// A glow disc at each end. Turn it off for a bolt that leaves a sprite.
    glow_caps: bool = true,
    /// The `pixel` of every shape (see `gpu.Shape.pixel`).
    pixel: f32 = 0,

    /// The largest `detail`.
    pub const max_detail = 5;
    /// The most segments a bolt has: `2^max_detail`.
    pub const max_segments = 1 << max_detail;
    /// The most points `points` writes.
    pub const max_vertices = max_segments + 1;
    /// The most shapes `emit` can write: a glow band pair per segment, a glow disc per point, a core capsule per segment.
    pub const max_shapes = 2 * max_segments + max_vertices + max_segments;

    /// The points of the bolt now, from `from` to `to`, written into `out`. A game can use them, for example to place sparks.
    pub fn points(b: Bolt, out: *[max_vertices]Vec) []const Vec {
        const depth: u6 = @intCast(std.math.clamp(b.detail, 1, max_detail));
        const n: usize = @as(usize, 1) << depth;
        out[0] = b.from;
        out[n] = b.to;
        const d = sub(b.to, b.from);
        const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
        if (!(len > 1e-4)) {
            @memset(out[0 .. n + 1], b.from);
            return out[0 .. n + 1];
        }
        const perp: Vec = .{ -d[1] / len, d[0] / len };
        const step = stepOf(b.time, b.rate);
        var amp = b.jitter * len;
        var stride = n;
        while (stride > 1) : (stride /= 2) {
            const half = stride / 2;
            var i = half;
            while (i < n) : (i += stride) {
                const o = amp * unit(hash(b.seed, step, @intCast(i)));
                out[i] = .{
                    (out[i - half][0] + out[i + half][0]) * 0.5 + perp[0] * o,
                    (out[i - half][1] + out[i + half][1]) * 0.5 + perp[1] * o,
                };
            }
            amp *= 0.5;
        }
        return out[0 .. n + 1];
    }

    /// Writes the shapes into `out`, which should hold `max_shapes`, and returns the part that is used. The glow comes
    /// first and the core last, so a slice that is too short loses the core.
    pub fn emit(b: Bolt, out: []Shape) []Shape {
        std.debug.assert(out.len >= max_shapes);
        var buf: [max_vertices]Vec = undefined;
        const pts = b.points(&buf);
        var sink: Sink = .{ .out = out, .pixel = b.pixel };
        const path = Path.of(pts);
        const end_width = b.width * b.taper;
        const caps = b.glow_caps and b.pixel <= 0;
        for (0..path.n -| 1) |i| {
            const w = lerp(b.width, end_width, path.midArc(i));
            glowSegment(&sink, path.pts[i], path.pts[i + 1], w * 0.5 * b.glow_scale, b.glow);
        }
        if (caps and path.n > 1) for (0..path.n) |i| {
            const half = lerp(b.width, end_width, path.arc(i)) * 0.5 * b.glow_scale;
            if (i == 0) {
                glowCap(&sink, path.pts[0], scaleVec(path.dir[0], -1), half, b.glow);
            } else if (i + 1 == path.n) {
                glowCap(&sink, path.pts[i], path.dir[i - 1], half, b.glow);
            } else if (path.turns(i)) {
                glowDisc(&sink, path.pts[i], half, faded(b.glow, 0.6));
            }
        };
        const core: Polyline = .{ .points = pts, .width = b.width, .color = b.core, .width_end = end_width };
        core.write(&sink);
        return sink.done();
    }
};

/// The time step as the bits of a signed number, so negative times change the bolt too. NaN is step 0, and a huge step is held
/// at a billion.
fn stepOf(time: f32, rate: f32) u32 {
    const k = @floor(time * rate);
    if (std.math.isNan(k)) return 0;
    const step: i64 = @intFromFloat(std.math.clamp(k, -1e9, 1e9));
    return @truncate(@as(u64, @bitCast(step)));
}

/// A 32-bit hash of three numbers (the finalizer of MurmurHash3 over a mix of them).
fn hash(seed: u32, step: u32, index: u32) u32 {
    var h = seed *% 0x9E3779B1 +% step *% 0x85EBCA6B +% index *% 0xC2B2AE35 +% 0x27D4EB2F;
    h ^= h >> 16;
    h *%= 0x85EBCA6B;
    h ^= h >> 13;
    h *%= 0xC2B2AE35;
    h ^= h >> 16;
    return h;
}

/// A hash as a number from -1 up to (not including) 1, exactly: 24 bits, so every step is a float.
fn unit(h: u32) f32 {
    return @as(f32, @floatFromInt(h >> 8)) * (1.0 / 8388608.0) - 1.0;
}

/// An aim line: dashes that march from `from` toward `to`, with an optional ring around the target. At most `max_shapes`
/// shapes. The dash gap adjusts so whole dashes fit, so the dashes stretch a little as the line changes length.
pub const AimLine = struct {
    /// Where the line starts.
    from: Vec,
    /// The target, where the dashes march to.
    to: Vec,
    /// The width of the dashes and of the ring stroke.
    width: f32,
    /// The colour of the dashes and the ring.
    color: Color,
    /// The length of a dash and the wanted gap.
    on: f32,
    /// The wanted gap between dashes.
    off: f32,
    /// How fast the dashes march toward `to`, in units per second. Negative marches back.
    speed: f32 = 0,
    /// The game's clock in seconds.
    time: f32 = 0,
    /// Dots instead of dashes on the line: round ends, and `on` is ignored there. The ring then has dashes as long as the width.
    dots: bool = false,
    /// Space left clear at the start and before the target.
    start_gap: f32 = 0,
    /// Space left clear before the target.
    end_gap: f32 = 0,
    /// The outer radius of a ring around `to` whose dashes turn with the line's, or zero for none. Its stroke is `width`.
    target_radius: f32 = 0,
    /// The `pixel` of every shape (see `gpu.Shape.pixel`).
    pixel: f32 = 0,

    /// The most shapes `emit` can write.
    pub const max_shapes = 2;

    /// Writes the shapes into `out`, which should hold `max_shapes`, and returns the part that is used.
    pub fn emit(l: AimLine, out: []Shape) []Shape {
        std.debug.assert(out.len >= max_shapes);
        var sink: Sink = .{ .out = out, .pixel = l.pixel };
        const d = sub(l.to, l.from);
        const len = @sqrt(d[0] * d[0] + d[1] * d[1]);
        const on: f32 = if (l.dots) 0 else l.on;
        const dash: shape2d.Dash = .{ .on = on, .off = l.off, .shift = l.time * l.speed };
        if (len > l.start_gap + l.end_gap + 1e-4) {
            const u: Vec = .{ d[0] / len, d[1] / len };
            const a: Vec = .{ l.from[0] + u[0] * l.start_gap, l.from[1] + u[1] * l.start_gap };
            const b: Vec = .{ l.to[0] - u[0] * l.end_gap, l.to[1] - u[1] * l.end_gap };
            var line = if (l.dots) Shape.capsule(a, b, l.width * 0.5, l.color) else Shape.line(a, b, l.width, l.color);
            line.dash = dash;
            sink.add(line);
        }
        if (l.target_radius > 0) {
            var ring = Shape.ring(l.to, l.target_radius, l.width, l.color);
            ring.dash = .{ .on = if (l.dots) l.width else l.on, .off = l.off, .shift = dash.shift };
            sink.add(ring);
        }
        return sink.done();
    }
};
