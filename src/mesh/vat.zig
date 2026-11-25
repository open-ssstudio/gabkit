//! GKVT vertex-animation texture: the constants, the reader (`Vat.parse`) and the writer (`build`) in one place, so the layout
//! cannot drift. Spec: docs/formats/vat.md. All integers and floats are little-endian; every section starts on a 16-byte
//! boundary. `Vat.parse` validates the whole blob once and returns errors, never asserts; the accessors then decode by value,
//! cannot fail for in-range arguments and allocate nothing.

const std = @import("std");
const mesh_read = @import("read.zig");
const Allocator = std.mem.Allocator;

pub const magic = "GKVT".*;
/// Version 1: one RGBA16 atlas (16-bit values over 65535) of baked skinned positions and octahedral normals.
pub const format_version: u16 = 1;
pub const alignment = 16;

pub const header_size = 96;
pub const prim_size = 16;
pub const clip_size = 64;
pub const texel_size = 8;

/// Clip flag bit 0: the clip loops (else it is a one-shot that holds its last frame).
pub const clip_loop: u32 = 1 << 0;

/// Frames in all clips together (the reader's limit).
pub const max_frames: u32 = 1 << 20;
/// The reader's limit on each side of the texture. The baker's `vat_max_size` setting is at most this.
pub const max_texture_side: u32 = 16384;
/// Smallest and default `vat_max_size`: 4096 is the Vulkan-guaranteed minimum `maxImageDimension2D`, so it is portable.
pub const min_max_size: u32 = 256;
pub const default_max_size: u32 = 4096;

pub const Error = error{
    Truncated,
    BadMagic,
    UnsupportedVersion,
    BadSize,
    BadOffset,
    BadRange,
    BadReserved,
    BadFlags,
    BadValue,
    BadPrimitive,
    BadClip,
    BadTexture,
};

pub fn alignUp(n: u64) u64 {
    return (n + (alignment - 1)) & ~@as(u64, alignment - 1);
}

/// XXH3-64 (seed 0) over the whole GKMS blob: the identity a VAT binds to.
pub fn meshHash(mesh_bytes: []const u8) u64 {
    return std.hash.XxHash3.hash(0, mesh_bytes);
}

// --- Normal and position codecs -------------------------------------------------------------------------------------

fn signNotZero(x: f32) f32 {
    return if (x >= 0) 1 else -1;
}

/// Octahedral packing of a unit normal into 16 bits: low byte the x, high byte the y of the octahedral point, each
/// `round((p * 0.5 + 0.5) * 255)`. A zero or non-finite input encodes +Z.
pub fn encodeNormal(n: [3]f32) u16 {
    const l = @abs(n[0]) + @abs(n[1]) + @abs(n[2]);
    var px: f32 = 0;
    var py: f32 = 0;
    if (std.math.isFinite(l) and l > 0) {
        px = n[0] / l;
        py = n[1] / l;
        if (n[2] < 0) {
            const qx = (1 - @abs(py)) * signNotZero(px);
            const qy = (1 - @abs(px)) * signNotZero(py);
            px = qx;
            py = qy;
        }
    }
    const bx: u16 = @intFromFloat(std.math.clamp(@round((px * 0.5 + 0.5) * 255), 0, 255));
    const by: u16 = @intFromFloat(std.math.clamp(@round((py * 0.5 + 0.5) * 255), 0, 255));
    return bx | (by << 8);
}

/// The inverse of `encodeNormal`: `p = u / 255 * 2 - 1`, `n = (p.x, p.y, 1 - |p.x| - |p.y|)`, folded when `n.z < 0`, normalised.
pub fn decodeNormal(v: u16) [3]f32 {
    var px = @as(f32, @floatFromInt(v & 0xFF)) / 255 * 2 - 1;
    var py = @as(f32, @floatFromInt(v >> 8)) / 255 * 2 - 1;
    const z = 1 - @abs(px) - @abs(py);
    if (z < 0) {
        const qx = (1 - @abs(py)) * signNotZero(px);
        const qy = (1 - @abs(px)) * signNotZero(py);
        px = qx;
        py = qy;
    }
    const len = @sqrt(px * px + py * py + z * z);
    // The octahedron never reaches the origin; the guard keeps the function total.
    if (!(len > 0)) return .{ 0, 0, 1 };
    return .{ px / len, py / len, z / len };
}

/// A position quantised to 16 bits per axis over the box `min..max` (round to nearest, clamped to the box). An axis with no
/// extent encodes 0.
pub fn quantizePosition(min: [3]f32, max: [3]f32, p: [3]f32) [3]u16 {
    var out: [3]u16 = undefined;
    for (0..3) |k| {
        const ext: f64 = @as(f64, max[k]) - @as(f64, min[k]);
        if (!(ext > 0)) {
            out[k] = 0;
            continue;
        }
        const t = (@as(f64, p[k]) - @as(f64, min[k])) / ext * 65535.0;
        out[k] = if (std.math.isNan(t)) 0 else @intFromFloat(std.math.clamp(@round(t), 0, 65535));
    }
    return out;
}

/// What the vertex shader does: `min + u / 65535 * (max - min)` per axis.
pub fn dequantizePosition(min: [3]f32, max: [3]f32, q: [3]u16) [3]f32 {
    var out: [3]f32 = undefined;
    for (0..3) |k| out[k] = min[k] + @as(f32, @floatFromInt(q[k])) / 65535 * (max[k] - min[k]);
    return out;
}

/// Width and height of the atlas for `total` texels with each side at most `max_size`, or null when it does not fit. The
/// width is `min(max_size, nextPow2(ceil(sqrt(total))))`: a power of two (the friendliest width for every GPU and tool) that
/// makes the atlas about square, so it fits whenever `total <= max_size^2`. The height is `ceil(total / width)`.
pub fn textureSize(total: u64, max_size: u32) ?[2]u32 {
    if (total == 0 or max_size == 0 or max_size > max_texture_side) return null;
    var side: u64 = std.math.sqrt(total);
    if (side * side < total) side += 1;
    const w: u64 = @min(@as(u64, max_size), std.math.ceilPowerOfTwo(u64, side) catch return null);
    const h = (total + w - 1) / w;
    if (h > max_size) return null;
    return .{ @intCast(w), @intCast(h) };
}

// --- Reader ---------------------------------------------------------------------------------------------------------

fn u32At(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn f32At(b: []const u8, off: usize) f32 {
    return @bitCast(u32At(b, off));
}

fn vec3At(b: []const u8, off: usize) [3]f32 {
    return .{ f32At(b, off), f32At(b, off + 4), f32At(b, off + 8) };
}

fn allZero(b: []const u8) bool {
    for (b) |x| if (x != 0) return false;
    return true;
}

fn finite3(v: [3]f32) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

fn boxOk(min: [3]f32, max: [3]f32) bool {
    if (!finite3(min) or !finite3(max)) return false;
    for (min, max) |lo, hi| if (lo > hi) return false;
    return true;
}

pub const PrimInfo = struct {
    /// Index into the GKMS primitive table.
    mesh_primitive: u32,
    vertex_count: u32,
    /// Index of the primitive's first vertex within one frame (cumulative over the VAT primitives, in table order).
    vertex_base: u32,
};

/// Where a playback time falls in a clip: two global frames and the blend between them (see docs/formats/vat.md "Playback").
pub const FrameBlend = struct {
    frame0: u32,
    frame1: u32,
    t: f32,
};

pub const Clip = struct {
    name: []const u8,
    /// First global frame of the clip.
    start_frame: u32,
    frame_count: u32,
    /// Frames per second: the effective rate the baker chose so the loop (or the end pose) lands exactly on a frame.
    fps: f32,
    loop: bool,
    /// Exact object-space bounds of the clip's skinned positions over its frames: the culling bound.
    aabb_min: [3]f32,
    aabb_max: [3]f32,

    /// The two frames to blend at `time` seconds and the blend factor. A looping clip wraps (the frame after the last is
    /// the first); a one-shot clamps to its last frame. A non-finite time counts as 0.
    pub fn locate(c: Clip, time: f32) FrameBlend {
        const n: f32 = @floatFromInt(c.frame_count);
        const raw = if (std.math.isFinite(time)) time * c.fps else 0;
        const pos = if (c.loop) @mod(raw, n) else std.math.clamp(raw, 0, n - 1);
        const fl = std.math.clamp(@floor(pos), 0, n - 1);
        const k0: u32 = @intFromFloat(fl);
        const last = c.frame_count - 1;
        const k1: u32 = if (k0 < last) k0 + 1 else if (c.loop) 0 else last;
        const t = std.math.clamp(pos - fl, 0, 1);
        return .{ .frame0 = c.start_frame + k0, .frame1 = c.start_frame + k1, .t = if (k0 == k1) 0 else t };
    }
};

pub const Decoded = struct {
    position: [3]f32,
    normal: [3]f32,
};

pub const Vat = struct {
    bytes: []const u8,
    /// Format version, 1.
    version: u16,
    /// Vertices per frame: the total over the VAT primitives.
    vertex_count: u32,
    prim_count: u32,
    clip_count: u32,
    /// Frames of all clips together.
    frame_count: u32,
    tex_width: u32,
    tex_height: u32,
    /// `meshHash` of the GKMS blob this was baked for.
    mesh_hash: u64,
    /// The box the positions are quantised over: the union of every sampled position, over all clips.
    bound_min: [3]f32,
    bound_max: [3]f32,
    prims_off: u32,
    clips_off: u32,
    strings_off: u32,
    strings_len: u32,
    data_off: u32,

    /// Validates the whole blob. `bytes` must outlive the `Vat`; no alignment is required (everything is decoded with byte
    /// reads), but the pack hands the payload out 16-byte aligned.
    pub fn parse(bytes: []const u8) Error!Vat {
        if (bytes.len < header_size) return error.Truncated;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
        // One arm per version; a version this reader does not know is an error, not a guess.
        const version = std.mem.readInt(u16, bytes[4..6], .little);
        switch (version) {
            format_version => return parseV1(bytes),
            else => return error.UnsupportedVersion,
        }
    }

    fn parseV1(bytes: []const u8) Error!Vat {
        if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.BadFlags;
        if (bytes.len > std.math.maxInt(u32) or u32At(bytes, 8) != bytes.len) return error.BadSize;
        const v: Vat = .{
            .bytes = bytes,
            .version = format_version,
            .vertex_count = u32At(bytes, 12),
            .prim_count = u32At(bytes, 16),
            .clip_count = u32At(bytes, 20),
            .frame_count = u32At(bytes, 24),
            .tex_width = u32At(bytes, 28),
            .tex_height = u32At(bytes, 32),
            .prims_off = u32At(bytes, 36),
            .clips_off = u32At(bytes, 40),
            .strings_off = u32At(bytes, 44),
            .strings_len = u32At(bytes, 48),
            .data_off = u32At(bytes, 52),
            .mesh_hash = std.mem.readInt(u64, bytes[56..64], .little),
            .bound_min = vec3At(bytes, 64),
            .bound_max = vec3At(bytes, 76),
        };
        if (!allZero(bytes[88..96])) return error.BadReserved;
        if (v.vertex_count == 0 or v.prim_count == 0 or v.clip_count == 0 or v.frame_count == 0) return error.BadValue;
        if (v.frame_count > max_frames) return error.BadValue;
        if (!boxOk(v.bound_min, v.bound_max)) return error.BadValue;
        if (v.tex_width == 0 or v.tex_height == 0 or v.tex_width > max_texture_side or v.tex_height > max_texture_side) return error.BadTexture;
        const needed = @as(u64, v.frame_count) * v.vertex_count;
        const area = @as(u64, v.tex_width) * v.tex_height;
        if (area < needed) return error.BadTexture;

        // The sections follow each other with no gaps.
        const size: u64 = bytes.len;
        var at: u64 = header_size;
        if (v.prims_off != at) return error.BadOffset;
        at += @as(u64, v.prim_count) * prim_size;
        if (at > size) return error.Truncated;
        if (v.clips_off != at) return error.BadOffset;
        at += @as(u64, v.clip_count) * clip_size;
        if (at > size) return error.Truncated;
        if (v.strings_off != at) return error.BadOffset;
        at += v.strings_len;
        if (at > size) return error.Truncated;
        if (v.data_off != alignUp(at)) return error.BadOffset;
        if (v.data_off > size) return error.Truncated;
        if (size - v.data_off != area * texel_size) return error.BadSize;

        try v.validatePrims();
        try v.validateClips();
        return v;
    }

    fn entry(v: Vat, base: u32, size: u32, i: u32) []const u8 {
        std.debug.assert(@as(u64, base) + @as(u64, i + 1) * size <= v.bytes.len);
        return v.bytes[base + @as(usize, i) * size ..][0..size];
    }

    fn validatePrims(v: Vat) Error!void {
        var base: u64 = 0;
        var prev: ?u32 = null;
        var i: u32 = 0;
        while (i < v.prim_count) : (i += 1) {
            const e = v.entry(v.prims_off, prim_size, i);
            const mp = u32At(e, 0);
            const n = u32At(e, 4);
            // Primitives are in primitive-table order, each at most once.
            if (prev) |p| if (mp <= p) return error.BadPrimitive;
            prev = mp;
            if (n == 0) return error.BadPrimitive;
            if (u32At(e, 8) != base) return error.BadPrimitive;
            if (u32At(e, 12) != 0) return error.BadReserved;
            base += n;
            if (base > v.vertex_count) return error.BadPrimitive;
        }
        if (base != v.vertex_count) return error.BadPrimitive;
    }

    fn validateClips(v: Vat) Error!void {
        var start: u64 = 0;
        var i: u32 = 0;
        while (i < v.clip_count) : (i += 1) {
            const e = v.entry(v.clips_off, clip_size, i);
            if (@as(u64, u32At(e, 0)) + u32At(e, 4) > v.strings_len) return error.BadRange;
            // Frames of the clips are contiguous in table order.
            if (u32At(e, 8) != start) return error.BadClip;
            const n = u32At(e, 12);
            if (n == 0) return error.BadClip;
            start += n;
            if (start > v.frame_count) return error.BadClip;
            const fps = f32At(e, 16);
            if (!std.math.isFinite(fps) or !(fps > 0)) return error.BadValue;
            if (u32At(e, 20) & ~clip_loop != 0) return error.BadFlags;
            if (!boxOk(vec3At(e, 24), vec3At(e, 36))) return error.BadValue;
            if (!allZero(e[48..64])) return error.BadReserved;
        }
        if (start != v.frame_count) return error.BadClip;
    }

    pub fn prim(v: Vat, i: u32) PrimInfo {
        const e = v.entry(v.prims_off, prim_size, i);
        return .{ .mesh_primitive = u32At(e, 0), .vertex_count = u32At(e, 4), .vertex_base = u32At(e, 8) };
    }

    pub fn clip(v: Vat, i: u32) Clip {
        const e = v.entry(v.clips_off, clip_size, i);
        return .{
            .name = v.bytes[v.strings_off + u32At(e, 0) ..][0..u32At(e, 4)],
            .start_frame = u32At(e, 8),
            .frame_count = u32At(e, 12),
            .fps = f32At(e, 16),
            .loop = u32At(e, 20) & clip_loop != 0,
            .aabb_min = vec3At(e, 24),
            .aabb_max = vec3At(e, 36),
        };
    }

    pub fn findClip(v: Vat, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < v.clip_count) : (i += 1) {
            if (std.mem.eql(u8, v.clip(i).name, name)) return i;
        }
        return null;
    }

    /// The whole texture, `tex_width * tex_height * 8` bytes of little-endian RGBA16 unorm texels, row-major from the top
    /// row, as stored: a renderer uploads it unchanged (GabKit's as a storage buffer of 8-byte texels). The section is 16-byte aligned inside the
    /// blob, but the blob itself need not be, so do not cast the slice to a pointer of a wider type.
    pub fn texels(v: Vat) []const u8 {
        return v.bytes[v.data_off..][0 .. @as(usize, v.tex_width) * v.tex_height * texel_size];
    }

    /// Texel `index` (`frame * vertex_count + vertex`): r, g, b the quantised position, a the packed normal.
    pub fn texel(v: Vat, index: u64) [4]u16 {
        std.debug.assert(index < @as(u64, v.tex_width) * v.tex_height);
        const p = v.bytes[v.data_off + @as(usize, @intCast(index)) * texel_size ..][0..texel_size];
        return .{
            std.mem.readInt(u16, p[0..2], .little),
            std.mem.readInt(u16, p[2..4], .little),
            std.mem.readInt(u16, p[4..6], .little),
            std.mem.readInt(u16, p[6..8], .little),
        };
    }

    /// The texel index of global frame `frame`, vertex `vertex` (vertex index within the frame: `prim.vertex_base` plus the
    /// vertex's index in its primitive). `frame < frame_count` and `vertex < vertex_count`.
    pub fn texelIndex(v: Vat, frame: u32, vertex: u32) u64 {
        std.debug.assert(frame < v.frame_count and vertex < v.vertex_count);
        return @as(u64, frame) * v.vertex_count + vertex;
    }

    /// The CPU reference of the vertex shader's fetch: the object-space position and the unit normal of `vertex` in global
    /// frame `frame`.
    pub fn decode(v: Vat, frame: u32, vertex: u32) Decoded {
        const t = v.texel(v.texelIndex(frame, vertex));
        return .{
            .position = dequantizePosition(v.bound_min, v.bound_max, .{ t[0], t[1], t[2] }),
            .normal = decodeNormal(t[3]),
        };
    }

    /// True when this VAT was baked for `m`: the hash of the GKMS bytes equals `mesh_hash` and every VAT primitive is a skinned
    /// primitive of `m` with the same vertex count. Hashes the whole mesh: call it once at load, not per frame.
    pub fn matches(v: Vat, m: mesh_read.Mesh) bool {
        if (m.version < 2 or meshHash(m.bytes) != v.mesh_hash) return false;
        var i: u32 = 0;
        while (i < v.prim_count) : (i += 1) {
            const p = v.prim(i);
            if (p.mesh_primitive >= m.primitive_count) return false;
            const mp = m.primitive(p.mesh_primitive);
            if (mp.vertex_count != p.vertex_count) return false;
        }
        return true;
    }
};

// --- Writer ---------------------------------------------------------------------------------------------------------

pub const PrimIn = struct {
    mesh_primitive: u32,
    vertex_count: u32,
};

pub const ClipIn = struct {
    name: []const u8,
    frame_count: u32,
    fps: f32,
    loop: bool,
    aabb_min: [3]f32,
    aabb_max: [3]f32,
};

pub const BuildIn = struct {
    mesh_hash: u64,
    /// In ascending `mesh_primitive` order.
    prims: []const PrimIn,
    clips: []const ClipIn,
    bound_min: [3]f32,
    bound_max: [3]f32,
    /// Largest side of the atlas (`min_max_size` to `max_texture_side`).
    max_size: u32 = default_max_size,
    /// Frame-major: `texels[frame * vertex_count + vertex]` for the frames of all clips in table order. Exactly
    /// `frame_count * vertex_count` entries (r, g, b quantised position, a `encodeNormal`).
    texels: []const [4]u16,
};

pub const BuildError = error{ InvalidDescription, TextureTooLarge, TooLarge } || Allocator.Error;

/// Builds the blob; a pure function of the description (same input, same bytes). The unused tail of the atlas is zero.
pub fn build(a: Allocator, d: BuildIn) BuildError![]u8 {
    var vertex_count: u64 = 0;
    for (d.prims, 0..) |p, i| {
        if (p.vertex_count == 0) return error.InvalidDescription;
        if (i > 0 and p.mesh_primitive <= d.prims[i - 1].mesh_primitive) return error.InvalidDescription;
        vertex_count += p.vertex_count;
    }
    if (d.prims.len == 0 or d.clips.len == 0 or vertex_count > std.math.maxInt(u32)) return error.InvalidDescription;
    var frames: u64 = 0;
    var strings_len: u64 = 0;
    for (d.clips) |c| {
        if (c.frame_count == 0 or !std.math.isFinite(c.fps) or !(c.fps > 0)) return error.InvalidDescription;
        frames += c.frame_count;
        strings_len += c.name.len;
    }
    if (frames > max_frames or strings_len > std.math.maxInt(u32)) return error.InvalidDescription;
    if (d.max_size < min_max_size or d.max_size > max_texture_side) return error.InvalidDescription;
    if (d.texels.len != frames * vertex_count) return error.InvalidDescription;
    const size = textureSize(d.texels.len, d.max_size) orelse return error.TextureTooLarge;

    const prims_off: u64 = header_size;
    const clips_off = prims_off + d.prims.len * prim_size;
    const strings_off = clips_off + d.clips.len * clip_size;
    const data_off = alignUp(strings_off + strings_len);
    const total = data_off + @as(u64, size[0]) * size[1] * texel_size;
    if (total > std.math.maxInt(u32)) return error.TooLarge;

    const buf = try a.alloc(u8, @intCast(total));
    errdefer a.free(buf);
    @memset(buf, 0);
    @memcpy(buf[0..4], &magic);
    std.mem.writeInt(u16, buf[4..6], format_version, .little);
    putU32(buf, 8, @intCast(total));
    putU32(buf, 12, @intCast(vertex_count));
    putU32(buf, 16, @intCast(d.prims.len));
    putU32(buf, 20, @intCast(d.clips.len));
    putU32(buf, 24, @intCast(frames));
    putU32(buf, 28, size[0]);
    putU32(buf, 32, size[1]);
    putU32(buf, 36, @intCast(prims_off));
    putU32(buf, 40, @intCast(clips_off));
    putU32(buf, 44, @intCast(strings_off));
    putU32(buf, 48, @intCast(strings_len));
    putU32(buf, 52, @intCast(data_off));
    std.mem.writeInt(u64, buf[56..64], d.mesh_hash, .little);
    putVec3(buf, 64, d.bound_min);
    putVec3(buf, 76, d.bound_max);

    var base: u32 = 0;
    for (d.prims, 0..) |p, i| {
        const e = buf[@intCast(prims_off + i * prim_size)..][0..prim_size];
        putU32(e, 0, p.mesh_primitive);
        putU32(e, 4, p.vertex_count);
        putU32(e, 8, base);
        base += p.vertex_count;
    }
    var start: u32 = 0;
    var name_at: u32 = 0;
    for (d.clips, 0..) |c, i| {
        const e = buf[@intCast(clips_off + i * clip_size)..][0..clip_size];
        putU32(e, 0, name_at);
        putU32(e, 4, @intCast(c.name.len));
        putU32(e, 8, start);
        putU32(e, 12, c.frame_count);
        putU32(e, 16, @bitCast(c.fps));
        putU32(e, 20, if (c.loop) clip_loop else 0);
        putVec3(e, 24, c.aabb_min);
        putVec3(e, 36, c.aabb_max);
        @memcpy(buf[@intCast(strings_off + name_at)..][0..c.name.len], c.name);
        name_at += @intCast(c.name.len);
        start += c.frame_count;
    }
    const tex = buf[@intCast(data_off)..];
    for (d.texels, 0..) |t, i| {
        const p = tex[i * texel_size ..][0..texel_size];
        for (t, 0..) |x, k| std.mem.writeInt(u16, p[k * 2 ..][0..2], x, .little);
    }
    return buf;
}

fn putU32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}

fn putVec3(b: []u8, off: usize, v: [3]f32) void {
    for (v, 0..) |x, i| putU32(b, off + i * 4, @bitCast(x));
}
