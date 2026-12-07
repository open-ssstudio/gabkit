//! The CPU half of 3D dynamic lighting (docs/3d.md "Lights and shadows"): the cluster grid and the assignment of lights to
//! its cells, the cascade fit of the sun's shadow, the spot and cube-face shadow matrices and the shadow atlas layout.
//! Pure maths on `gk_scene3d` types: no GPU, no SDL, no allocation here except into the lists the caller hands in.
//!
//! Conventions are the renderer's: view space looks down -Z, clip space is Metal's (+y up, z in [0, 1], reversed: near is
//! 1), a shadow matrix maps world to the clip space of the map, and `v = 0.5 - 0.5 * ndc.y` is the atlas row.
const std = @import("std");
const g3 = @import("gk_scene3d");

pub const Vec3 = g3.Vec3;
pub const Mat4 = g3.Mat4;
pub const Aabb = g3.Aabb;

/// Lights one scene submits per frame past which the rest are dropped (in submission order, and counted).
/// The widest spot half angle (radians) the light list and the shadow map both accept: just under 90 degrees.
pub const max_spot_angle: f32 = 1.5;
/// The default and the bounds of the atlas side the settings may reach (`Shadows.max_atlas_side`).
pub const atlas_side_default: u32 = 8192;
pub const atlas_side_min: u32 = 512;
pub const atlas_side_max: u32 = 16384;
pub const max_lights = 1024;
/// Lights one cluster holds. A crowded cluster keeps the ones that matter most there (`Lamp`'s importance), whatever order the
/// lights were submitted in, and counts as an overflow.
pub const max_per_cluster = 48;
pub const max_cascades = 4;
pub const max_shadow_spots = 4;
pub const max_shadow_points = 4;
/// Shadow maps one scene renders: the cascades, the spots, six faces per point light.
pub const max_slices = max_cascades + max_shadow_spots + 6 * max_shadow_points;
/// Clusters along the longer screen axis, and depth slices.
pub const grid_long = 16;
pub const grid_depth = 24;
pub const max_cells = grid_long * grid_long * grid_depth;

// ---------------------------------------------------------------------------------------------------------------------
// Cluster grid

pub const Grid = struct {
    nx: u32,
    ny: u32,
    nz: u32 = grid_depth,
    ortho: bool,
    /// View depths (positive, distance along the view direction) of the first and last slice boundary.
    near: f32,
    far: f32,

    /// A grid for a viewport of the given aspect (width / height): `grid_long` clusters along the longer side.
    pub fn init(aspect: f32, ortho: bool, near: f32, far: f32) Grid {
        const a = if (std.math.isFinite(aspect) and aspect > 1e-3) aspect else 1;
        var nx: u32 = grid_long;
        var ny: u32 = grid_long;
        if (a >= 1) ny = std.math.clamp(@as(u32, @intFromFloat(@round(@as(f32, grid_long) / a))), 1, grid_long) else nx = std.math.clamp(@as(u32, @intFromFloat(@round(@as(f32, grid_long) * a))), 1, grid_long);
        return .{ .nx = nx, .ny = ny, .ortho = ortho, .near = near, .far = far };
    }

    pub fn cells(g: Grid) usize {
        return @as(usize, g.nx) * g.ny * g.nz;
    }

    /// The factor the shader multiplies a depth (offset by near; the log of its ratio to near for a perspective grid) by.
    pub fn scale(g: Grid) f32 {
        const n: f32 = @floatFromInt(g.nz);
        return if (g.ortho) n / (g.far - g.near) else n / @log(g.far / g.near);
    }

    /// The fractional slice of a view depth (not clamped).
    pub fn sliceOf(g: Grid, depth: f32) f32 {
        return if (g.ortho) (depth - g.near) * g.scale() else @log(@max(depth, g.near) / g.near) * g.scale();
    }

    /// The view depth of slice boundary `k` (0 is near, `nz` is far).
    pub fn depthOf(g: Grid, k: f32) f32 {
        const t = k / @as(f32, @floatFromInt(g.nz));
        return if (g.ortho) g.near + (g.far - g.near) * t else g.near * std.math.exp(@log(g.far / g.near) * t);
    }

    pub fn index(g: Grid, i: u32, j: u32, k: u32) usize {
        return (@as(usize, k) * g.ny + j) * g.nx + i;
    }
};

/// The view-space box of every cell (`Grid.index` order); `out.len` must be `g.cells()`. `inv_proj` is the inverse of the
/// camera's projection (Metal clip space). A cell's x runs left to right and its y top to bottom, as on the screen.
pub fn froxels(g: Grid, inv_proj: Mat4, out: []Aabb) void {
    std.debug.assert(out.len == g.cells());
    var near_pts: [(grid_long + 1) * (grid_long + 1)]Vec3 = undefined;
    var far_pts: [(grid_long + 1) * (grid_long + 1)]Vec3 = undefined;
    const stride = g.nx + 1;
    var j: u32 = 0;
    while (j <= g.ny) : (j += 1) {
        var i: u32 = 0;
        while (i <= g.nx) : (i += 1) {
            const x = -1 + 2 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(g.nx));
            const y = 1 - 2 * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(g.ny));
            near_pts[j * stride + i] = unprojectPoint(inv_proj, x, y, 1);
            far_pts[j * stride + i] = unprojectPoint(inv_proj, x, y, 0);
        }
    }
    const span = g.far - g.near;
    var k: u32 = 0;
    while (k < g.nz) : (k += 1) {
        const t0 = (g.depthOf(@floatFromInt(k)) - g.near) / span;
        const t1 = (g.depthOf(@floatFromInt(k + 1)) - g.near) / span;
        j = 0;
        while (j < g.ny) : (j += 1) {
            var i: u32 = 0;
            while (i < g.nx) : (i += 1) {
                var lo = Vec3.splat(std.math.inf(f32));
                var hi = lo.neg();
                const corners = [4]usize{ j * stride + i, j * stride + i + 1, (j + 1) * stride + i, (j + 1) * stride + i + 1 };
                for (corners) |c| {
                    for ([2]f32{ t0, t1 }) |t| {
                        const p = near_pts[c].lerp(far_pts[c], t);
                        lo = lo.min(p);
                        hi = hi.max(p);
                    }
                }
                out[g.index(i, j, k)] = .{ .min = lo, .max = hi };
            }
        }
    }
}

fn unprojectPoint(inv: Mat4, x: f32, y: f32, z: f32) Vec3 {
    const p = inv.mulVec4(g3.Vec4.init(x, y, z, 1));
    const w = if (@abs(p.w) > 1e-12) p.w else 1e-12;
    return Vec3.init(p.x / w, p.y / w, p.z / w);
}

const Range = struct { i0: u32, i1: u32, j0: u32, j1: u32, k0: u32, k1: u32 };

/// The cells whose box can touch the view-space sphere, as a conservative index range; null when it is outside the grid's depth.
fn cellRange(g: Grid, proj: Mat4, s: g3.Sphere) ?Range {
    const depth = -s.center.z;
    const d0 = depth - s.radius;
    const d1 = depth + s.radius;
    if (d1 < g.near or d0 > g.far) return null;
    const last_z = g.nz - 1;
    const k0: u32 = @intFromFloat(std.math.clamp(@floor(g.sliceOf(@max(d0, g.near))), 0, @as(f32, @floatFromInt(last_z))));
    const k1: u32 = @intFromFloat(std.math.clamp(@floor(g.sliceOf(@min(d1, g.far))), 0, @as(f32, @floatFromInt(last_z))));
    var r: Range = .{ .i0 = 0, .i1 = g.nx - 1, .j0 = 0, .j1 = g.ny - 1, .k0 = k0, .k1 = k1 };
    if (!g.ortho and d0 <= g.near) return r;
    var lo_x: f32 = std.math.inf(f32);
    var hi_x: f32 = -std.math.inf(f32);
    var lo_y = lo_x;
    var hi_y = hi_x;
    for (0..8) |c| {
        const p = Vec3.init(
            s.center.x + if (c & 1 != 0) s.radius else -s.radius,
            s.center.y + if (c & 2 != 0) s.radius else -s.radius,
            s.center.z + if (c & 4 != 0) s.radius else -s.radius,
        );
        const clip = proj.mulVec4(g3.Vec4.fromVec3(p, 1));
        if (!(clip.w > 1e-5)) return r;
        const x = clip.x / clip.w;
        const y = clip.y / clip.w;
        lo_x = @min(lo_x, x);
        hi_x = @max(hi_x, x);
        lo_y = @min(lo_y, y);
        hi_y = @max(hi_y, y);
    }
    const fx: f32 = @floatFromInt(g.nx);
    const fy: f32 = @floatFromInt(g.ny);
    if (hi_x < -1 or lo_x > 1 or hi_y < -1 or lo_y > 1) return null;
    r.i0 = @intFromFloat(std.math.clamp(@floor((lo_x * 0.5 + 0.5) * fx), 0, fx - 1));
    r.i1 = @intFromFloat(std.math.clamp(@floor((hi_x * 0.5 + 0.5) * fx), 0, fx - 1));
    r.j0 = @intFromFloat(std.math.clamp(@floor((0.5 - hi_y * 0.5) * fy), 0, fy - 1));
    r.j1 = @intFromFloat(std.math.clamp(@floor((0.5 - lo_y * 0.5) * fy), 0, fy - 1));
    return r;
}

/// The squared distance from a point to a box (zero inside it).
fn boxGap2(box: Aabb, p: Vec3) f32 {
    const dx = @max(@max(box.min.x - p.x, p.x - box.max.x), 0);
    const dy = @max(@max(box.min.y - p.y, p.y - box.max.y), 0);
    const dz = @max(@max(box.min.z - p.z, p.z - box.max.z), 0);
    return dx * dx + dy * dy + dz * dz;
}

fn touches(box: Aabb, s: g3.Sphere) bool {
    return boxGap2(box, s.center) <= s.radius * s.radius;
}

/// What the cluster cap needs to rank a light: where it is and how far it reaches (view space), and how strong it is.
pub const Lamp = struct {
    position: Vec3,
    range: f32,
    /// The light's intensity times its colour's luminance: finite and not negative.
    weight: f32,
    /// Whether the light's bounding sphere is the range sphere around `position` (a point light), so a cell's distance to the
    /// sphere's centre is its distance to the light.
    point: bool = true,
};

/// How much a light adds at the nearest point of a cell, `d2` squared metres away: the shader's own falloff (the windowed inverse
/// square) times the light's weight. Cheap, and it ranks the lights of one cell the way the eye would. Never NaN.
fn importance(d2: f32, l: Lamp) f32 {
    const u = d2 / (l.range * l.range);
    const window = @max(1 - u * u, 0);
    const v = l.weight * window * window / (d2 + 0.0625);
    return if (std.math.isNan(v)) 0 else v;
}

/// Whether the light at slot `a` of a cell is less important than the one at `b`. A tie goes to the lower light index, so the
/// kept set is the top of a total order and never depends on the order the lights were met in.
fn weaker(sc: []const f32, idx: []const u32, a: usize, b: usize) bool {
    return sc[a] < sc[b] or (sc[a] == sc[b] and idx[a] > idx[b]);
}

fn swap(sc: []f32, idx: []u32, a: usize, b: usize) void {
    std.mem.swap(f32, &sc[a], &sc[b]);
    std.mem.swap(u32, &idx[a], &idx[b]);
}

/// A full cell is a min-heap on importance, the weakest light at the root. A light stronger than the root replaces it.
fn heapOffer(sc: []f32, idx: []u32, count: u32, light: u32, score: f32) u32 {
    if (count < max_per_cluster) {
        var at: usize = count;
        sc[at] = score;
        idx[at] = light;
        while (at > 0) {
            const parent = (at - 1) / 2;
            if (!weaker(sc, idx, at, parent)) break;
            swap(sc, idx, at, parent);
            at = parent;
        }
        return count + 1;
    }
    if (score < sc[0] or (score == sc[0] and light > idx[0])) return count;
    sc[0] = score;
    idx[0] = light;
    var at: usize = 0;
    while (true) {
        const left = 2 * at + 1;
        if (left >= max_per_cluster) break;
        const weakest = if (left + 1 < max_per_cluster and weaker(sc, idx, left + 1, left)) left + 1 else left;
        if (!weaker(sc, idx, weakest, at)) break;
        swap(sc, idx, weakest, at);
        at = weakest;
    }
    return count;
}

const overflow_flag: u32 = 1 << 31;

/// The inputs and scratch of `assignLights`, named so a call reads without counting arguments.
pub const AssignOptions = struct {
    /// The cluster grid.
    grid: Grid,
    /// The projection matrix of the view.
    proj: Mat4,
    /// `froxels`' output.
    bounds: []const Aabb,
    /// Each light's view-space bound. Sphere `n` is light index `n`.
    spheres: []const g3.Sphere,
    /// `lamps[n]` is the importance of sphere `n`.
    lamps: []const Lamp,
    /// A scratch of `grid.cells()` entries.
    counts: []u32,
    /// Receives one word per cell (`first index << 8 | count`, count at most `max_per_cluster`).
    cells: []u32,
    /// Receives the light indices the cells point into, appended (the caller reserved nothing: it grows here, only when the
    /// list has never been this long).
    indices: *std.ArrayList(u32),
    /// A scratch the caller sizes to `grid.cells() * max_per_cluster` (it is only read when there are more than `max_per_cluster`
    /// lights: a cell cannot overflow before), so that a frame that first overflows allocates nothing.
    scores: []f32,
    /// Grows `indices` when it has never been this long.
    allocator: std.mem.Allocator,
};

/// Assigns each sphere to the cells it touches (see `AssignOptions`). A cell with more lights than the cap keeps the most
/// important ones (`importance`), whatever the order of the lights. Returns the number of cells that lost a light to the cap.
pub fn assignLights(o: AssignOptions) !u32 {
    const g = o.grid;
    const proj = o.proj;
    const bounds = o.bounds;
    const spheres = o.spheres;
    const lamps = o.lamps;
    const counts = o.counts;
    const cells = o.cells;
    const indices = o.indices;
    const scores = o.scores;
    const a = o.allocator;
    const n = g.cells();
    std.debug.assert(bounds.len == n and counts.len >= n and cells.len >= n and lamps.len == spheres.len);
    std.debug.assert(spheres.len <= max_per_cluster or scores.len >= n * max_per_cluster);
    @memset(counts[0..n], 0);
    for (spheres) |*s| {
        const r = cellRange(g, proj, s.*) orelse continue;
        var k = r.k0;
        while (k <= r.k1) : (k += 1) {
            var j = r.j0;
            while (j <= r.j1) : (j += 1) {
                var i = r.i0;
                while (i <= r.i1) : (i += 1) {
                    const c = g.index(i, j, k);
                    if (touches(bounds[c], s.*)) counts[c] += 1;
                }
            }
        }
    }
    // Each cell's first slot in `indices`. A crowded cell also gets the next `max_per_cluster` slots of `scores`, so that scratch is
    // as big as the crowded cells, not as the whole list; `counts` then holds that slot above the 8 bits of the cell's fill.
    var total: u32 = 0;
    var overflow: u32 = 0;
    for (0..n) |c| {
        cells[c] = total;
        if (counts[c] > max_per_cluster) {
            cells[c] |= overflow_flag;
            counts[c] = overflow << 8;
            overflow += 1;
            total += max_per_cluster;
        } else {
            total += counts[c];
            counts[c] = 0;
        }
    }
    const start = indices.items.len;
    try indices.ensureUnusedCapacity(a, total);
    indices.items.len += total;
    const out = indices.items[start..];
    for (spheres, lamps, 0..) |*s, lamp, light| {
        const r = cellRange(g, proj, s.*) orelse continue;
        var k = r.k0;
        while (k <= r.k1) : (k += 1) {
            var j = r.j0;
            while (j <= r.j1) : (j += 1) {
                var i = r.i0;
                while (i <= r.i1) : (i += 1) {
                    const c = g.index(i, j, k);
                    const gap2 = boxGap2(bounds[c], s.center);
                    if (gap2 > s.radius * s.radius) continue;
                    const first = cells[c] & ~overflow_flag;
                    if (cells[c] & overflow_flag != 0) {
                        const slot = counts[c] >> 8;
                        const fill = counts[c] & 255;
                        const own = if (lamp.point) gap2 else boxGap2(bounds[c], lamp.position);
                        const kept = heapOffer(scores[slot * max_per_cluster ..][0..max_per_cluster], out[first..][0..max_per_cluster], fill, @intCast(light), importance(own, lamp));
                        counts[c] = (slot << 8) | kept;
                    } else {
                        out[first + counts[c]] = @intCast(light);
                        counts[c] += 1;
                    }
                }
            }
        }
    }
    for (0..n) |c| cells[c] = (((cells[c] & ~overflow_flag) + @as(u32, @intCast(start))) << 8) | (counts[c] & 255);
    return overflow;
}

/// Deprecated: use `assignLights`; removed in 0.3.0.
pub fn assign(g: Grid, proj: Mat4, bounds: []const Aabb, spheres: []const g3.Sphere, lamps: []const Lamp, counts: []u32, cells: []u32, indices: *std.ArrayList(u32), scores: []f32, a: std.mem.Allocator) !u32 {
    return assignLights(.{ .grid = g, .proj = proj, .bounds = bounds, .spheres = spheres, .lamps = lamps, .counts = counts, .cells = cells, .indices = indices, .scores = scores, .allocator = a });
}

/// The bounding sphere of a spot light's cone (apex `position`, axis `dir` unit, half angle `outer`, length `range`): the
/// cone's own, when that is smaller than the range sphere.
pub fn spotSphere(position: Vec3, dir: Vec3, outer: f32, range: f32) g3.Sphere {
    const c = @cos(outer);
    if (c > 0.5) {
        const r = range / (2 * c);
        return .{ .center = position.add(dir.scale(r)), .radius = r };
    }
    return .{ .center = position, .radius = range };
}

// ---------------------------------------------------------------------------------------------------------------------
// Shadow maps

/// An orthonormal light basis: `x` and `y` span the map, `l` is the direction the light travels. `p -> (x.p, y.p, l.p)`.
pub const Basis = struct {
    x: Vec3,
    y: Vec3,
    l: Vec3,

    /// A world box in light space: its centre's x and y, its half extents along them, and its range along `l`. Every
    /// cascade of a sun shares the basis, so these hold for all of them (`Cascade.cullBox` is this and the map's sides).
    pub fn span(b: Basis, box: Aabb) Span {
        const ctr = box.center();
        const h = box.halfExtent();
        const x = b.x;
        const y = b.y;
        const l = b.l;
        const rx = h.x * @abs(x.x) + h.y * @abs(x.y) + h.z * @abs(x.z);
        const ry = h.x * @abs(y.x) + h.y * @abs(y.y) + h.z * @abs(y.z);
        const rl = h.x * @abs(l.x) + h.y * @abs(l.y) + h.z * @abs(l.z);
        const t = ctr.dot(l);
        return .{ .x = ctr.dot(x), .y = ctr.dot(y), .rx = rx, .ry = ry, .t_lo = t - rl, .t_hi = t + rl };
    }

    pub const Span = struct { x: f32, y: f32, rx: f32, ry: f32, t_lo: f32, t_hi: f32 };
};

pub fn lightBasis(travel: Vec3) Basis {
    const l = travel.normalize(Vec3.init(0, -1, 0));
    const up = if (@abs(l.y) > 0.99) Vec3.unit_x else Vec3.unit_y;
    // View looks down -z' = l: z' = -l, x' = up x z', y' = z' x x'.
    const z = l.neg();
    const x = up.cross(z).normalize(Vec3.unit_x);
    const y = z.cross(x);
    return .{ .x = x, .y = y, .l = l };
}

pub const Cascade = struct {
    basis: Basis,
    /// The map's centre in light space (snapped to whole texels) and its half extent (the map is square).
    cx: f32,
    cy: f32,
    half: f32,
    /// The receivers' range along `basis.l`; `t_min` grows to the nearest caster toward the light.
    t_min: f32,
    t_max: f32,
    /// Metres per texel.
    texel: f32,
    /// The far view depth this cascade covers.
    split: f32,
    matrix: [16]f32 = @splat(0),

    /// Builds `matrix` once the depth range is final: `t_near` is the smallest `l.p` of anything that must be drawn.
    pub fn finalize(c: *Cascade) void {
        const range = @max(c.t_max - c.t_min, 1e-3);
        const x = c.basis.x;
        const y = c.basis.y;
        const l = c.basis.l;
        const inv = 1 / c.half;
        const rows = [3][4]f32{
            .{ x.x * inv, x.y * inv, x.z * inv, -c.cx * inv },
            .{ y.x * inv, y.y * inv, y.z * inv, -c.cy * inv },
            .{ -l.x / range, -l.y / range, -l.z / range, c.t_max / range },
        };
        var m: [16]f32 = @splat(0);
        for (rows, 0..) |row, r| for (row, 0..) |v, col| {
            m[col * 4 + r] = v;
        };
        m[15] = 1;
        c.matrix = m;
    }

    /// Whether a world sphere is outside the map's four sides (the depth range is not tested: casters toward the light still
    /// cast into the map).
    pub fn cullSphere(c: *const Cascade, center: Vec3, radius: f32) bool {
        return @abs(center.dot(c.basis.x) - c.cx) - radius > c.half or @abs(center.dot(c.basis.y) - c.cy) - radius > c.half;
    }

    /// Whether a world box is outside the map's sides; also the range of `l.p` over the box.
    pub fn cullBox(c: *const Cascade, box: Aabb) struct { outside: bool, t_lo: f32, t_hi: f32 } {
        const sp = c.basis.span(box);
        return .{
            .outside = @abs(sp.x - c.cx) - sp.rx > c.half or @abs(sp.y - c.cy) - sp.ry > c.half,
            .t_lo = sp.t_lo,
            .t_hi = sp.t_hi,
        };
    }
};

pub const CascadeInput = struct {
    /// World to view, and the inverse of the camera's projection (Metal clip space).
    view: Mat4,
    inv_proj: Mat4,
    ortho: bool,
    near: f32,
    far: f32,
    /// The view depth the cascades reach (at least `near`).
    max_depth: f32,
    /// 0 for the uniform split of an orthographic view, up to 1 for the logarithmic one of a perspective view.
    lambda: f32,
    count: u32,
    resolution: u32,
    /// Direction the sun's light travels.
    travel: Vec3,
};

/// The world corners of the slice of the view frustum between two view depths (near face first).
fn sliceCorners(inv_view: Mat4, inv_proj: Mat4, near: f32, far: f32, d0: f32, d1: f32) [8]Vec3 {
    var out: [8]Vec3 = undefined;
    const span = far - near;
    const xs = [2]f32{ -1, 1 };
    var n: usize = 0;
    for ([2]f32{ d0, d1 }) |d| {
        const t = (d - near) / span;
        for (xs) |y| for (xs) |x| {
            const pn = unprojectPoint(inv_proj, x, y, 1);
            const pf = unprojectPoint(inv_proj, x, y, 0);
            out[n] = inv_view.transformPoint(pn.lerp(pf, t));
            n += 1;
        };
    }
    return out;
}

/// Rounds a size up to a step of 1/64 of its octave, so a slowly changing camera does not change the map's extent every frame
/// (a changing extent changes every texel's world size and shimmers).
fn quantize(v: f32) f32 {
    if (!(v > 1e-6)) return 1e-6;
    const step = std.math.exp2(@floor(@log2(v)) - 6);
    return @ceil(v / step) * step;
}

/// Fits `in.count` cascades to the camera's view volume and snaps each to its own texel grid.
///
/// A perspective slice is bounded by a sphere (its radius does not change as the camera turns, so the map's size is constant and
/// the cascade does not shimmer). An orthographic view's slice is a box that never turns relative to a fixed iso camera, so it
/// is bounded by its box in light space, which is tighter; its extents are quantised (`quantize`). Either way the map centre is
/// snapped to a whole number of texels along the light's x and y, so a world point keeps the same sub-texel position while the
/// camera translates.
pub fn fitCascades(out: []Cascade, in: CascadeInput) void {
    std.debug.assert(out.len >= in.count and in.count >= 1 and in.count <= max_cascades);
    const inv_view = in.view.inverse() orelse Mat4.identity;
    const basis = lightBasis(in.travel);
    const res: f32 = @floatFromInt(in.resolution);
    const start = if (in.ortho) in.near else in.near;
    const end = @max(in.max_depth, start + 1e-3);
    var prev = start;
    var n: u32 = 0;
    while (n < in.count) : (n += 1) {
        const f = @as(f32, @floatFromInt(n + 1)) / @as(f32, @floatFromInt(in.count));
        const uniform = start + (end - start) * f;
        const split = if (in.ortho or start <= 0) uniform else blk: {
            const logarithmic = start * std.math.pow(f32, end / start, f);
            break :blk uniform + (logarithmic - uniform) * std.math.clamp(in.lambda, 0, 1);
        };
        const d1 = if (n + 1 == in.count) end else split;
        const corners = sliceCorners(inv_view, in.inv_proj, in.near, in.far, prev, d1);
        var lo = Vec3.splat(std.math.inf(f32));
        var hi = lo.neg();
        for (corners) |p| {
            const q = Vec3.init(p.dot(basis.x), p.dot(basis.y), p.dot(basis.l));
            lo = lo.min(q);
            hi = hi.max(q);
        }
        var half: f32 = undefined;
        var cx: f32 = undefined;
        var cy: f32 = undefined;
        if (in.ortho) {
            half = quantize(@max(hi.x - lo.x, hi.y - lo.y) * 0.5);
            cx = (lo.x + hi.x) * 0.5;
            cy = (lo.y + hi.y) * 0.5;
        } else {
            var centre = Vec3.zero;
            for (corners) |p| centre = centre.add(p);
            centre = centre.scale(1.0 / 8.0);
            var radius: f32 = 0;
            for (corners) |p| radius = @max(radius, p.sub(centre).length());
            half = quantize(radius);
            cx = centre.dot(basis.x);
            cy = centre.dot(basis.y);
        }
        // Four texels of margin so the filter never reads outside the map.
        half *= 1 + 4 / res;
        const texel = 2 * half / res;
        out[n] = .{
            .basis = basis,
            .cx = @floor(cx / texel + 0.5) * texel,
            .cy = @floor(cy / texel + 0.5) * texel,
            .half = half,
            .t_min = lo.z,
            .t_max = hi.z,
            .texel = texel,
            .split = d1,
        };
        prev = d1;
    }
}

/// A view-projection for a perspective shadow map from `eye` looking along `dir` (unit), with the given vertical field of view.
pub fn perspectiveMatrix(eye: Vec3, dir: Vec3, fov: f32, near: f32, far: f32) Mat4 {
    var cam = g3.Camera.perspective(fov, 1, near, far, .metal);
    cam.view = shadowView(eye, dir);
    return cam.viewProjection();
}

/// The world-to-view matrix of a shadow map from `eye` looking along `dir`; its forward axis is the negated third row.
pub fn shadowView(eye: Vec3, dir: Vec3) Mat4 {
    const up = if (@abs(dir.y) > 0.99) Vec3.unit_x else Vec3.unit_y;
    return Mat4.lookAt(eye, eye.add(dir), up);
}

/// The shadow map of a spot light: the matrix, and the world size of a texel at one metre (`2 tan(half fov) / res`).
pub fn spotShadow(position: Vec3, dir: Vec3, outer: f32, range: f32, res: u32) struct { matrix: Mat4, texel_per_metre: f32 } {
    const r: f32 = @floatFromInt(res);
    const tan_half = spotTanHalf(outer, res);
    const half = std.math.atan(tan_half);
    return .{
        .matrix = perspectiveMatrix(position, dir, 2 * half, shadowNear(range), shadowFar(range)),
        .texel_per_metre = 2 * tan_half / r,
    };
}

/// The tangent of a spot shadow map's half field of view: the cone a little widened so the filter stays inside the map.
pub fn spotTanHalf(outer: f32, res: u32) f32 {
    const r: f32 = @floatFromInt(res);
    return @tan(std.math.clamp(outer, 0.01, max_spot_angle)) * (1 + 6 / r);
}

/// The tangent of a cube face's half field of view: a little over 1 (90 degrees), so the filter stays inside a face.
pub fn cubeTanHalf(res: u32) f32 {
    const r: f32 = @floatFromInt(res);
    return 1 + 6 / r;
}

pub fn shadowNear(range: f32) f32 {
    return @max(0.05, range * 0.005);
}

/// The far plane of a local light's shadow maps: the range, or twice the near distance when the range does not reach past
/// the near plane (as `g3.Camera.perspective` places it). Scenes ignore a light whose range is not finite and positive.
pub fn shadowFar(range: f32) f32 {
    const n = shadowNear(range);
    return if (range > n) range else 2 * n;
}

/// The six faces of a point light's cube (+x, -x, +y, -y, +z, -z), a little wider than 90 degrees so the filter stays inside a
/// face; `texel_per_metre` is the world size of a texel at one metre.
pub fn cubeShadow(position: Vec3, range: f32, res: u32, matrices: *[6]Mat4) f32 {
    const r: f32 = @floatFromInt(res);
    const tan_half = cubeTanHalf(res);
    const fov = 2 * std.math.atan(tan_half);
    const dirs = [6]Vec3{ Vec3.unit_x, Vec3.unit_x.neg(), Vec3.unit_y, Vec3.unit_y.neg(), Vec3.unit_z, Vec3.unit_z.neg() };
    for (dirs, 0..) |d, i| matrices[i] = perspectiveMatrix(position, d, fov, shadowNear(range), shadowFar(range));
    return 2 * tan_half / r;
}

// ---------------------------------------------------------------------------------------------------------------------
// The shadow atlas

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

/// Where each map sits in the shadow atlas: the cascades in a block at the top (two to a row), then `spots + 6 * points` square
/// tiles of `light_res` below it. A pure function of the settings, so the atlas can be created ahead of any frame that uses it.
pub const AtlasLayout = struct {
    width: u32,
    height: u32,
    cascades: u32,
    sun_res: u32,
    light_res: u32,
    sun_height: u32,
    columns: u32,
    tiles: u32,

    pub fn init(cascades: u32, sun_res: u32, spots: u32, points: u32, light_res: u32) AtlasLayout {
        const sun_w: u32 = if (cascades == 0) 0 else @min(cascades, 2) * sun_res;
        const sun_h: u32 = if (cascades == 0) 0 else (cascades + 1) / 2 * sun_res;
        const tiles = spots + 6 * points;
        // Light tiles fill the width the cascades already take, or a near-square block when that is narrower.
        const square = std.math.sqrt(@as(f32, @floatFromInt(tiles)));
        const wanted_cols: u32 = if (tiles == 0) 0 else @min(tiles, @max(sun_w / light_res, @as(u32, @intFromFloat(@ceil(square)))));
        const w = @max(sun_w, wanted_cols * light_res);
        const cols = if (light_res == 0) 0 else w / light_res;
        const rows = if (tiles == 0) 0 else (tiles + cols - 1) / cols;
        return .{ .width = w, .height = sun_h + rows * light_res, .cascades = cascades, .sun_res = sun_res, .light_res = light_res, .sun_height = sun_h, .columns = cols, .tiles = tiles };
    }

    pub const Fitted = struct { layout: AtlasLayout, clamped: bool };

    /// The layout for these settings, with one resolution halved at a time (the one whose halving leaves the atlas closest to
    /// the cap; the larger on a tie) until both sides are at most `cap` texels, so the atlas never exceeds what a GPU can create.
    /// A pure function of its arguments, like `init`.
    pub fn fit(cascades: u32, sun_res: u32, spots: u32, points: u32, light_res: u32, cap: u32) Fitted {
        var sr = sun_res;
        var lr = light_res;
        var clamped = false;
        var l = init(cascades, sr, spots, points, lr);
        const tiles = spots + 6 * points;
        while ((l.width > cap or l.height > cap) and (sr > 64 or lr > 64)) {
            clamped = true;
            const can_sun = cascades != 0 and sr > 64;
            const can_light = tiles != 0 and lr > 64;
            if (can_sun and can_light) {
                const a = init(cascades, sr / 2, spots, points, lr);
                const b = init(cascades, sr, spots, points, lr / 2);
                const over_a = (a.width -| cap) + (a.height -| cap);
                const over_b = (b.width -| cap) + (b.height -| cap);
                if (over_b < over_a or (over_b == over_a and lr > sr)) lr /= 2 else sr /= 2;
            } else if (can_sun) {
                sr /= 2;
            } else if (can_light) {
                lr /= 2;
            } else break;
            l = init(cascades, sr, spots, points, lr);
        }
        return .{ .layout = l, .clamped = clamped };
    }

    pub fn cascadeRect(l: AtlasLayout, i: u32) Rect {
        return .{ .x = (i % 2) * l.sun_res, .y = (i / 2) * l.sun_res, .w = l.sun_res, .h = l.sun_res };
    }

    /// Tile `n` of the light block: spot `n`, or face `n - spots` of the points.
    pub fn lightRect(l: AtlasLayout, n: u32) Rect {
        std.debug.assert(n < l.tiles);
        return .{ .x = (n % l.columns) * l.light_res, .y = l.sun_height + (n / l.columns) * l.light_res, .w = l.light_res, .h = l.light_res };
    }
};

// ---------------------------------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// A small deterministic generator for the tests (no allocation, no platform random).
const Lcg = struct {
    state: u64,
    fn next(l: *Lcg) f32 {
        l.state = l.state *% 6364136223846793005 +% 1442695040888963407;
        return @as(f32, @floatFromInt(l.state >> 40)) / @as(f32, 1 << 24);
    }
    fn range(l: *Lcg, lo: f32, hi: f32) f32 {
        return lo + (hi - lo) * l.next();
    }
};

fn testCamera(ortho: bool, aspect: f32) g3.Camera {
    var cam = if (ortho) g3.Camera.ortho(20, aspect, 1, 60, .metal) else g3.Camera.perspective(0.9, aspect, 0.3, 80, .metal);
    cam.lookAt(Vec3.init(8, 12, 14), Vec3.init(0, 0, 0), Vec3.unit_y);
    return cam;
}

/// A view-space point of cell (i, j, k) at fractions u, v, w across it.
fn froxelPoint(g: Grid, inv_proj: Mat4, i: u32, j: u32, k: u32, u: f32, v: f32, w: f32) Vec3 {
    const x = -1 + 2 * (@as(f32, @floatFromInt(i)) + u) / @as(f32, @floatFromInt(g.nx));
    const y = 1 - 2 * (@as(f32, @floatFromInt(j)) + v) / @as(f32, @floatFromInt(g.ny));
    const t = (g.depthOf(@as(f32, @floatFromInt(k)) + w) - g.near) / (g.far - g.near);
    return unprojectPoint(inv_proj, x, y, 1).lerp(unprojectPoint(inv_proj, x, y, 0), t);
}

/// Every light the brute force says touches a cell is in it, and nothing else, for orthographic and perspective grids.
fn checkAssignment(ortho: bool, aspect: f32) !void {
    const a = testing.allocator;
    const cam = testCamera(ortho, aspect);
    const view = cam.viewMatrix();
    const proj = cam.projectionMatrix();
    const near: f32, const far: f32 = switch (cam.projection) {
        .perspective => |p| .{ p.near, p.far },
        .ortho => |p| .{ p.near, p.far },
    };
    const grid = Grid.init(aspect, ortho, near, far);
    const bounds = try a.alloc(Aabb, grid.cells());
    defer a.free(bounds);
    froxels(grid, proj.inverse().?, bounds);
    var rng: Lcg = .{ .state = 42 };
    var spheres: [40]g3.Sphere = undefined;
    for (&spheres) |*s| {
        const world = Vec3.init(rng.range(-14, 14), rng.range(-1, 8), rng.range(-14, 14));
        s.* = .{ .center = view.transformPoint(world), .radius = rng.range(0.5, 6) };
    }
    const lamps = testLamps(spheres.len, &spheres, null);
    var run = try Run.init(a, grid, proj, bounds, &spheres, &lamps);
    defer run.deinit();
    const overflow = run.overflow;
    const cells = run.cells;
    const indices = run.indices;
    try testing.expectEqual(@as(u32, 0), overflow);
    const inv_proj = proj.inverse().?;
    var total: usize = 0;
    var non_empty: usize = 0;
    for (0..grid.cells()) |c| {
        const first = cells[c] >> 8;
        const count = cells[c] & 255;
        const listed = indices.items[first..][0..count];
        const k: u32 = @intCast(c / (grid.nx * grid.ny));
        const j: u32 = @intCast((c / grid.nx) % grid.ny);
        const i: u32 = @intCast(c % grid.nx);
        for (spheres, 0..) |s, light| {
            const in_list = std.mem.indexOfScalar(u32, listed, @intCast(light)) != null;
            // Never more than the box test says; an orthographic cell is its box, so there it is exactly that.
            if (in_list) try testing.expect(touches(bounds[c], s));
            if (ortho) try testing.expectEqual(touches(bounds[c], s), in_list);
            // Never less than the real cell: any lattice point of the frustum cell inside the sphere puts the light in it.
            var inside = false;
            for (0..5) |uu| for (0..5) |vv| for (0..5) |ww| {
                const p = froxelPoint(grid, inv_proj, i, j, k, @as(f32, @floatFromInt(uu)) / 4, @as(f32, @floatFromInt(vv)) / 4, @as(f32, @floatFromInt(ww)) / 4);
                if (p.sub(s.center).length() < s.radius * 0.999) inside = true;
            };
            if (inside) try testing.expect(in_list);
        }
        total += count;
        if (count != 0) non_empty += 1;
    }
    try testing.expectEqual(total, indices.items.len);
    // The test would pass trivially on an empty grid: the lights reach many cells, and not all of them.
    try testing.expect(non_empty > grid.cells() / 20 and non_empty < grid.cells());
}

test "cluster assignment matches the brute-force sphere-box test, orthographic and perspective" {
    try checkAssignment(true, 16.0 / 9.0);
    try checkAssignment(false, 16.0 / 9.0);
    try checkAssignment(false, 0.5);
    try checkAssignment(true, 1.0);
}

/// One lamp per sphere, at its centre with its radius as the range; `weights` (or 1) is the strength.
fn testLamps(comptime n: usize, spheres: *const [n]g3.Sphere, weights: ?*const [n]f32) [n]Lamp {
    var out: [n]Lamp = undefined;
    for (&out, spheres, 0..) |*l, sp, i| l.* = .{ .position = sp.center, .range = sp.radius, .weight = if (weights) |w| w[i] else 1 };
    return out;
}

/// `assignLights` on the scratch it asks for, kept for the checks.
const Run = struct {
    a: std.mem.Allocator,
    bounds: []const Aabb,
    counts: []u32,
    cells: []u32,
    scores: []f32,
    indices: std.ArrayList(u32),
    overflow: u32,

    fn init(a: std.mem.Allocator, grid: Grid, proj: Mat4, bounds: []const Aabb, spheres: []const g3.Sphere, lamps: []const Lamp) !Run {
        var r: Run = .{ .a = a, .bounds = bounds, .counts = try a.alloc(u32, grid.cells()), .cells = undefined, .scores = undefined, .indices = .empty, .overflow = 0 };
        errdefer a.free(r.counts);
        r.cells = try a.alloc(u32, grid.cells());
        errdefer a.free(r.cells);
        r.scores = try a.alloc(f32, grid.cells() * max_per_cluster);
        errdefer a.free(r.scores);
        errdefer r.indices.deinit(a);
        r.overflow = try assignLights(.{ .grid = grid, .proj = proj, .bounds = bounds, .spheres = spheres, .lamps = lamps, .counts = r.counts, .cells = r.cells, .indices = &r.indices, .scores = r.scores, .allocator = a });
        return r;
    }

    fn deinit(r: *Run) void {
        r.a.free(r.counts);
        r.a.free(r.cells);
        r.a.free(r.scores);
        r.indices.deinit(r.a);
    }

    fn listed(r: Run, c: usize) []const u32 {
        return r.indices.items[r.cells[c] >> 8 ..][0 .. r.cells[c] & 255];
    }
};

fn crowdGrid(a: std.mem.Allocator) !struct { grid: Grid, proj: Mat4, bounds: []Aabb } {
    const cam = testCamera(false, 1.0);
    const proj = cam.projectionMatrix();
    const grid = Grid.init(1.0, false, 0.3, 80);
    const bounds = try a.alloc(Aabb, grid.cells());
    froxels(grid, proj.inverse().?, bounds);
    return .{ .grid = grid, .proj = proj, .bounds = bounds };
}

/// The 48 lights of `weights` that rank highest (a higher weight first, a lower index on a tie), sorted by index.
fn topIndices(weights: *const [100]f32, out: *[max_per_cluster]u32) void {
    var order: [100]u32 = undefined;
    for (&order, 0..) |*o, i| o.* = @intCast(i);
    const Ctx = struct {
        w: *const [100]f32,
        fn before(c: @This(), x: u32, y: u32) bool {
            return c.w[x] > c.w[y] or (c.w[x] == c.w[y] and x < y);
        }
    };
    std.mem.sort(u32, &order, Ctx{ .w = weights }, Ctx.before);
    out.* = order[0..max_per_cluster].*;
    std.mem.sort(u32, out, {}, std.sort.asc(u32));
}

/// 100 lights piled on one point with these weights: every crowded cell must list exactly the 48 highest ranked.
fn expectPileKeeps(weights: *const [100]f32) !void {
    const a = testing.allocator;
    const g = try crowdGrid(a);
    defer a.free(g.bounds);
    var spheres: [100]g3.Sphere = undefined;
    for (&spheres) |*s| s.* = .{ .center = Vec3.init(0, 0, -10), .radius = 0.2 };
    const lamps = testLamps(100, &spheres, weights);
    var run = try Run.init(a, g.grid, g.proj, g.bounds, &spheres, &lamps);
    defer run.deinit();
    var want: [max_per_cluster]u32 = undefined;
    topIndices(weights, &want);
    var crowded: u32 = 0;
    for (0..g.grid.cells()) |c| {
        try testing.expect(run.listed(c).len <= max_per_cluster);
        if (run.listed(c).len != max_per_cluster) continue;
        crowded += 1;
        var kept: [max_per_cluster]u32 = run.listed(c)[0..max_per_cluster].*;
        std.mem.sort(u32, &kept, {}, std.sort.asc(u32));
        try testing.expectEqualSlices(u32, &want, &kept);
    }
    try testing.expect(crowded >= 1);
    try testing.expectEqual(crowded, run.overflow);
}

/// `weights` as submitted, reversed and shuffled by a fixed permutation.
fn expectPileKeepsInAnyOrder(weights: *const [100]f32) !void {
    try expectPileKeeps(weights);
    var other: [100]f32 = undefined;
    for (&other, 0..) |*w, i| w.* = weights[99 - i];
    try expectPileKeeps(&other);
    for (&other, 0..) |*w, i| w.* = weights[(i * 37 + 11) % 100];
    try expectPileKeeps(&other);
}

test "a crowded cluster keeps the strongest lights, whatever order they were submitted in" {
    var weights: [100]f32 = undefined;
    for (&weights, 0..) |*w, i| w.* = @floatFromInt(i + 1);
    try expectPileKeepsInAnyOrder(&weights);
}

test "lights of equal weight on a pile: the lowest indices stay, in any order of the weights" {
    // 40 strong lights among 60 of one weight: all the strong stay and the 8 lowest-numbered of the rest.
    var weights: [100]f32 = undefined;
    for (&weights, 0..) |*w, i| w.* = if ((i * 7) % 5 < 2) 2 else 1;
    try expectPileKeepsInAnyOrder(&weights);
    var all_equal: [100]f32 = @splat(3);
    try expectPileKeepsInAnyOrder(&all_equal);
    var want: [max_per_cluster]u32 = undefined;
    topIndices(&all_equal, &want);
    for (want, 0..) |w, i| try testing.expectEqual(@as(u32, @intCast(i)), w);
}

/// 80 lights of one weight along a line in view, each cell must keep the 48 nearest to it (by `importance`), in any order.
fn expectLineKeepsNearest(order: *const [80]u32) !void {
    const a = testing.allocator;
    const g = try crowdGrid(a);
    defer a.free(g.bounds);
    var spheres: [80]g3.Sphere = undefined;
    var lamps: [80]Lamp = undefined;
    for (order, &spheres, &lamps) |slot, *s, *l| {
        const x = -4 + 0.1 * @as(f32, @floatFromInt(slot));
        s.* = .{ .center = Vec3.init(x, 0.2 * @as(f32, @floatFromInt(slot % 7)), -10), .radius = 5 };
        l.* = .{ .position = s.center, .range = 5, .weight = 1 };
    }
    var run = try Run.init(a, g.grid, g.proj, g.bounds, &spheres, &lamps);
    defer run.deinit();
    var crowded: u32 = 0;
    for (0..g.grid.cells()) |c| {
        if (run.listed(c).len != max_per_cluster) continue;
        crowded += 1;
        // The reference: every light that touches the cell, ranked by importance with ties to the lower index.
        var cand: [80]u32 = undefined;
        var n: usize = 0;
        for (spheres, 0..) |s, i| if (touches(g.bounds[c], s)) {
            cand[n] = @intCast(i);
            n += 1;
        };
        const Ctx = struct {
            box: Aabb,
            lamps: []const Lamp,
            fn before(x: @This(), p: u32, q: u32) bool {
                const ip = importance(boxGap2(x.box, x.lamps[p].position), x.lamps[p]);
                const iq = importance(boxGap2(x.box, x.lamps[q].position), x.lamps[q]);
                return ip > iq or (ip == iq and p < q);
            }
        };
        std.mem.sort(u32, cand[0..n], Ctx{ .box = g.bounds[c], .lamps = &lamps }, Ctx.before);
        var want: [max_per_cluster]u32 = cand[0..max_per_cluster].*;
        std.mem.sort(u32, &want, {}, std.sort.asc(u32));
        var kept: [max_per_cluster]u32 = run.listed(c)[0..max_per_cluster].*;
        std.mem.sort(u32, &kept, {}, std.sort.asc(u32));
        try testing.expectEqualSlices(u32, &want, &kept);
    }
    try testing.expect(crowded >= 2);
}

test "lights of equal weight at different distances: a crowded cell keeps the nearest, in any order" {
    var order: [80]u32 = undefined;
    for (&order, 0..) |*o, i| o.* = @intCast(i);
    try expectLineKeepsNearest(&order);
    for (&order, 0..) |*o, i| o.* = @intCast(79 - i);
    try expectLineKeepsNearest(&order);
    for (&order, 0..) |*o, i| o.* = @intCast((i * 37 + 11) % 80);
    try expectLineKeepsNearest(&order);
}

test "the deprecated positional assign gives what assignLights gives" {
    const a = testing.allocator;
    const g = try crowdGrid(a);
    defer a.free(g.bounds);
    var spheres: [80]g3.Sphere = undefined;
    var lamps: [80]Lamp = undefined;
    for (&spheres, &lamps, 0..) |*s, *l, i| {
        s.* = .{ .center = Vec3.init(-4 + 0.1 * @as(f32, @floatFromInt(i)), 0, -10), .radius = 5 };
        l.* = .{ .position = s.center, .range = 5, .weight = 1 };
    }
    var run = try Run.init(a, g.grid, g.proj, g.bounds, &spheres, &lamps);
    defer run.deinit();
    const counts = try a.alloc(u32, g.grid.cells());
    defer a.free(counts);
    const cells = try a.alloc(u32, g.grid.cells());
    defer a.free(cells);
    const scores = try a.alloc(f32, g.grid.cells() * max_per_cluster);
    defer a.free(scores);
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(a);
    const overflow = try assign(g.grid, g.proj, g.bounds, &spheres, &lamps, counts, cells, &indices, scores, a);
    try testing.expectEqual(run.overflow, overflow);
    try testing.expectEqualSlices(u32, run.cells, cells);
    try testing.expectEqualSlices(u32, run.indices.items, indices.items);
}

test "a light matters more the nearer and the stronger it is, and not at all beyond its range" {
    const box: Aabb = .{ .min = Vec3.init(-1, -1, -1), .max = Vec3.init(1, 1, 1) };
    const near: Lamp = .{ .position = Vec3.init(0, 0, 0), .range = 8, .weight = 1 };
    const far: Lamp = .{ .position = Vec3.init(5, 0, 0), .range = 8, .weight = 1 };
    const strong: Lamp = .{ .position = Vec3.init(5, 0, 0), .range = 8, .weight = 10 };
    const out: Lamp = .{ .position = Vec3.init(9.5, 0, 0), .range = 8, .weight = 100 };
    try testing.expect(importance(boxGap2(box, near.position), near) > importance(boxGap2(box, far.position), far));
    try testing.expect(importance(boxGap2(box, strong.position), strong) > importance(boxGap2(box, far.position), far));
    try testing.expectEqual(@as(f32, 0), importance(boxGap2(box, out.position), out));
    // A NaN never ranks: it counts as nothing.
    const nan: Lamp = .{ .position = near.position, .range = 8, .weight = std.math.nan(f32) };
    try testing.expectEqual(@as(f32, 0), importance(0, nan));
}

fn fitFor(cam: g3.Camera, travel: Vec3, res: u32, out: []Cascade, count: u32) void {
    const near: f32, const far: f32 = switch (cam.projection) {
        .perspective => |p| .{ p.near, p.far },
        .ortho => |p| .{ p.near, p.far },
    };
    fitCascades(out, .{
        .view = cam.viewMatrix(),
        .inv_proj = cam.projectionMatrix().inverse().?,
        .ortho = cam.projection == .ortho,
        .near = near,
        .far = far,
        .max_depth = @min(far, 40),
        .lambda = 0.7,
        .count = count,
        .resolution = res,
        .travel = travel,
    });
}

test "a cascade centre sits on a whole texel and moves by whole texels with the camera" {
    const travel = Vec3.init(-0.4, -1, -0.3).normalize(Vec3.unit_y);
    for ([2]bool{ true, false }) |ortho| {
        var cam = testCamera(ortho, 16.0 / 9.0);
        var before: [4]Cascade = undefined;
        fitFor(cam, travel, 1024, &before, 3);
        // Slide the camera by exactly one texel of cascade 1 along the light's x axis (the view direction is unchanged, so
        // the volume only translates).
        const dx = before[1].basis.x.scale(before[1].texel);
        const eye = cam.position().?;
        cam.lookAt(eye.add(dx), Vec3.init(0, 0, 0).add(dx), Vec3.unit_y);
        var after: [4]Cascade = undefined;
        fitFor(cam, travel, 1024, &after, 3);
        for (0..3) |k| {
            const c = &before[k];
            const d = &after[k];
            // Same size and a centre on the texel grid before and after.
            try testing.expectApproxEqRel(c.half, d.half, 1e-5);
            const tx = c.cx / c.texel;
            const ty = c.cy / c.texel;
            try testing.expectApproxEqAbs(@round(tx), tx, 1e-2);
            try testing.expectApproxEqAbs(@round(ty), ty, 1e-2);
            // The centre moved by a whole number of texels along x, and the projected world point by the same amount.
            const moved = (d.cx - c.cx) / c.texel;
            try testing.expectApproxEqAbs(@round(moved), moved, 1e-2);
            if (k == 1) try testing.expectApproxEqAbs(@as(f32, 1), moved, 1e-2);
        }
    }
}

test "the cascades together cover the view volume down to max_depth" {
    const travel = Vec3.init(-0.4, -1, -0.3).normalize(Vec3.unit_y);
    for ([2]bool{ true, false }) |ortho| {
        const cam = testCamera(ortho, 16.0 / 9.0);
        var casc: [4]Cascade = undefined;
        fitFor(cam, travel, 512, &casc, 4);
        for (&casc) |*c| c.finalize();
        const inv_view = cam.viewMatrix().inverse().?;
        const inv_proj = cam.projectionMatrix().inverse().?;
        const near: f32, const far: f32 = switch (cam.projection) {
            .perspective => |p| .{ p.near, p.far },
            .ortho => |p| .{ p.near, p.far },
        };
        var prev = near;
        for (&casc) |*c| {
            const corners = sliceCorners(inv_view, inv_proj, near, far, prev, c.split);
            for (corners) |p| {
                const m = Mat4{ .m = c.matrix };
                const clip = m.mulVec4(g3.Vec4.fromVec3(p, 1));
                try testing.expect(@abs(clip.x) <= 1.0001 and @abs(clip.y) <= 1.0001);
                try testing.expect(clip.z >= -1e-3 and clip.z <= 1.001);
            }
            prev = c.split;
        }
        try testing.expectApproxEqAbs(@min(far, 40), casc[3].split, 1e-3);
    }
}

test "atlas tiles are inside the atlas and never overlap" {
    for ([_][5]u32{ .{ 3, 1024, 4, 2, 512 }, .{ 0, 0, 4, 2, 256 }, .{ 1, 256, 2, 1, 512 }, .{ 4, 2048, 4, 4, 1024 }, .{ 2, 1024, 0, 0, 512 } }) |cfg| {
        const l = AtlasLayout.init(cfg[0], cfg[1], cfg[2], cfg[3], cfg[4]);
        var rects: [max_cascades + max_shadow_spots + 6 * max_shadow_points]Rect = undefined;
        var n: usize = 0;
        for (0..l.cascades) |i| {
            rects[n] = l.cascadeRect(@intCast(i));
            n += 1;
        }
        for (0..l.tiles) |i| {
            rects[n] = l.lightRect(@intCast(i));
            n += 1;
        }
        for (rects[0..n], 0..) |r, i| {
            try testing.expect(r.x + r.w <= l.width and r.y + r.h <= l.height);
            for (rects[0..i]) |o| try testing.expect(r.x >= o.x + o.w or o.x >= r.x + r.w or r.y >= o.y + o.h or o.y >= r.y + r.h);
        }
    }
}

test "a point light's six faces together cover every direction" {
    var mats: [6]Mat4 = undefined;
    const pos = Vec3.init(1, 2, 3);
    _ = cubeShadow(pos, 10, 512, &mats);
    var rng: Lcg = .{ .state = 7 };
    for (0..200) |_| {
        const d = Vec3.init(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 1)).normalize(Vec3.unit_x);
        var hits: u32 = 0;
        for (mats) |m| {
            const c = m.mulVec4(g3.Vec4.fromVec3(pos.add(d.scale(5)), 1));
            if (c.w > 0 and @abs(c.x) <= c.w and @abs(c.y) <= c.w) hits += 1;
        }
        try testing.expect(hits >= 1);
    }
}

test "the atlas of the largest settings is fitted under the cap by lowering resolutions, and the layout stays valid" {
    for ([_]u32{ 8192, 4096, 2048 }) |cap| {
        const f = AtlasLayout.fit(4, 4096, 4, 4, 2048, cap);
        const l = f.layout;
        try testing.expect(f.clamped);
        try testing.expect(l.width <= cap and l.height <= cap);
        try testing.expect(l.sun_res >= 64 and l.light_res >= 64);
        var rects: [max_cascades + max_shadow_spots + 6 * max_shadow_points]Rect = undefined;
        var n: usize = 0;
        for (0..l.cascades) |i| {
            rects[n] = l.cascadeRect(@intCast(i));
            n += 1;
        }
        for (0..l.tiles) |i| {
            rects[n] = l.lightRect(@intCast(i));
            n += 1;
        }
        for (rects[0..n], 0..) |r, i| {
            try testing.expect(r.x + r.w <= l.width and r.y + r.h <= l.height);
            for (rects[0..i]) |o| try testing.expect(r.x >= o.x + o.w or o.x >= r.x + r.w or r.y >= o.y + o.h or o.y >= r.y + r.h);
        }
    }
    // Settings that fit are untouched; a mid setting that used to overflow 8192 is squared up and fits.
    const same = AtlasLayout.fit(2, 1024, 4, 2, 512, 8192);
    try testing.expect(!same.clamped and same.layout.sun_res == 1024 and same.layout.light_res == 512);
    const mid = AtlasLayout.fit(3, 2048, 4, 4, 1024, 8192);
    try testing.expect(mid.layout.width <= 8192 and mid.layout.height <= 8192);
    // Light tiles are packed squarer than a single column of cascades' width: 28 tiles of 512 under no sun are 6 columns.
    const lights_only = AtlasLayout.init(0, 1024, 4, 4, 512);
    try testing.expectEqual(@as(u32, 6), lights_only.columns);
    try testing.expectEqual(@as(u32, 3072), lights_only.width);
    try testing.expectEqual(@as(u32, 2560), lights_only.height);
}
