//! The billboard baker (GKIT-107, docs/3d.md "Billboard crowds"): renders an animated VAT model from the game's camera pitch, in a number
//! of facings and a few frames of each clip, into one atlas of albedo and coverage plus a view-space normal map. It is a small CPU
//! rasteriser over the baked VAT frames and the mesh's triangles (so it draws exactly what a crowd unit draws, sword included), with
//! `supersample` x `supersample` samples a texel for the anti-aliased coverage that the alpha test cuts at 0.5. All frames and facings share one
//! cell, sized to the union of their extents, so the quad is as tight as the model allows. Output goes straight to
//! `gk_env3d.BillboardAtlas`; `writePng` saves it for a look.
const std = @import("std");
const gk_mesh = @import("gk_mesh");
const env3d = @import("gk_env3d");

pub const ClipSpec = struct { name: []const u8, frames: u32 };

pub const Options = struct {
    /// The camera's pitch down from the horizon, radians.
    pitch: f32,
    pixels_per_metre: f32 = 16,
    facings: u32 = 8,
    /// The model's size in the world as the game places it (the demo's units are 0.8).
    scale: f32 = 1,
    clips: []const ClipSpec,
    supersample: u32 = 3,
    /// The atlas is as wide as whole cells fit in this many texels.
    atlas_width: u32 = 512,
};

pub const Baked = struct {
    atlas: env3d.BillboardAtlas,
    color: []u8,
    normal: []u8,

    pub fn deinit(b: Baked, a: std.mem.Allocator) void {
        a.free(b.color);
        a.free(b.normal);
    }

    /// Bytes of the two RGBA8 textures.
    pub fn bytes(b: Baked) usize {
        return b.color.len + b.normal.len;
    }
};

const Tri = [3]u32;

const Model = struct {
    /// Per vertex of the VAT: linear base colour times vertex colour.
    colors: [][3]f32,
    tris: []Tri,
};

/// The colour a surface shows under a unit of diffuse light, so one baked colour stands for the renderer's metal and rough material: the diffuse
/// part plus the metal's ambient reflection, which is the PBR shader's `envBrdf` at a typical view angle (`pbr.frag`). A material-less primitive
/// is the renderer's default, fully metal and rough, which is why such a model is darker in 3D than its vertex colours.
fn effectiveAlbedo(base: [3]f32, metallic: f32, roughness: f32) [3]f32 {
    const nv: f32 = 0.7;
    const r = [4]f32{ -roughness + 1.0, -0.0275 * roughness + 0.0425, -0.572 * roughness + 1.04, 0.022 * roughness - 0.04 };
    const a004 = @min(r[0] * r[0], @exp2(-9.28 * nv)) * r[0] + r[1];
    const ab_x = -1.04 * a004 + r[2];
    var out: [3]f32 = undefined;
    for (0..3) |k| out[k] = base[k] * (1 - metallic + metallic * ab_x);
    return out;
}

fn loadModel(a: std.mem.Allocator, mesh: gk_mesh.Mesh, vat: gk_mesh.Vat) !Model {
    const colors = try a.alloc([3]f32, vat.vertex_count);
    errdefer a.free(colors);
    var tris: std.ArrayList(Tri) = .empty;
    errdefer tris.deinit(a);
    var i: u32 = 0;
    while (i < vat.prim_count) : (i += 1) {
        const vp = vat.prim(i);
        const mp = mesh.primitive(vp.mesh_primitive);
        const mat = if (mp.material) |m| mesh.material(m) else null;
        const base: [3]f32 = if (mat) |m| effectiveAlbedo(m.base_color[0..3].*, m.metallic, m.roughness) else effectiveAlbedo(.{ 1, 1, 1 }, 1, 1);
        const vb = mesh.vertexBytes(vp.mesh_primitive);
        for (0..vp.vertex_count) |v| {
            const c = vb[v * 40 + 36 ..][0..4];
            for (0..3) |k| colors[vp.vertex_base + v][k] = base[k] * (@as(f32, @floatFromInt(c[k])) / 255.0);
        }
        const ib = mesh.indexBytes(vp.mesh_primitive);
        var n: usize = 0;
        while (n + 3 <= mp.index_count) : (n += 3) {
            var t: Tri = undefined;
            for (0..3) |k| {
                const idx: u32 = if (mp.index32()) std.mem.readInt(u32, ib[(n + k) * 4 ..][0..4], .little) else std.mem.readInt(u16, ib[(n + k) * 2 ..][0..2], .little);
                t[k] = vp.vertex_base + idx;
            }
            try tris.append(a, t);
        }
    }
    return .{ .colors = colors, .tris = try tris.toOwnedSlice(a) };
}

/// The VAT frame of sprite frame `i` of `n` in clip `c`.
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

pub fn bake(a: std.mem.Allocator, mesh: gk_mesh.Mesh, vat: gk_mesh.Vat, opt: Options) !Baked {
    std.debug.assert(opt.clips.len <= env3d.billboard_max_clips and opt.facings > 0);
    const model = try loadModel(a, mesh, vat);
    defer a.free(model.colors);
    defer a.free(model.tris);
    const cam: Camera = .{ .s = @sin(opt.pitch), .c = @cos(opt.pitch) };
    const nv = vat.vertex_count;
    const ppm = opt.pixels_per_metre;
    const ss = opt.supersample;

    var clips: [env3d.billboard_max_clips][4]f32 = @splat(.{ 0, 1, 1, 0 });
    var vat_clips: [env3d.billboard_max_clips]gk_mesh.vat.Clip = undefined;
    var total_frames: u32 = 0;
    for (opt.clips, 0..) |spec, j| {
        const ci = vat.findClip(spec.name) orelse return error.NoClip;
        const c = vat.clip(ci);
        vat_clips[j] = c;
        const duration = @as(f32, @floatFromInt(c.frame_count)) / c.fps;
        clips[j] = .{ @floatFromInt(total_frames), @floatFromInt(spec.frames), @as(f32, @floatFromInt(spec.frames)) / duration, if (c.loop) 1 else 0 };
        total_frames += spec.frames;
    }

    // The cell: the union of every frame's and facing's extent, in metres on the screen.
    var min_x: f32 = 0;
    var max_x: f32 = 0;
    var min_y: f32 = 0;
    var max_y: f32 = 0;
    var max_height: f32 = 0;
    for (opt.clips, vat_clips[0..opt.clips.len]) |spec, c| {
        for (0..spec.frames) |fi| {
            const frame = vatFrame(c, @intCast(fi), spec.frames);
            for (0..opt.facings) |k| {
                const yaw = @as(f32, @floatFromInt(k)) * std.math.tau / @as(f32, @floatFromInt(opt.facings));
                for (0..nv) |v| {
                    const p = vat.decode(frame, @intCast(v)).position;
                    const q = cam.project(p, @sin(yaw), @cos(yaw), opt.scale);
                    min_x = @min(min_x, q[0]);
                    max_x = @max(max_x, q[0]);
                    min_y = @min(min_y, q[1]);
                    max_y = @max(max_y, q[1]);
                    max_height = @max(max_height, p[1] * opt.scale);
                }
            }
        }
    }
    const half: u32 = @intFromFloat(@ceil(@max(-min_x, max_x) * ppm) + 1);
    const top: u32 = @intFromFloat(@ceil(max_y * ppm) + 1);
    const bottom: u32 = @intFromFloat(@ceil(-min_y * ppm) + 1);
    const cw = half * 2;
    const ch = top + bottom;
    const cells = total_frames * opt.facings;
    const columns = @max(opt.atlas_width / cw, 1);
    const rows = (cells + columns - 1) / columns;
    const width = columns * cw;
    const height = rows * ch;
    const color = try a.alloc(u8, @as(usize, width) * height * 4);
    errdefer a.free(color);
    const normal = try a.alloc(u8, color.len);
    errdefer a.free(normal);
    @memset(color, 0);
    for (0..normal.len / 4) |i| normal[i * 4 ..][0..4].* = .{ 128, 128, 255, 0 };

    // Scratch at the supersampled size.
    const sw = cw * ss;
    const sh = ch * ss;
    const zbuf = try a.alloc(f32, sw * sh);
    defer a.free(zbuf);
    const cbuf = try a.alloc([3]f32, sw * sh);
    defer a.free(cbuf);
    const nbuf = try a.alloc([3]f32, sw * sh);
    defer a.free(nbuf);
    const pos = try a.alloc([3]f32, nv);
    defer a.free(pos);
    const nrm = try a.alloc([3]f32, nv);
    defer a.free(nrm);
    const cell_rgba = try a.alloc([4]u8, cw * ch);
    defer a.free(cell_rgba);
    const cell_n = try a.alloc([4]u8, cw * ch);
    defer a.free(cell_n);

    var first: u32 = 0;
    for (opt.clips, vat_clips[0..opt.clips.len]) |spec, c| {
        for (0..spec.frames) |fi| {
            const frame = vatFrame(c, @intCast(fi), spec.frames);
            for (0..opt.facings) |k| {
                const yaw = @as(f32, @floatFromInt(k)) * std.math.tau / @as(f32, @floatFromInt(opt.facings));
                const sy = @sin(yaw);
                const cy = @cos(yaw);
                for (0..nv) |v| {
                    const d = vat.decode(frame, @intCast(v));
                    const q = cam.project(d.position, sy, cy, opt.scale);
                    // Screen pixels of the supersampled cell; z is the depth.
                    pos[v] = .{ (@as(f32, @floatFromInt(half)) + q[0] * ppm) * @as(f32, @floatFromInt(ss)), (@as(f32, @floatFromInt(top)) - q[1] * ppm) * @as(f32, @floatFromInt(ss)), q[2] };
                    nrm[v] = cam.normal(d.normal, sy, cy);
                }
                @memset(zbuf, std.math.inf(f32));
                for (model.tris) |t| rasterize(t, pos, nrm, model.colors, zbuf, cbuf, nbuf, sw, sh);
                resolve(zbuf, cbuf, nbuf, cw, ch, ss, cell_rgba, cell_n);
                dilate(cell_rgba, cell_n, cw, ch);
                dilate(cell_rgba, cell_n, cw, ch);
                const idx = (first + @as(u32, @intCast(fi))) * opt.facings + @as(u32, @intCast(k));
                const ox = (idx % columns) * cw;
                const oy = (idx / columns) * ch;
                for (0..ch) |y| for (0..cw) |x| {
                    const at = ((oy + y) * width + ox + x) * 4;
                    color[at..][0..4].* = cell_rgba[y * cw + x];
                    normal[at..][0..4].* = cell_n[y * cw + x];
                };
            }
        }
        first += spec.frames;
    }
    const inv_ppm = 1.0 / ppm;
    return .{
        .color = color,
        .normal = normal,
        .atlas = .{
            .width = width,
            .height = height,
            .color = color,
            .normal = normal,
            .facings = opt.facings,
            .columns = columns,
            .cell = .{ cw, ch },
            .half_width = @as(f32, @floatFromInt(half)) * inv_ppm,
            .bottom = -@as(f32, @floatFromInt(bottom)) * inv_ppm / cam.c,
            .top = @as(f32, @floatFromInt(top)) * inv_ppm / cam.c,
            .light_height = max_height * 0.5 / opt.scale,
            .clip_count = @intCast(opt.clips.len),
            .clips = clips,
        },
    };
}

/// Fills the samples a triangle covers; nearer samples win (no culling: the depth test hides the back faces).
fn rasterize(t: Tri, pos: []const [3]f32, nrm: []const [3]f32, colors: []const [3]f32, zbuf: []f32, cbuf: [][3]f32, nbuf: [][3]f32, w: usize, h: usize) void {
    const p0 = pos[t[0]];
    const p1 = pos[t[1]];
    const p2 = pos[t[2]];
    const area = (p1[0] - p0[0]) * (p2[1] - p0[1]) - (p2[0] - p0[0]) * (p1[1] - p0[1]);
    if (@abs(area) < 1e-9) return;
    const inv = 1.0 / area;
    const x0: usize = @intFromFloat(std.math.clamp(@floor(@min(p0[0], @min(p1[0], p2[0]))), 0, @as(f32, @floatFromInt(w - 1))));
    const x1: usize = @intFromFloat(std.math.clamp(@ceil(@max(p0[0], @max(p1[0], p2[0]))), 0, @as(f32, @floatFromInt(w - 1))));
    const y0: usize = @intFromFloat(std.math.clamp(@floor(@min(p0[1], @min(p1[1], p2[1]))), 0, @as(f32, @floatFromInt(h - 1))));
    const y1: usize = @intFromFloat(std.math.clamp(@ceil(@max(p0[1], @max(p1[1], p2[1]))), 0, @as(f32, @floatFromInt(h - 1))));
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
            if (z >= zbuf[at]) continue;
            zbuf[at] = z;
            for (0..3) |k| {
                cbuf[at][k] = w0 * colors[t[0]][k] + w1 * colors[t[1]][k] + w2 * colors[t[2]][k];
                nbuf[at][k] = w0 * nrm[t[0]][k] + w1 * nrm[t[1]][k] + w2 * nrm[t[2]][k];
            }
        }
    }
}

/// Box-filters `ss` x `ss` samples into a texel: coverage is the share of covered samples, colour and normal their average.
fn resolve(zbuf: []const f32, cbuf: []const [3]f32, nbuf: []const [3]f32, cw: usize, ch: usize, ss: usize, out: [][4]u8, out_n: [][4]u8) void {
    for (0..ch) |y| for (0..cw) |x| {
        var cover: f32 = 0;
        var c = [3]f32{ 0, 0, 0 };
        var n = [3]f32{ 0, 0, 0 };
        for (0..ss) |j| for (0..ss) |i| {
            const at = (y * ss + j) * cw * ss + x * ss + i;
            if (std.math.isInf(zbuf[at])) continue;
            cover += 1;
            for (0..3) |k| {
                c[k] += cbuf[at][k];
                n[k] += nbuf[at][k];
            }
        };
        const o = y * cw + x;
        if (cover == 0) {
            out[o] = .{ 0, 0, 0, 0 };
            out_n[o] = .{ 128, 128, 255, 0 };
            continue;
        }
        const len = @max(@sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]), 1e-6);
        for (0..3) |k| {
            const lin = std.math.clamp(c[k] / cover, 0, 1);
            out[o][k] = @intFromFloat(@round(std.math.pow(f32, lin, 1.0 / 2.2) * 255));
            out_n[o][k] = @intFromFloat(@round((n[k] / len * 0.5 + 0.5) * 255));
        }
        const alpha = cover / @as(f32, @floatFromInt(ss * ss));
        out[o][3] = @intFromFloat(@round(alpha * 255));
        out_n[o][3] = 255;
    };
}

/// Spreads the colour and normal of covered texels one texel into the empty ones around them, so a linear fetch at an edge reads no black.
fn dilate(rgba: [][4]u8, nrm: [][4]u8, w: usize, h: usize) void {
    var src_c: [4096][4]u8 = undefined;
    var src_n: [4096][4]u8 = undefined;
    std.debug.assert(w * h <= src_c.len);
    @memcpy(src_c[0 .. w * h], rgba);
    @memcpy(src_n[0 .. w * h], nrm);
    for (0..h) |y| for (0..w) |x| {
        const o = y * w + x;
        if (src_c[o][3] != 0) continue;
        var best: ?usize = null;
        var dy: i32 = -1;
        while (dy <= 1) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                const nx = @as(i32, @intCast(x)) + dx;
                const ny = @as(i32, @intCast(y)) + dy;
                if (nx < 0 or ny < 0 or nx >= w or ny >= h) continue;
                const q = @as(usize, @intCast(ny)) * w + @as(usize, @intCast(nx));
                if (src_c[q][3] != 0 and (best == null or src_c[q][3] > src_c[best.?][3])) best = q;
            }
        }
        if (best) |q| {
            rgba[o][0..3].* = src_c[q][0..3].*;
            nrm[o][0..3].* = src_n[q][0..3].*;
        }
    };
}

/// Saves RGBA8 pixels as a PNG (stored deflate blocks: these are small).
pub fn writePng(a: std.mem.Allocator, io: std.Io, path: []const u8, rgba: []const u8, width: u32, height: u32) !void {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (0..height) |y| {
        try raw.append(a, 0);
        try raw.appendSlice(a, rgba[y * width * 4 ..][0 .. width * 4]);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01 });
    var at: usize = 0;
    while (at < raw.items.len) {
        const n = @min(raw.items.len - at, 65535);
        const last: u8 = if (at + n == raw.items.len) 1 else 0;
        try z.appendSlice(a, &.{ last, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) });
        try z.appendSlice(a, raw.items[at..][0..n]);
        at += n;
    }
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, std.hash.Adler32.hash(raw.items), .big);
    try z.appendSlice(a, &sum);
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 };
    try chunk(a, &png, "IHDR", &ihdr);
    try chunk(a, &png, "IDAT", z.items);
    try chunk(a, &png, "IEND", "");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png.items });
}

fn chunk(a: std.mem.Allocator, png: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try png.appendSlice(a, &len);
    try png.appendSlice(a, kind);
    try png.appendSlice(a, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &len, crc.final(), .big);
    try png.appendSlice(a, &len);
}
