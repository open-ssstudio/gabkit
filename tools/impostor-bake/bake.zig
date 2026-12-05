//! The impostor baker's core (docs/impostors.md): renders a model from the game's camera pitch, in a number of directions and a few frames of each
//! clip, into one atlas of albedo and coverage and, optionally, a view-space normal map. It is a small CPU rasteriser over the posed
//! triangles, so it draws what the game's model draws, sword included, with the model's real materials: base colour factor and texture, vertex
//! colour, emissive, alpha masks, and the renderer's metal-rough response folded into the albedo. A model with emissive parts gets a separate
//! emission map, so the glow does not take the lighting (`Options.emission`). Supersampling gives anti-aliased coverage.
//! All cells share one size, the union of every frame's and direction's extent, so the card is as tight as the model allows.
//!
//! The bake is a pure function of its inputs: the same model and options give the same bytes.
const std = @import("std");
const gk_mesh = @import("gk_mesh");
const layout_mod = @import("gk_impostor_layout");

pub const Layout = layout_mod.Layout;

/// A decoded texture: RGBA8 in the sRGB encoding the file holds.
pub const Image = struct { width: u32, height: u32, rgba: []const u8 };

pub const Source = struct {
    mesh: gk_mesh.Mesh,
    /// The skinned model's sampled clips. Null bakes the mesh as it stands, one frame.
    vat: ?gk_mesh.Vat = null,
    /// Decoded images by the mesh's image index; null for one that could not be decoded.
    images: []const ?Image = &.{},
};

pub const ClipSpec = struct { name: []const u8, frames: u32 };

/// What the baker does with a model's emissive parts.
pub const Emission = enum {
    /// A separate emission map when the model has an emissive material, and none otherwise.
    auto,
    /// Always write the map (black when the model glows nowhere), so a build can rely on the file.
    always,
    /// The emission is added to the albedo, which then takes the lighting: the baker's behaviour before the emission map.
    fold,
};

pub const Options = struct {
    /// Names the output files: `<name>-color.png`, `<name>-normal.png`.
    name: []const u8 = "impostor",
    /// The camera's pitch down from the horizon, radians (the isometric camera of a horde game looks 35 degrees down).
    pitch: f32 = 35.0 * std.math.pi / 180.0,
    pixels_per_metre: f32 = 24,
    directions: u32 = 8,
    /// The model's size in the world as the game places it.
    scale: f32 = 1,
    /// The clips to capture, in order. Empty captures every clip of the VAT, or the static model.
    clips: []const ClipSpec = &.{},
    /// Frames a clip gets when `clips` is empty (at most the clip's own count).
    default_frames: u32 = 8,
    /// Samples a texel side.
    supersample: u32 = 4,
    /// The atlas is as wide as whole cells fit in this many texels.
    atlas_width: u32 = 1024,
    normals: bool = true,
    emission: Emission = .auto,
    /// A texel stays in the card where its coverage reaches this (0.5 is a plain cut). Lower keeps thin parts, swords and bones, at the
    /// price of fattening every edge by up to half a texel: coverage is scaled so the shader's alpha test at 0.5 cuts here.
    alpha_cut: f32 = 0.25,
};

pub const Baked = struct {
    arena: std.heap.ArenaAllocator,
    layout: Layout,
    /// RGBA8, `layout.width` x `layout.height`: gamma 2.2 albedo and the coverage that the alpha test cuts at 0.5 (`alpha_cut`).
    color: []u8,
    /// The view-space normals, or empty.
    normal: []u8,
    /// The emission as display-encoded (gamma 2.2) rgb, alpha 255 where the model is, or empty when the set has no emission map.
    emission: []u8,
    /// The true coverage of every texel of `color`, for sprite frames that blend: one byte a texel.
    coverage: []u8,

    pub fn deinit(b: *Baked) void {
        b.arena.deinit();
    }

    /// Bytes of the textures.
    pub fn bytes(b: Baked) usize {
        return b.color.len + b.normal.len + b.emission.len;
    }
};

pub const Error = error{ NoClip, NoGeometry, TooManyClips, BadOptions } || std.mem.Allocator.Error;

const Tri = [3]u32;

const Mat = struct {
    /// Linear factor times the metal-rough fold.
    factor: [3]f32,
    alpha: f32,
    emissive: [3]f32,
    image: ?u32,
    emissive_image: ?u32,
    wrap: [2]u8,
    mask: bool,
    cutoff: f32,
};

const Model = struct {
    vertex_count: u32,
    uv: [][2]f32,
    vcol: [][3]f32,
    tris: []Tri,
    tri_mat: []u16,
    mats: []Mat,
    /// The posed vertices when nothing animates.
    static_pos: [][3]f32,
    static_nrm: [][3]f32,
};

/// The colour a surface shows under a unit of diffuse light, so one baked colour stands for the renderer's metal and rough material: the diffuse
/// part plus the metal's ambient reflection, which is the PBR shader's `envBrdf` at a typical view angle (`pbr.frag`). A material-less primitive
/// is the renderer's default, fully metal and rough, which is why such a model is darker in 3D than its vertex colours.
fn metalFold(metallic: f32, roughness: f32) f32 {
    const nv: f32 = 0.7;
    const r = [4]f32{ -roughness + 1.0, -0.0275 * roughness + 0.0425, -0.572 * roughness + 1.04, 0.022 * roughness - 0.04 };
    const a004 = @min(r[0] * r[0], @exp2(-9.28 * nv)) * r[0] + r[1];
    const ab_x = -1.04 * a004 + r[2];
    return 1 - metallic + metallic * ab_x;
}

fn srgbToLinear(v: u8) f32 {
    const c = @as(f32, @floatFromInt(v)) / 255.0;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

/// Whether any material glows: a non-zero emissive colour or an emissive texture.
fn hasEmission(model: *const Model) bool {
    for (model.mats) |m| {
        if (m.emissive_image != null or m.emissive[0] > 0 or m.emissive[1] > 0 or m.emissive[2] > 0) return true;
    }
    return false;
}

/// The 4x4 of a node's local transform, column-major.
fn nodeMatrix(n: gk_mesh.Node) [16]f32 {
    const q = n.rotation;
    const x2 = q[0] + q[0];
    const y2 = q[1] + q[1];
    const z2 = q[2] + q[2];
    const xx = q[0] * x2;
    const xy = q[0] * y2;
    const xz = q[0] * z2;
    const yy = q[1] * y2;
    const yz = q[1] * z2;
    const zz = q[2] * z2;
    const wx = q[3] * x2;
    const wy = q[3] * y2;
    const wz = q[3] * z2;
    const s = n.scale;
    return .{
        (1 - (yy + zz)) * s[0], (xy + wz) * s[0],       (xz - wy) * s[0],       0,
        (xy - wz) * s[1],       (1 - (xx + zz)) * s[1], (yz + wx) * s[1],       0,
        (xz + wy) * s[2],       (yz - wx) * s[2],       (1 - (xx + yy)) * s[2], 0,
        n.translation[0],       n.translation[1],       n.translation[2],       1,
    };
}

fn mul(a: [16]f32, b: [16]f32) [16]f32 {
    var o: [16]f32 = undefined;
    for (0..4) |c| for (0..4) |r| {
        var sum: f32 = 0;
        for (0..4) |k| sum += a[k * 4 + r] * b[c * 4 + k];
        o[c * 4 + r] = sum;
    };
    return o;
}

fn rd(f: []const u8, off: usize) f32 {
    return @bitCast(std.mem.readInt(u32, f[off..][0..4], .little));
}

fn snorm(f: []const u8, off: usize) f32 {
    return @max(@as(f32, @floatFromInt(std.mem.readInt(i16, f[off..][0..2], .little))) / 32767.0, -1.0);
}

const PrimUse = struct { prim: u32, vertex_base: u32, world: ?[16]f32 };

fn buildModel(a: std.mem.Allocator, src: Source) Error!Model {
    const mesh = src.mesh;
    var uses: std.ArrayList(PrimUse) = .empty;
    defer uses.deinit(a);
    var total: u32 = 0;
    if (src.vat) |vat| {
        var i: u32 = 0;
        while (i < vat.prim_count) : (i += 1) {
            const vp = vat.prim(i);
            try uses.append(a, .{ .prim = vp.mesh_primitive, .vertex_base = vp.vertex_base, .world = null });
            total = @max(total, vp.vertex_base + vp.vertex_count);
        }
    } else {
        const worlds = try a.alloc([16]f32, mesh.node_count);
        defer a.free(worlds);
        var n: u32 = 0;
        while (n < mesh.node_count) : (n += 1) {
            const node = mesh.node(n);
            const local = nodeMatrix(node);
            worlds[n] = if (node.parent) |p| mul(worlds[p], local) else local;
            const mi = node.mesh orelse continue;
            if (node.skin != null) continue;
            const info = mesh.mesh(mi);
            var k: u32 = 0;
            while (k < info.primitive_count) : (k += 1) {
                const pi = info.first_primitive + k;
                try uses.append(a, .{ .prim = pi, .vertex_base = total, .world = worlds[n] });
                total += mesh.primitive(pi).vertex_count;
            }
        }
    }
    if (total == 0 or uses.items.len == 0) return error.NoGeometry;

    // Materials: the mesh's, then the renderer's default (metal 1, rough 1, white) last for a primitive without one.
    const mats = try a.alloc(Mat, mesh.material_count + 1);
    errdefer a.free(mats);
    var mi: u32 = 0;
    while (mi < mesh.material_count) : (mi += 1) {
        const m = mesh.material(mi);
        const fold = metalFold(m.metallic, m.roughness);
        const base = m.texture(.base_color);
        const emis = m.texture(.emissive);
        mats[mi] = .{
            .factor = .{ m.base_color[0] * fold, m.base_color[1] * fold, m.base_color[2] * fold },
            .alpha = m.base_color[3],
            .emissive = m.emissive,
            .image = base.image,
            .emissive_image = emis.image,
            .wrap = .{ @intFromEnum(base.wrap_s), @intFromEnum(base.wrap_t) },
            .mask = m.alpha_mode != .@"opaque",
            .cutoff = if (m.alpha_mode == .mask) m.alpha_cutoff else 0.5,
        };
    }
    const fold = metalFold(1, 1);
    mats[mesh.material_count] = .{ .factor = .{ fold, fold, fold }, .alpha = 1, .emissive = .{ 0, 0, 0 }, .image = null, .emissive_image = null, .wrap = .{ 0, 0 }, .mask = false, .cutoff = 0.5 };

    const uv = try a.alloc([2]f32, total);
    errdefer a.free(uv);
    const vcol = try a.alloc([3]f32, total);
    errdefer a.free(vcol);
    const spos = try a.alloc([3]f32, total);
    errdefer a.free(spos);
    const snrm = try a.alloc([3]f32, total);
    errdefer a.free(snrm);
    var tris: std.ArrayList(Tri) = .empty;
    errdefer tris.deinit(a);
    var tri_mat: std.ArrayList(u16) = .empty;
    errdefer tri_mat.deinit(a);
    for (uses.items) |u| {
        const mp = mesh.primitive(u.prim);
        const vb = mesh.vertexBytes(u.prim);
        for (0..mp.vertex_count) |v| {
            const at = v * gk_mesh.format.vertex_stride;
            const g = u.vertex_base + v;
            uv[g] = .{ rd(vb, at + gk_mesh.format.vertex_uv_offset), rd(vb, at + gk_mesh.format.vertex_uv_offset + 4) };
            for (0..3) |k| vcol[g][k] = @as(f32, @floatFromInt(vb[at + gk_mesh.format.vertex_color_offset + k])) / 255.0;
            const p = [3]f32{ rd(vb, at), rd(vb, at + 4), rd(vb, at + 8) };
            const nrm = [3]f32{ snorm(vb, at + gk_mesh.format.vertex_normal_offset), snorm(vb, at + gk_mesh.format.vertex_normal_offset + 2), snorm(vb, at + gk_mesh.format.vertex_normal_offset + 4) };
            if (u.world) |w| {
                for (0..3) |k| spos[g][k] = w[0 * 4 + k] * p[0] + w[1 * 4 + k] * p[1] + w[2 * 4 + k] * p[2] + w[12 + k];
                var nn: [3]f32 = undefined;
                for (0..3) |k| nn[k] = w[0 * 4 + k] * nrm[0] + w[1 * 4 + k] * nrm[1] + w[2 * 4 + k] * nrm[2];
                const len = @max(@sqrt(nn[0] * nn[0] + nn[1] * nn[1] + nn[2] * nn[2]), 1e-6);
                for (0..3) |k| snrm[g][k] = nn[k] / len;
            } else {
                spos[g] = p;
                snrm[g] = nrm;
            }
        }
        const ib = mesh.indexBytes(u.prim);
        const mat: u16 = @intCast(mp.material orelse mesh.material_count);
        var n: usize = 0;
        while (n + 3 <= mp.index_count) : (n += 3) {
            var t: Tri = undefined;
            for (0..3) |k| {
                const idx: u32 = if (mp.index32()) std.mem.readInt(u32, ib[(n + k) * 4 ..][0..4], .little) else std.mem.readInt(u16, ib[(n + k) * 2 ..][0..2], .little);
                t[k] = u.vertex_base + idx;
            }
            try tris.append(a, t);
            try tri_mat.append(a, mat);
        }
    }
    if (tris.items.len == 0) return error.NoGeometry;
    return .{ .vertex_count = total, .uv = uv, .vcol = vcol, .tris = try tris.toOwnedSlice(a), .tri_mat = try tri_mat.toOwnedSlice(a), .mats = mats, .static_pos = spos, .static_nrm = snrm };
}

fn freeModel(a: std.mem.Allocator, m: Model) void {
    a.free(m.uv);
    a.free(m.vcol);
    a.free(m.tris);
    a.free(m.tri_mat);
    a.free(m.mats);
    a.free(m.static_pos);
    a.free(m.static_nrm);
}

/// The vertices of `frame`: sampled from the VAT, or the model as it stands.
fn pose(model: *const Model, vat: ?gk_mesh.Vat, frame: u32, p: [][3]f32, n: [][3]f32) void {
    if (vat) |v| {
        for (p, n, 0..) |*pp, *nn, i| {
            const d = v.decode(frame, @intCast(i));
            pp.* = d.position;
            nn.* = d.normal;
        }
    } else {
        @memcpy(p, model.static_pos);
        @memcpy(n, model.static_nrm);
    }
}

/// The VAT frame of captured frame `i` of `n` in clip `c`.
fn vatFrame(c: gk_mesh.vat.Clip, i: u32, n: u32) u32 {
    const fc = c.frame_count;
    const k: u32 = if (c.loop) i * fc / n else if (n > 1) @intFromFloat(@round(@as(f32, @floatFromInt(i)) * @as(f32, @floatFromInt(fc - 1)) / @as(f32, @floatFromInt(n - 1)))) else 0;
    return c.start_frame + @min(k, fc - 1);
}

const Camera = struct {
    s: f32,
    c: f32,

    /// The model point `p` turned by yaw `yaw` (the model's +z goes to (sin, 0, cos)), as screen x (right), screen y (up) and depth (smaller is nearer).
    fn project(cam: Camera, p: [3]f32, sy: f32, cy: f32, scale: f32) [3]f32 {
        const x = (p[0] * cy + p[2] * sy) * scale;
        const y = p[1] * scale;
        const z = (-p[0] * sy + p[2] * cy) * scale;
        return .{ x, y * cam.c - z * cam.s, -y * cam.s - z * cam.c };
    }

    /// The normal in view space: x right, y up, z towards the camera.
    fn normal(cam: Camera, n: [3]f32, sy: f32, cy: f32) [3]f32 {
        const x = n[0] * cy + n[2] * sy;
        const z = -n[0] * sy + n[2] * cy;
        return .{ x, n[1] * cam.c - z * cam.s, n[1] * cam.s + z * cam.c };
    }
};

fn wrapCoord(i: i64, n: u32, mode: u8) usize {
    const nn: i64 = n;
    return @intCast(switch (mode) {
        1 => std.math.clamp(i, 0, nn - 1),
        2 => blk: {
            const m = @mod(i, nn * 2);
            break :blk if (m < nn) m else nn * 2 - 1 - m;
        },
        else => @mod(i, nn),
    });
}

/// Bilinear fetch of an sRGB image as linear colour and alpha.
fn sample(img: Image, uv: [2]f32, wrap: [2]u8) [4]f32 {
    const fx = uv[0] * @as(f32, @floatFromInt(img.width)) - 0.5;
    const fy = uv[1] * @as(f32, @floatFromInt(img.height)) - 0.5;
    const x0: i64 = @intFromFloat(@floor(fx));
    const y0: i64 = @intFromFloat(@floor(fy));
    const tx = fx - @floor(fx);
    const ty = fy - @floor(fy);
    var out = [4]f32{ 0, 0, 0, 0 };
    inline for (.{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |d| {
        const w = (if (d[0] == 1) tx else 1 - tx) * (if (d[1] == 1) ty else 1 - ty);
        const x = wrapCoord(x0 + d[0], img.width, wrap[0]);
        const y = wrapCoord(y0 + d[1], img.height, wrap[1]);
        const px = img.rgba[(y * img.width + x) * 4 ..][0..4];
        out[0] += w * srgbToLinear(px[0]);
        out[1] += w * srgbToLinear(px[1]);
        out[2] += w * srgbToLinear(px[2]);
        out[3] += w * @as(f32, @floatFromInt(px[3])) / 255.0;
    }
    return out;
}

const Scratch = struct {
    zbuf: []f32,
    cbuf: [][3]f32,
    /// Emission samples, empty when the emission folds into `cbuf`.
    ebuf: [][3]f32,
    nbuf: [][3]f32,
    pos: [][3]f32,
    nrm: [][3]f32,
    cell_rgba: [][4]u8,
    cell_n: [][4]u8,
    cell_e: [][4]u8,
    work_c: [][4]u8,
    work_n: [][4]u8,
    work_e: [][4]u8,
};

const Ctx = struct { model: *const Model, images: []const ?Image, w: usize, h: usize };

/// Fills the samples a triangle covers; nearer samples win (no culling: the depth test hides the back faces).
fn rasterize(ctx: Ctx, ti: usize, s: Scratch) void {
    const t = ctx.model.tris[ti];
    const mat = ctx.model.mats[ctx.model.tri_mat[ti]];
    const p0 = s.pos[t[0]];
    const p1 = s.pos[t[1]];
    const p2 = s.pos[t[2]];
    const w = ctx.w;
    const h = ctx.h;
    const area = (p1[0] - p0[0]) * (p2[1] - p0[1]) - (p2[0] - p0[0]) * (p1[1] - p0[1]);
    if (@abs(area) < 1e-9) return;
    const inv = 1.0 / area;
    const x0: usize = @intFromFloat(std.math.clamp(@floor(@min(p0[0], @min(p1[0], p2[0]))), 0, @as(f32, @floatFromInt(w - 1))));
    const x1: usize = @intFromFloat(std.math.clamp(@ceil(@max(p0[0], @max(p1[0], p2[0]))), 0, @as(f32, @floatFromInt(w - 1))));
    const y0: usize = @intFromFloat(std.math.clamp(@floor(@min(p0[1], @min(p1[1], p2[1]))), 0, @as(f32, @floatFromInt(h - 1))));
    const y1: usize = @intFromFloat(std.math.clamp(@ceil(@max(p0[1], @max(p1[1], p2[1]))), 0, @as(f32, @floatFromInt(h - 1))));
    const image: ?Image = if (mat.image) |i| (if (i < ctx.images.len) ctx.images[i] else null) else null;
    const emissive_image: ?Image = if (mat.emissive_image) |i| (if (i < ctx.images.len) ctx.images[i] else null) else null;
    const uv0 = ctx.model.uv[t[0]];
    const uv1 = ctx.model.uv[t[1]];
    const uv2 = ctx.model.uv[t[2]];
    var y = y0;
    while (y <= y1) : (y += 1) {
        var x = x0;
        while (x <= x1) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const w1 = ((px - p0[0]) * (p2[1] - p0[1]) - (p2[0] - p0[0]) * (py - p0[1])) * inv;
            const w2 = ((p1[0] - p0[0]) * (py - p0[1]) - (px - p0[0]) * (p1[1] - p0[1])) * inv;
            const w0 = 1 - w1 - w2;
            if (w0 < 0 or w1 < 0 or w2 < 0) continue;
            const z = w0 * p0[2] + w1 * p1[2] + w2 * p2[2];
            const at = y * w + x;
            if (z >= s.zbuf[at]) continue;
            const uv = [2]f32{ w0 * uv0[0] + w1 * uv1[0] + w2 * uv2[0], w0 * uv0[1] + w1 * uv1[1] + w2 * uv2[1] };
            var tex = [4]f32{ 1, 1, 1, 1 };
            if (image) |img| tex = sample(img, uv, mat.wrap);
            if (mat.mask and tex[3] * mat.alpha < mat.cutoff) continue;
            s.zbuf[at] = z;
            var vc: [3]f32 = undefined;
            for (0..3) |k| vc[k] = w0 * ctx.model.vcol[t[0]][k] + w1 * ctx.model.vcol[t[1]][k] + w2 * ctx.model.vcol[t[2]][k];
            var em = mat.emissive;
            if (emissive_image) |img| {
                const e = sample(img, uv, mat.wrap);
                for (0..3) |k| em[k] *= e[k];
            }
            const split = s.ebuf.len != 0;
            for (0..3) |k| {
                s.cbuf[at][k] = tex[k] * mat.factor[k] * vc[k] + if (split) 0 else em[k];
                if (split) s.ebuf[at][k] = em[k];
                s.nbuf[at][k] = w0 * s.nrm[t[0]][k] + w1 * s.nrm[t[1]][k] + w2 * s.nrm[t[2]][k];
            }
        }
    }
}

/// Box-filters `ss` x `ss` samples into a texel: coverage is the share of covered samples, colour and normal their average.
fn resolve(s: Scratch, cw: usize, ch: usize, ss: usize) void {
    for (0..ch) |y| for (0..cw) |x| {
        var cover: f32 = 0;
        var c = [3]f32{ 0, 0, 0 };
        var n = [3]f32{ 0, 0, 0 };
        var e = [3]f32{ 0, 0, 0 };
        for (0..ss) |j| for (0..ss) |i| {
            const at = (y * ss + j) * cw * ss + x * ss + i;
            if (std.math.isInf(s.zbuf[at])) continue;
            cover += 1;
            for (0..3) |k| {
                c[k] += s.cbuf[at][k];
                n[k] += s.nbuf[at][k];
                if (s.ebuf.len != 0) e[k] += s.ebuf[at][k];
            }
        };
        const o = y * cw + x;
        if (cover == 0) {
            s.cell_rgba[o] = .{ 0, 0, 0, 0 };
            s.cell_n[o] = .{ 128, 128, 255, 0 };
            if (s.ebuf.len != 0) s.cell_e[o] = .{ 0, 0, 0, 0 };
            continue;
        }
        const len = @max(@sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]), 1e-6);
        for (0..3) |k| {
            const lin = std.math.clamp(c[k] / cover, 0, 1);
            s.cell_rgba[o][k] = @intFromFloat(@round(std.math.pow(f32, lin, 1.0 / 2.2) * 255));
            s.cell_n[o][k] = @intFromFloat(@round((n[k] / len * 0.5 + 0.5) * 255));
            if (s.ebuf.len != 0) s.cell_e[o][k] = @intFromFloat(@round(std.math.pow(f32, std.math.clamp(e[k] / cover, 0, 1), 1.0 / 2.2) * 255));
        }
        if (s.ebuf.len != 0) s.cell_e[o][3] = 255;
        s.cell_rgba[o][3] = @intFromFloat(@round(cover / @as(f32, @floatFromInt(ss * ss)) * 255));
        s.cell_n[o][3] = 255;
    };
}

/// Spreads the colour and normal of covered texels one texel into the empty ones around them, so a linear fetch at an edge reads no black.
fn dilate(s: Scratch, w: usize, h: usize) void {
    @memcpy(s.work_c[0 .. w * h], s.cell_rgba);
    @memcpy(s.work_n[0 .. w * h], s.cell_n);
    const split = s.ebuf.len != 0;
    if (split) @memcpy(s.work_e[0 .. w * h], s.cell_e);
    for (0..h) |y| for (0..w) |x| {
        const o = y * w + x;
        if (s.work_c[o][3] != 0) continue;
        var best: ?usize = null;
        var dy: i32 = -1;
        while (dy <= 1) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                const nx = @as(i32, @intCast(x)) + dx;
                const ny = @as(i32, @intCast(y)) + dy;
                if (nx < 0 or ny < 0 or nx >= w or ny >= h) continue;
                const q = @as(usize, @intCast(ny)) * w + @as(usize, @intCast(nx));
                if (s.work_c[q][3] != 0 and (best == null or s.work_c[q][3] > s.work_c[best.?][3])) best = q;
            }
        }
        if (best) |q| {
            s.cell_rgba[o][0..3].* = s.work_c[q][0..3].*;
            s.cell_n[o][0..3].* = s.work_n[q][0..3].*;
            if (split) s.cell_e[o][0..3].* = s.work_e[q][0..3].*;
        }
    };
}

pub fn bake(gpa: std.mem.Allocator, src: Source, opt: Options) Error!Baked {
    // Sizes stay far below what a texture or the u32 products below can hold.
    if (opt.directions == 0 or opt.directions > 256 or opt.supersample == 0 or opt.supersample > 16 or opt.default_frames == 0 or opt.default_frames > 1024 or opt.atlas_width == 0 or opt.atlas_width > 16384) return error.BadOptions;
    if (!std.math.isFinite(opt.pixels_per_metre) or opt.pixels_per_metre <= 0 or opt.pixels_per_metre > 1024) return error.BadOptions;
    if (!std.math.isFinite(opt.scale) or opt.scale <= 0 or !std.math.isFinite(opt.pitch) or opt.pitch < 0 or opt.pitch >= std.math.pi / 2.0) return error.BadOptions;
    if (!std.math.isFinite(opt.alpha_cut) or opt.alpha_cut <= 0 or opt.alpha_cut > 0.5) return error.BadOptions;
    var baked: Baked = .{ .arena = std.heap.ArenaAllocator.init(gpa), .layout = undefined, .color = &.{}, .normal = &.{}, .emission = &.{}, .coverage = &.{} };
    errdefer baked.arena.deinit();
    const arena = baked.arena.allocator();

    const model = try buildModel(gpa, src);
    defer freeModel(gpa, model);
    const nv = model.vertex_count;
    const split_emission = switch (opt.emission) {
        .auto => hasEmission(&model),
        .always => true,
        .fold => false,
    };
    const cam: Camera = .{ .s = @sin(opt.pitch), .c = @cos(opt.pitch) };
    const ppm = opt.pixels_per_metre;
    const ss = opt.supersample;

    // The captured clips: each with the VAT clip it samples (none for a static model).
    const Cap = struct { name: []const u8, frames: u32, vat: ?gk_mesh.vat.Clip };
    var caps: std.ArrayList(Cap) = .empty;
    defer caps.deinit(gpa);
    if (src.vat) |vat| {
        if (opt.clips.len == 0) {
            var ci: u32 = 0;
            while (ci < vat.clip_count) : (ci += 1) {
                const c = vat.clip(ci);
                try caps.append(gpa, .{ .name = c.name, .frames = @min(opt.default_frames, c.frame_count), .vat = c });
            }
        } else for (opt.clips) |spec| {
            const ci = vat.findClip(spec.name) orelse return error.NoClip;
            const c = vat.clip(ci);
            try caps.append(gpa, .{ .name = c.name, .frames = @max(1, @min(spec.frames, c.frame_count)), .vat = c });
        }
    } else {
        try caps.append(gpa, .{ .name = "static", .frames = 1, .vat = null });
    }
    if (caps.items.len == 0 or caps.items.len > layout_mod.max_clips) return error.TooManyClips;

    const clips = try arena.alloc(layout_mod.Clip, caps.items.len);
    var total_frames: u32 = 0;
    for (caps.items, clips) |c, *out| {
        const fps: f32 = if (c.vat) |v| @as(f32, @floatFromInt(c.frames)) / (@as(f32, @floatFromInt(v.frame_count)) / v.fps) else 1;
        out.* = .{ .name = try arena.dupe(u8, c.name), .first_frame = total_frames, .frames = c.frames, .fps = fps, .loop = if (c.vat) |v| v.loop else true };
        total_frames += c.frames;
    }

    const pos = try gpa.alloc([3]f32, nv);
    defer gpa.free(pos);
    const nrm = try gpa.alloc([3]f32, nv);
    defer gpa.free(nrm);
    const posed_p = try gpa.alloc([3]f32, nv);
    defer gpa.free(posed_p);
    const posed_n = try gpa.alloc([3]f32, nv);
    defer gpa.free(posed_n);

    // The cell: the union of every frame's and direction's extent, in metres on the screen.
    var min_x: f32 = 0;
    var max_x: f32 = 0;
    var min_y: f32 = 0;
    var max_y: f32 = 0;
    var max_height: f32 = 0;
    for (caps.items) |c| for (0..c.frames) |fi| {
        const frame: u32 = if (c.vat) |v| vatFrame(v, @intCast(fi), c.frames) else 0;
        pose(&model, src.vat, frame, posed_p, posed_n);
        for (0..opt.directions) |k| {
            const yaw = @as(f32, @floatFromInt(k)) * std.math.tau / @as(f32, @floatFromInt(opt.directions));
            for (posed_p) |p| {
                const q = cam.project(p, @sin(yaw), @cos(yaw), opt.scale);
                min_x = @min(min_x, q[0]);
                max_x = @max(max_x, q[0]);
                min_y = @min(min_y, q[1]);
                max_y = @max(max_y, q[1]);
                max_height = @max(max_height, p[1] * opt.scale);
            }
        }
    };
    const half: u32 = @intFromFloat(@ceil(@max(-min_x, max_x) * ppm) + 1);
    const top: u32 = @intFromFloat(@ceil(max_y * ppm) + 1);
    const bottom: u32 = @intFromFloat(@ceil(-min_y * ppm) + 1);
    const cw = half * 2;
    const ch = top + bottom;
    if (cw > 16384 or ch > 16384) return error.BadOptions;
    if (@as(u64, total_frames) * opt.directions > (1 << 20)) return error.BadOptions;
    const cells = total_frames * opt.directions;
    const columns = @max(opt.atlas_width / cw, 1);
    const rows = (cells + columns - 1) / columns;
    const width = columns * cw;
    // A texture the GPU cannot hold is an error here, not at load.
    if (@as(u64, rows) * ch > 16384 or @as(u64, width) * rows * ch * 4 > (1 << 31)) return error.BadOptions;
    const height = rows * ch;
    const color = try arena.alloc(u8, @as(usize, width) * height * 4);
    const normal = if (opt.normals) try arena.alloc(u8, color.len) else try arena.alloc(u8, 0);
    const emission = if (split_emission) try arena.alloc(u8, color.len) else try arena.alloc(u8, 0);
    const coverage = try arena.alloc(u8, @as(usize, width) * height);
    @memset(color, 0);
    @memset(coverage, 0);
    for (0..normal.len / 4) |i| normal[i * 4 ..][0..4].* = .{ 128, 128, 255, 0 };
    @memset(emission, 0);

    const sw = cw * ss;
    const sh = ch * ss;
    const scratch: Scratch = .{
        .zbuf = try gpa.alloc(f32, sw * sh),
        .cbuf = try gpa.alloc([3]f32, sw * sh),
        .ebuf = try gpa.alloc([3]f32, if (split_emission) sw * sh else 0),
        .nbuf = try gpa.alloc([3]f32, sw * sh),
        .pos = pos,
        .nrm = nrm,
        .cell_rgba = try gpa.alloc([4]u8, cw * ch),
        .cell_n = try gpa.alloc([4]u8, cw * ch),
        .cell_e = try gpa.alloc([4]u8, if (split_emission) cw * ch else 0),
        .work_c = try gpa.alloc([4]u8, cw * ch),
        .work_n = try gpa.alloc([4]u8, cw * ch),
        .work_e = try gpa.alloc([4]u8, if (split_emission) cw * ch else 0),
    };
    defer {
        gpa.free(scratch.zbuf);
        gpa.free(scratch.cbuf);
        gpa.free(scratch.ebuf);
        gpa.free(scratch.nbuf);
        gpa.free(scratch.cell_rgba);
        gpa.free(scratch.cell_n);
        gpa.free(scratch.cell_e);
        gpa.free(scratch.work_c);
        gpa.free(scratch.work_n);
        gpa.free(scratch.work_e);
    }
    const ctx: Ctx = .{ .model = &model, .images = src.images, .w = sw, .h = sh };
    const cut_scale = 0.5 / opt.alpha_cut;
    const ssf: f32 = @floatFromInt(ss);

    var first: u32 = 0;
    for (caps.items) |c| {
        for (0..c.frames) |fi| {
            const frame: u32 = if (c.vat) |v| vatFrame(v, @intCast(fi), c.frames) else 0;
            pose(&model, src.vat, frame, posed_p, posed_n);
            for (0..opt.directions) |k| {
                const yaw = @as(f32, @floatFromInt(k)) * std.math.tau / @as(f32, @floatFromInt(opt.directions));
                const sy = @sin(yaw);
                const cy = @cos(yaw);
                for (0..nv) |v| {
                    const q = cam.project(posed_p[v], sy, cy, opt.scale);
                    // Screen samples of the supersampled cell; z is the depth.
                    pos[v] = .{ (@as(f32, @floatFromInt(half)) + q[0] * ppm) * ssf, (@as(f32, @floatFromInt(top)) - q[1] * ppm) * ssf, q[2] };
                    nrm[v] = cam.normal(posed_n[v], sy, cy);
                }
                @memset(scratch.zbuf, std.math.inf(f32));
                for (0..model.tris.len) |ti| rasterize(ctx, ti, scratch);
                resolve(scratch, cw, ch, ss);
                dilate(scratch, cw, ch);
                const idx = (first + @as(u32, @intCast(fi))) * opt.directions + @as(u32, @intCast(k));
                const ox = (idx % columns) * cw;
                const oy = (idx / columns) * ch;
                for (0..ch) |y| for (0..cw) |x| {
                    const at = ((oy + y) * width + ox + x) * 4;
                    const texel = scratch.cell_rgba[y * cw + x];
                    coverage[(oy + y) * width + ox + x] = texel[3];
                    color[at..][0..4].* = texel;
                    color[at + 3] = @intFromFloat(@min(255.0, @round(@as(f32, @floatFromInt(texel[3])) * cut_scale)));
                    if (opt.normals) normal[at..][0..4].* = scratch.cell_n[y * cw + x];
                    if (split_emission) emission[at..][0..4].* = scratch.cell_e[y * cw + x];
                };
            }
        }
        first += c.frames;
    }

    const inv_ppm = 1.0 / ppm;
    const textures = try arena.alloc(layout_mod.Texture, 1 + @as(usize, @intFromBool(opt.normals)) + @intFromBool(split_emission));
    textures[0] = .{ .kind = .color, .file = try std.fmt.allocPrint(arena, "{s}-color.png", .{opt.name}) };
    var next: usize = 1;
    if (opt.normals) {
        textures[next] = .{ .kind = .normal, .file = try std.fmt.allocPrint(arena, "{s}-normal.png", .{opt.name}) };
        next += 1;
    }
    if (split_emission) textures[next] = .{ .kind = .emission, .file = try std.fmt.allocPrint(arena, "{s}-emission.png", .{opt.name}) };
    baked.color = color;
    baked.normal = normal;
    baked.emission = emission;
    baked.coverage = coverage;
    baked.layout = .{
        .directions = opt.directions,
        .width = width,
        .height = height,
        .columns = columns,
        .cell = .{ cw, ch },
        .half_width = @as(f32, @floatFromInt(half)) * inv_ppm,
        .bottom = -@as(f32, @floatFromInt(bottom)) * inv_ppm / cam.c,
        .top = @as(f32, @floatFromInt(top)) * inv_ppm / cam.c,
        .light_height = max_height * 0.5,
        .pixels_per_metre = ppm,
        .pitch = opt.pitch,
        .textures = textures,
        .clips = clips,
    };
    return baked;
}
