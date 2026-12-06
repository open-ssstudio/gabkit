//! The `mesh` kind: a `.gltf`/`.glb` file baked to one `GKMS` blob (`gk_mesh`, docs/formats/mesh.md).
//!
//! The source is read with cgltf and the geometry is deduplicated and reordered with meshoptimizer; both are bake-time
//! only. The bake is a pure function of the file, the external buffers it names and the settings, so a rebake of the same
//! inputs gives the same bytes.

const std = @import("std");
const gabkit = @import("gabkit");
const assets = @import("gk_assets");
const sprite_bake = @import("sprite_bake");
const gltf = @import("cgltf");
const mo = @import("meshopt");
const settings = @import("settings.zig");
const project = @import("project.zig");
const cache = @import("cache.zig");
const kinds = @import("kinds.zig");
const anim_bake = @import("anim_bake.zig");
const vat_bake = @import("vat_bake.zig");
const Context = kinds.Context;
const Allocator = std.mem.Allocator;

const mesh = gabkit.mesh;
const fmt_ = mesh.format;
const write = mesh.write;
const gkan = gabkit.gkan;

/// Extensions a file may require (`extensionsRequired`): they change what the data means, so any other is an error.
/// Quantized accessors are read as floats by cgltf; emissive strength is folded into the factor.
const supported_required = [_][]const u8{ "KHR_mesh_quantization", "KHR_materials_emissive_strength" };

const no_index: u32 = 0xFFFF_FFFF;
const png_magic = "\x89PNG\r\n\x1a\n";

fn embeddedTexture(a: Allocator, format: assets.texture.Format, width: u16, height: u16, image: []const u8) Allocator.Error![]const u8 {
    const header = (assets.texture.Header{ .format = format, .mips = true, .width = width, .height = height }).bytes();
    const payload = try a.alloc(u8, header.len + image.len);
    @memcpy(payload[0..header.len], &header);
    @memcpy(payload[header.len..], image);
    return payload;
}

fn isSupportedRequired(name: []const u8) bool {
    for (supported_required) |ok| if (std.mem.eql(u8, ok, name)) return true;
    return false;
}

/// Largest vertex or index count of one primitive. The baker expands a primitive to about 100 bytes per index, so this
/// bounds its memory (about 1.6 GB) however the file is written.
const max_elements: usize = 16 << 20;

pub fn bake(c: *Context, s: settings.Mesh) kinds.Error!cache.Object {
    return bakeImpl(c, s) catch |e| switch (e) {
        error.OutOfMemory => c.fail("out of memory while baking this mesh (a primitive is expanded to about 100 bytes per index)", .{}),
        else => e,
    };
}

fn bakeImpl(c: *Context, s: settings.Mesh) kinds.Error!cache.Object {
    // cgltf reads accessor data in place, so the bytes it sees (the .glb binary chunk included) must be aligned.
    const bytes = try alignedCopy(c.a, try c.readFile(c.asset.path));
    var options = std.mem.zeroes(gltf.cgltf_options);
    var parsed: [*c]gltf.cgltf_data = null;
    const parse_result = gltf.cgltf_parse(&options, bytes.ptr, bytes.len, &parsed);
    if (parse_result != gltf.cgltf_result_success) return c.fail("not a valid glTF file: {s}", .{resultText(parse_result)});
    defer gltf.cgltf_free(parsed);

    if (s.anim_rate == 0 or s.anim_rate > 1000) return c.fail("anim_rate must be 1 to 1000 Hz, not {d}", .{s.anim_rate});
    if (!(s.anim_tolerance > 0) or !(s.anim_distance > 0) or !std.math.isFinite(s.anim_tolerance + s.anim_distance)) {
        return c.fail("anim_tolerance and anim_distance must be positive finite numbers", .{});
    }
    if (s.vat) try vat_bake.checkSettings(c, s);
    if (!(s.shadow_ratio >= 0 and s.shadow_ratio <= 1)) return c.fail("shadow_ratio must be 0 (off) to 1, not {d}", .{s.shadow_ratio});
    var b: Baker = .{ .c = c, .data = &parsed.*, .optimize = s.optimize, .flat = s.flat, .shadow_ratio = s.shadow_ratio, .notes = .init(c.a) };
    try b.checkExtensions();
    try b.loadBuffers();
    // cgltf reads accessors through typed pointers and its validation does not check alignment: check it first.
    try b.checkAccessorAlignment();
    const valid = gltf.cgltf_validate(b.data);
    if (valid != gltf.cgltf_result_success) return c.fail("invalid glTF: {s}", .{resultText(valid)});
    try b.warnFile();
    try b.initImages(c);

    try b.flattenNodes();
    try b.bakeSkins();
    if (s.vat and b.skins.items.len == 0) return c.fail("vat is set, but this file has no skinned mesh (no node uses a skin); vat needs a skin and its animations", .{});
    if (b.skins.items.len == 0 and b.data.animations_count > 0) {
        try b.warn("animations are ignored ({d} in the file) because no skinned mesh is baked; meshes are baked in their rest pose", .{b.data.animations_count});
    }
    try b.bakeMeshes();
    try b.bakeMaterials();

    const blob = write.build(c.a, .{
        .nodes = b.nodes.items,
        .meshes = b.meshes.items,
        .primitives = b.prims.items,
        .materials = b.materials.items,
        .images = b.images.items,
        .skins = b.skins.items,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return c.fail("the baked mesh is larger than 4 GiB", .{}),
        error.InvalidDescription => return c.fail("internal error: invalid mesh description", .{}),
    };
    // Parse what was written: the reader is the format's contract, so a bake that it rejects is a baker bug.
    const parsed_mesh = mesh.Mesh.parse(blob) catch |e| return c.fail("internal error: the baked mesh does not validate: {s}", .{@errorName(e)});

    const base_entries: usize = if (b.skins.items.len == 0) 1 else if (s.vat) 3 else 2;
    const entries = try c.a.alloc(cache.ObjEntry, base_entries + b.embedded_entries.items.len);
    entries[0] = .{ .id = c.asset.id, .kind = .mesh, .flags = 0, .payload = blob };
    if (b.skins.items.len > 0) {
        const container = try b.bakeAnimations(s, parsed_mesh);
        entries[1] = .{ .id = assets.anim3dId(c.asset.id), .kind = .anim3d, .flags = 0, .payload = container };
        if (s.vat) {
            const sink: anim_bake.Sink = .{ .c = c, .notes = &b.notes };
            const vat_blob = try vat_bake.bake(sink, s, parsed_mesh, blob, container);
            entries[2] = .{ .id = assets.vatId(c.asset.id), .kind = .vat, .flags = 0, .payload = vat_blob };
        }
    }
    @memcpy(entries[base_entries..], b.embedded_entries.items);
    return .{ .entries = entries, .notes = b.notes.written(), .deps = try cache.normalizeDeps(c.a, b.deps.items) };
}

fn resultText(r: gltf.cgltf_result) []const u8 {
    return switch (r) {
        gltf.cgltf_result_data_too_short => "data too short",
        gltf.cgltf_result_unknown_format => "unknown format",
        gltf.cgltf_result_invalid_json => "invalid JSON",
        gltf.cgltf_result_invalid_gltf => "invalid glTF",
        gltf.cgltf_result_invalid_options => "invalid options",
        gltf.cgltf_result_file_not_found => "file not found",
        gltf.cgltf_result_io_error => "I/O error",
        gltf.cgltf_result_out_of_memory => "out of memory",
        gltf.cgltf_result_legacy_gltf => "legacy glTF 1.0 is not supported",
        else => "error",
    };
}

fn alignedCopy(a: Allocator, src: []const u8) Allocator.Error![]align(16) u8 {
    const out = try a.alignedAlloc(u8, .@"16", src.len);
    @memcpy(out, src);
    return out;
}

fn cstr(p: [*c]const u8) []const u8 {
    return if (p == null) "" else std.mem.span(p);
}

/// The shadow caster triangle list of one primitive (docs/formats/mesh.md "Shadow casters"): corners at one position (and one skin weight
/// set) share an index, then meshoptimizer simplifies to about `ratio` of the triangles, error unbounded so the count decides. The result
/// indexes the primitive's own vertices, so a skinned or VAT draw reads the same animation data. Null when it would be no smaller than the
/// full list in triangles and in vertices used (a tiny mesh). `a` is an arena: the scratch lists are not freed.
pub fn casterIndices(a: std.mem.Allocator, idx: []const u32, verts: []const u8, vcount: usize, skin: []const u8, skin_stride: usize, ratio: f32, optimize: bool) !?write.Indices {
    const n = idx.len;
    var streams: [2]mo.meshopt_Stream = .{
        .{ .data = verts.ptr, .size = 12, .stride = fmt_.vertex_stride },
        .{ .data = skin.ptr, .size = skin_stride, .stride = skin_stride },
    };
    const merged = try a.alloc(u32, n);
    mo.meshopt_generateShadowIndexBufferMulti(merged.ptr, idx.ptr, n, vcount, &streams, if (skin_stride != 0) 2 else 1);
    const tris: f32 = @floatFromInt(n / 3);
    const target: usize = @max(1, @as(usize, @intFromFloat(@round(tris * ratio)))) * 3;
    const out = try a.alloc(u32, n);
    // Sparse: the merged list leaves the duplicate corners unreferenced; without it the simplifier reads them as seams and locks the
    // vertices they share a position with, which stops most collapses.
    const got = mo.meshopt_simplify(out.ptr, merged.ptr, n, @ptrCast(@alignCast(verts.ptr)), vcount, fmt_.vertex_stride, target, 1.0, mo.meshopt_SimplifySparse, null);
    if (got < 3) return null;
    if (optimize) mo.meshopt_optimizeVertexCache(out.ptr, out.ptr, got, vcount);
    const used = try a.alloc(bool, vcount);
    @memset(used, false);
    var unique: usize = 0;
    for (out[0..got]) |v| {
        if (!used[v]) unique += 1;
        used[v] = true;
    }
    @memset(used, false);
    var full: usize = 0;
    for (idx) |v| {
        if (!used[v]) full += 1;
        used[v] = true;
    }
    if (got >= n and unique >= full) return null;
    if (vcount <= 65535) {
        const small = try a.alloc(u16, got);
        for (small, out[0..got]) |*d, s| d.* = @intCast(s);
        return .{ .u16 = small };
    }
    return .{ .u32 = out[0..got] };
}

const Baker = struct {
    c: *Context,
    data: *gltf.cgltf_data,
    optimize: bool,
    flat: bool,
    shadow_ratio: f32,
    warned_flat_normal_map: bool = false,
    notes: std.Io.Writer.Allocating,
    deps: std.ArrayList([]const u8) = .empty,

    nodes: std.ArrayList(write.NodeIn) = .empty,
    meshes: std.ArrayList(write.MeshIn) = .empty,
    prims: std.ArrayList(write.PrimitiveIn) = .empty,
    materials: std.ArrayList(write.MaterialIn) = .empty,
    images: std.ArrayList(write.ImageIn) = .empty,
    image_uris: [][]const u8 = &.{},
    image_ready: []bool = &.{},
    embedded_entries: std.ArrayList(cache.ObjEntry) = .empty,

    /// glTF mesh index to output mesh index (no_index: not used), and the glTF indices in output order.
    mesh_map: []u32 = &.{},
    mesh_order: std.ArrayList(usize) = .empty,
    material_map: []u32 = &.{},
    material_order: std.ArrayList(usize) = .empty,
    image_map: std.StringHashMapUnmanaged(u32) = .empty,

    /// glTF node index to output node index (no_index: not in the baked scene).
    node_map: []u32 = &.{},
    /// glTF skin indices in output order, the output skin index of each glTF skin, and the skin descriptions.
    skin_order: std.ArrayList(usize) = .empty,
    skin_map: []u32 = &.{},
    skins: std.ArrayList(write.SkinIn) = .empty,
    /// Per output mesh: the skin its nodes use, and whether some node uses it without a skin.
    mesh_skin: std.ArrayList(?u32) = .empty,
    mesh_plain: std.ArrayList(bool) = .empty,
    warned_joints1: bool = false,
    warned_unskinned_joints: bool = false,
    warned_targets: bool = false,
    warned_uv1: bool = false,
    warned_color1: bool = false,

    fn initImages(b: *Baker, c: *Context) kinds.Error!void {
        b.image_uris = try c.a.alloc([]const u8, b.data.images_count);
        b.image_ready = try c.a.alloc(bool, b.data.images_count);
        @memset(b.image_ready, false);
    }

    /// Resolves and packages one referenced image. Unused glTF images remain outside the bake contract.
    fn prepareImage(b: *Baker, c: *Context, i: usize, material_name: []const u8) kinds.Error!u32 {
        if (i >= b.data.images_count) return b.fail("material refers to an image outside the file", .{});
        if (b.image_ready[i]) return b.image_map.get(b.image_uris[i]) orelse return b.fail("prepared image is not indexed", .{});
        const image = &b.data.images[i];
        if (image.uri != null and !std.mem.startsWith(u8, cstr(image.uri), "data:")) {
            _ = gltf.cgltf_decode_uri(image.uri);
            const base = std.fs.path.dirnamePosix(c.asset.path) orelse "";
            const path = try b.resolve(base, cstr(image.uri));
            const classified = project.classifyFile(std.fs.path.basename(path));
            if (classified == null or classified.?.kind != .texture)
                return b.fail("image '{s}' is not a PNG or JPEG file", .{path});
            c.root.access(c.io, path, .{}) catch return b.fail("image '{s}' is not in the asset root", .{path});
            try b.checkInRoot(path);
            try b.deps.append(c.a, path);
            b.image_uris[i] = path;
        } else {
            if (!c.embed_mesh_images)
                return b.fail("material '{s}': embedded texture images are not supported; export the textures as separate PNG or JPEG files", .{material_name});
            if (image.buffer_view == null)
                return b.fail("embedded image {d} has no buffer view", .{i});
            const mime = cstr(image.mime_type);
            const format: assets.texture.Format = if (std.mem.eql(u8, mime, "image/png"))
                .png
            else if (std.mem.eql(u8, mime, "image/jpeg") or std.mem.eql(u8, mime, "image/jpg"))
                .jpeg
            else
                return b.fail("embedded image {d} has unsupported MIME type '{s}'", .{ i, mime });
            const view = image.buffer_view.?;
            const source_ptr = gltf.cgltf_buffer_view_data(view);
            if (source_ptr == null or view.*.size == 0 or view.*.size > 1 << 30)
                return b.fail("embedded image {d} has an invalid buffer view", .{i});
            const source = source_ptr[0..view.*.size];
            var width: u16 = 0;
            var height: u16 = 0;
            if (format == .png) {
                if (source.len < 24 or !std.mem.startsWith(u8, source, png_magic))
                    return b.fail("embedded image {d} is not a PNG", .{i});
                const png_width = std.mem.readInt(u32, source[16..20], .big);
                const png_height = std.mem.readInt(u32, source[20..24], .big);
                if (png_width > std.math.maxInt(u16) or png_height > std.math.maxInt(u16))
                    return b.fail("embedded PNG image {d} exceeds the texture header's 65535 pixel dimension limit", .{i});
                const decoded = sprite_bake.png.decode(c.a, source) catch |err|
                    return b.fail("embedded PNG image {d} cannot be decoded: {s}", .{ i, @errorName(err) });
                width = decoded.width;
                height = decoded.height;
            } else if (!std.mem.startsWith(u8, source, "\xff\xd8\xff")) {
                return b.fail("embedded image {d} is not a JPEG", .{i});
            }
            const uri = try std.fmt.allocPrint(c.a, "{s}#embedded-image-{d}", .{ c.asset.path, i });
            b.image_uris[i] = uri;
            try b.embedded_entries.append(c.a, .{
                .id = assets.idOfPath(uri),
                .kind = .texture,
                .flags = 0,
                .payload = try embeddedTexture(c.a, format, width, height, source),
            });
        }
        const uri = b.image_uris[i];
        const mapped = try b.image_map.getOrPut(c.a, uri);
        if (!mapped.found_existing) {
            mapped.value_ptr.* = @intCast(b.images.items.len);
            try b.images.append(c.a, .{ .uri = uri });
        }
        b.image_ready[i] = true;
        return mapped.value_ptr.*;
    }

    fn fail(b: *Baker, comptime f: []const u8, args: anytype) kinds.Error {
        return b.c.fail(f, args);
    }

    fn warn(b: *Baker, comptime f: []const u8, args: anytype) kinds.Error!void {
        b.c.diags.warn(b.c.asset.path, f, args);
        b.notes.writer.print("{s}: warning: " ++ f ++ "\n", .{b.c.asset.path} ++ args) catch return error.OutOfMemory;
    }

    // --- file level ------------------------------------------------------------------------------------------------

    fn checkExtensions(b: *Baker) kinds.Error!void {
        const d = b.data;
        var i: usize = 0;
        while (i < d.extensions_required_count) : (i += 1) {
            const name = cstr(d.extensions_required[i]);
            if (!isSupportedRequired(name)) return b.fail("requires the glTF extension {s}, which is not supported (supported: KHR_mesh_quantization, KHR_materials_emissive_strength)", .{name});
        }
    }

    /// External buffers are read through the asset root (so they are reported as dependencies and a missing one is a
    /// diagnostic, not a crash); the binary chunk of a `.glb` and base64 data URIs are decoded by cgltf.
    fn loadBuffers(b: *Baker) kinds.Error!void {
        const d = b.data;
        const base = std.fs.path.dirnamePosix(b.c.asset.path) orelse "";
        var i: usize = 0;
        while (i < d.buffers_count) : (i += 1) {
            const buf = &d.buffers[i];
            if (buf.data != null or buf.uri == null) continue;
            if (std.mem.startsWith(u8, cstr(buf.uri), "data:")) continue;
            _ = gltf.cgltf_decode_uri(buf.uri);
            const path = try b.resolve(base, cstr(buf.uri));
            const file = try alignedCopy(b.c.a, try b.readInRoot(path));
            if (file.len < buf.size) return b.fail("buffer '{s}' is {d} bytes, the file says {d}", .{ path, file.len, buf.size });
            buf.data = file.ptr;
            // data_free_method stays none: the bytes belong to the bake's arena.
            try b.deps.append(b.c.a, path);
        }
        var options = std.mem.zeroes(gltf.cgltf_options);
        const r = gltf.cgltf_load_buffers(&options, d, null);
        if (r != gltf.cgltf_result_success) return b.fail("cannot load the glTF buffers: {s}", .{resultText(r)});
        // A GLB's BIN chunk sits at 28 + the JSON chunk length (a multiple of 4 only if the exporter padded as the spec
        // says), inside the file copy; any buffer that does not start 16-aligned gets an aligned copy of its own.
        i = 0;
        while (i < d.buffers_count) : (i += 1) {
            const buf = &d.buffers[i];
            if (buf.data == null or @intFromPtr(buf.data) % 16 == 0) continue;
            // Only bytes that are not cgltf's own can be swapped (a malloc'd data-URI buffer is aligned anyway).
            if (buf.data_free_method != gltf.cgltf_data_free_method_none) return b.fail("glTF buffer {d} is not 16-byte aligned", .{i});
            const src: [*]const u8 = @ptrCast(buf.data);
            const copy = try alignedCopy(b.c.a, src[0..buf.size]);
            buf.data = copy.ptr;
        }
    }

    /// glTF requires every accessor's byte offset and stride to be a multiple of its component size, and cgltf trusts that
    /// (it dereferences `u16*`/`f32*`; a misaligned file would trap). Offsets are relative to a buffer that this baker
    /// loads at a 16-byte-aligned address, so the final address is aligned exactly when the offset is.
    fn checkAccessorAlignment(b: *Baker) kinds.Error!void {
        const d = b.data;
        var i: usize = 0;
        while (i < d.accessors_count) : (i += 1) {
            const a = &d.accessors[i];
            if (a.buffer_view != null) {
                try b.alignedAt(i, "data", a.buffer_view.*.buffer, a.buffer_view.*.offset, a.offset, gltf.cgltf_component_size(a.component_type), a.stride);
            }
            if (a.is_sparse != 0) {
                const sp = &a.sparse;
                if (sp.indices_buffer_view != null) try b.alignedAt(i, "sparse indices", sp.indices_buffer_view.*.buffer, sp.indices_buffer_view.*.offset, sp.indices_byte_offset, gltf.cgltf_component_size(sp.indices_component_type), 0);
                if (sp.values_buffer_view != null) try b.alignedAt(i, "sparse values", sp.values_buffer_view.*.buffer, sp.values_buffer_view.*.offset, sp.values_byte_offset, gltf.cgltf_component_size(a.component_type), 0);
            }
        }
    }

    fn alignedAt(b: *Baker, acc: usize, what: []const u8, buf: [*c]const gltf.cgltf_buffer, view_off: usize, off: usize, comp: usize, stride: usize) kinds.Error!void {
        const total = std.math.add(usize, view_off, off) catch return b.fail("accessor {d}: the {s} offset overflows", .{ acc, what });
        // The real address, not only the offset: a buffer is 16-aligned after loadBuffers, and this is the backstop.
        const base: usize = if (buf != null and buf.*.data != null) @intFromPtr(buf.*.data) else 0;
        if (comp > 1 and ((base +% total) % comp != 0 or stride % comp != 0)) {
            return b.fail("accessor {d}: the {s} start at byte {d} of its buffer with stride {d}, which is not a multiple of the component size ({d}); glTF requires aligned accessors", .{ acc, what, total, stride, comp });
        }
    }

    /// Features the baker drops, announced once per file.
    fn warnFile(b: *Baker) kinds.Error!void {
        const d = b.data;
        var i: usize = 0;
        while (i < d.extensions_used_count) : (i += 1) {
            if (std.mem.eql(u8, cstr(d.extensions_used[i]), "KHR_texture_transform")) {
                try b.warn("KHR_texture_transform is ignored: texture coordinates are used unchanged", .{});
                break;
            }
        }
    }

    /// Reads a file that a glTF names. A symbolic link that leaves the asset root is refused: a shared or downloaded
    /// asset folder must not be able to pull other files of the machine into a pack.
    fn readInRoot(b: *Baker, path: []const u8) kinds.Error![]u8 {
        try b.checkInRoot(path);
        return b.c.readFile(path);
    }

    fn checkInRoot(b: *Baker, path: []const u8) kinds.Error!void {
        const c = b.c;
        const real = c.root.realPathFileAlloc(c.io, path, c.a) catch |e| return b.fail("cannot resolve '{s}': {s}", .{ path, @errorName(e) });
        const root_real = c.root.realPathFileAlloc(c.io, ".", c.a) catch |e| return b.fail("cannot resolve the asset root: {s}", .{@errorName(e)});
        const inside = std.mem.startsWith(u8, real, root_real) and real.len > root_real.len and
            (real[root_real.len] == '/' or root_real[root_real.len - 1] == '/');
        if (!inside) return b.fail("'{s}' is a link to a file outside the asset root", .{path});
    }

    /// `dir/uri` as a normalized project path. Refuses absolute paths, URLs and paths that leave the asset root.
    fn resolve(b: *Baker, dir: []const u8, uri: []const u8) kinds.Error![]const u8 {
        if (uri.len == 0 or uri[0] == '/' or std.mem.indexOfAny(u8, uri, ":\\") != null) return b.fail("'{s}' is not a relative file path inside the asset root", .{uri});
        var parts: std.ArrayList([]const u8) = .empty;
        var dirs = std.mem.splitScalar(u8, dir, '/');
        while (dirs.next()) |p| if (p.len != 0) try parts.append(b.c.a, p);
        var it = std.mem.splitScalar(u8, uri, '/');
        while (it.next()) |p| {
            if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
            if (std.mem.eql(u8, p, "..")) {
                if (parts.pop() == null) return b.fail("'{s}' leaves the asset root", .{uri});
            } else try parts.append(b.c.a, p);
        }
        if (parts.items.len == 0) return b.fail("'{s}' names no file", .{uri});
        return std.mem.join(b.c.a, "/", parts.items);
    }

    // --- nodes -----------------------------------------------------------------------------------------------------

    /// The default scene (else the first, else every root node) in depth-first order, parents before children.
    fn flattenNodes(b: *Baker) kinds.Error!void {
        const d = b.data;
        b.mesh_map = try b.c.a.alloc(u32, d.meshes_count);
        @memset(b.mesh_map, no_index);
        b.material_map = try b.c.a.alloc(u32, d.materials_count);
        @memset(b.material_map, no_index);
        b.node_map = try b.c.a.alloc(u32, d.nodes_count);
        @memset(b.node_map, no_index);
        b.skin_map = try b.c.a.alloc(u32, d.skins_count);
        @memset(b.skin_map, no_index);

        var roots: std.ArrayList([*c]gltf.cgltf_node) = .empty;
        const scene: [*c]gltf.cgltf_scene = if (d.scene != null) d.scene else if (d.scenes_count > 0) &d.scenes[0] else null;
        if (scene != null) {
            var i: usize = 0;
            while (i < scene.*.nodes_count) : (i += 1) try roots.append(b.c.a, scene.*.nodes[i]);
        } else {
            var i: usize = 0;
            while (i < d.nodes_count) : (i += 1) if (d.nodes[i].parent == null) try roots.append(b.c.a, &d.nodes[i]);
        }

        const Frame = struct { node: [*c]gltf.cgltf_node, parent: ?u32 };
        var stack: std.ArrayList(Frame) = .empty;
        var r = roots.items.len;
        while (r > 0) {
            r -= 1;
            try stack.append(b.c.a, .{ .node = roots.items[r], .parent = null });
        }
        while (stack.pop()) |fr| {
            const n = fr.node;
            const out_index: u32 = @intCast(b.nodes.items.len);
            const node_gi = (@intFromPtr(n) - @intFromPtr(d.nodes)) / @sizeOf(gltf.cgltf_node);
            b.node_map[node_gi] = out_index;
            var node: write.NodeIn = .{ .parent = fr.parent, .name = try b.c.a.dupe(u8, cstr(n.*.name)) };
            try b.nodeTransform(n, &node);
            if (n.*.mesh != null) {
                const gi = (@intFromPtr(n.*.mesh) - @intFromPtr(d.meshes)) / @sizeOf(gltf.cgltf_mesh);
                if (b.mesh_map[gi] == no_index) {
                    b.mesh_map[gi] = @intCast(b.mesh_order.items.len);
                    try b.mesh_order.append(b.c.a, gi);
                    try b.mesh_skin.append(b.c.a, null);
                    try b.mesh_plain.append(b.c.a, false);
                }
                node.mesh = b.mesh_map[gi];
                const mi: usize = node.mesh.?;
                if (n.*.skin != null) {
                    const sgi = (@intFromPtr(n.*.skin) - @intFromPtr(d.skins)) / @sizeOf(gltf.cgltf_skin);
                    if (b.skin_map[sgi] == no_index) {
                        b.skin_map[sgi] = @intCast(b.skin_order.items.len);
                        try b.skin_order.append(b.c.a, sgi);
                    }
                    const os = b.skin_map[sgi];
                    if (b.mesh_plain.items[mi] or (b.mesh_skin.items[mi] != null and b.mesh_skin.items[mi].? != os)) {
                        return b.fail("mesh '{s}' is used by nodes with different skins, or by both skinned and unskinned nodes; the baker needs one skin per mesh (duplicate the mesh in the source)", .{cstr(d.meshes[gi].name)});
                    }
                    b.mesh_skin.items[mi] = os;
                    node.skin = os;
                } else {
                    if (b.mesh_skin.items[mi] != null) {
                        return b.fail("mesh '{s}' is used by nodes with different skins, or by both skinned and unskinned nodes; the baker needs one skin per mesh (duplicate the mesh in the source)", .{cstr(d.meshes[gi].name)});
                    }
                    b.mesh_plain.items[mi] = true;
                }
            }
            try b.nodes.append(b.c.a, node);
            var k = n.*.children_count;
            while (k > 0) {
                k -= 1;
                try stack.append(b.c.a, .{ .node = n.*.children[k], .parent = out_index });
            }
        }
    }

    fn nodeTransform(b: *Baker, n: [*c]gltf.cgltf_node, out: *write.NodeIn) kinds.Error!void {
        if (n.*.has_matrix != 0) {
            const m = n.*.matrix;
            out.translation = .{ m[12], m[13], m[14] };
            var sx = len3(m[0], m[1], m[2]);
            const sy = len3(m[4], m[5], m[6]);
            const sz = len3(m[8], m[9], m[10]);
            if (!(sx > 0 and sy > 0 and sz > 0) or !std.math.isFinite(sx + sy + sz)) return b.fail("node '{s}' has a singular matrix", .{cstr(n.*.name)});
            // Only translation * rotation * scale fits a node: shear (non-orthogonal columns) and a projective last row cannot
            // be represented, and baking them silently would change the shape.
            const dots = [3]f32{
                (m[0] * m[4] + m[1] * m[5] + m[2] * m[6]) / (sx * sy),
                (m[0] * m[8] + m[1] * m[9] + m[2] * m[10]) / (sx * sz),
                (m[4] * m[8] + m[5] * m[9] + m[6] * m[10]) / (sy * sz),
            };
            for (dots) |dp| if (!(@abs(dp) < 1e-3)) return b.fail("node '{s}' has a matrix with shear; only translation, rotation and scale are supported (apply the shear in the exporter)", .{cstr(n.*.name)});
            if (m[3] != 0 or m[7] != 0 or m[11] != 0 or m[15] != 1) return b.fail("node '{s}' has a matrix with a projective last row; the last row must be 0 0 0 1", .{cstr(n.*.name)});
            // A mirroring matrix is a rotation with one negative scale axis.
            const det = m[0] * (m[5] * m[10] - m[6] * m[9]) - m[4] * (m[1] * m[10] - m[2] * m[9]) + m[8] * (m[1] * m[6] - m[2] * m[5]);
            if (det < 0) sx = -sx;
            out.scale = .{ sx, sy, sz };
            const r = [9]f32{ m[0] / sx, m[1] / sx, m[2] / sx, m[4] / sy, m[5] / sy, m[6] / sy, m[8] / sz, m[9] / sz, m[10] / sz };
            out.rotation = quatFromColumns(r);
        } else {
            if (n.*.has_translation != 0) out.translation = n.*.translation;
            if (n.*.has_scale != 0) out.scale = n.*.scale;
            if (n.*.has_rotation != 0) out.rotation = normalizeQuat(n.*.rotation);
        }
        for (out.translation ++ out.scale ++ out.rotation) |x| if (!std.math.isFinite(x)) return b.fail("node '{s}' has a non-finite transform", .{cstr(n.*.name)});
    }

    // --- meshes ----------------------------------------------------------------------------------------------------

    /// The skin tables of the skins that skinned nodes use: joints (as output nodes) and inverse bind matrices.
    fn bakeSkins(b: *Baker) kinds.Error!void {
        const d = b.data;
        const a = b.c.a;
        if (b.skin_order.items.len > gkan.max_skeletons) return b.fail("the file has {d} skinned skins; the limit is {d}", .{ b.skin_order.items.len, gkan.max_skeletons });
        for (b.skin_order.items) |gi| {
            const sk: *gltf.cgltf_skin = @ptrCast(&d.skins[gi]);
            const sname = cstr(sk.name);
            const n = sk.joints_count;
            if (n == 0 or n > fmt_.max_skin_joints) return b.fail("skin '{s}' has {d} joints; the limit is {d}", .{ sname, n, fmt_.max_skin_joints });
            var ibm: ?[]f32 = null;
            if (sk.inverse_bind_matrices != null) {
                const acc = sk.inverse_bind_matrices;
                if (acc.*.type != gltf.cgltf_type_mat4 or acc.*.count != n) return b.fail("skin '{s}': inverseBindMatrices must be {d} mat4 elements", .{ sname, n });
                const buf = try a.alloc(f32, n * 16);
                if (gltf.cgltf_accessor_unpack_floats(acc, buf.ptr, buf.len) != buf.len) return b.fail("skin '{s}': the inverse bind matrices could not be read", .{sname});
                for (buf) |x| if (!std.math.isFinite(x)) return b.fail("skin '{s}' has a non-finite inverse bind matrix", .{sname});
                ibm = buf;
            }
            const joints = try a.alloc(write.SkinJointIn, n);
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            for (joints, 0..) |*j, i| {
                const jn = sk.joints[i];
                const ngi = (@intFromPtr(jn) - @intFromPtr(d.nodes)) / @sizeOf(gltf.cgltf_node);
                const on = b.node_map[ngi];
                if (on == no_index) return b.fail("skin '{s}': joint '{s}' is not part of the exported scene", .{ sname, cstr(jn.*.name) });
                if ((try seen.getOrPut(a, on)).found_existing) return b.fail("skin '{s}' lists joint '{s}' twice", .{ sname, cstr(jn.*.name) });
                j.* = .{ .node = on, .name = try a.dupe(u8, cstr(jn.*.name)), .ibm = if (ibm) |buf| buf[i * 16 ..][0..16].* else .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };
            }
            try b.skins.append(a, .{ .name = try a.dupe(u8, sname), .joints = joints });
        }
    }

    fn bakeAnimations(b: *Baker, s: settings.Mesh, parsed: mesh.Mesh) kinds.Error![]const u8 {
        const a = b.c.a;
        const sink: anim_bake.Sink = .{ .c = b.c, .notes = &b.notes };
        const used = try a.alloc(bool, b.data.animations_count);
        @memset(used, false);
        const opt: anim_bake.AnimationSettings = .{
            .optimize = s.anim_optimize,
            .tolerance = s.anim_tolerance,
            .distance = s.anim_distance,
            .rate = s.anim_rate,
            .additive = s.anim_additive,
        };
        const skeletons = try a.alloc(gkan.SkeletonIn, b.skins.items.len);
        for (b.skins.items, skeletons, 0..) |skin, *out, si| {
            const skel = try anim_bake.bakeSkeleton(sink, b.nodes.items, skin);
            const clips = try anim_bake.bakeAnimations(sink, b.data, b.node_map, skel, opt, used);
            out.* = .{
                .name = if (skin.name.len != 0) skin.name else try std.fmt.allocPrint(a, "skin{d}", .{si}),
                .skin = @intCast(si),
                .skin_hash = parsed.skin(@intCast(si)).hash,
                .joint_count = skel.joint_count,
                .skin_to_joint = skel.skin_to_joint,
                .payload = skel.payload,
                .animations = clips,
            };
        }
        for (s.anim_additive) |want| {
            var found = false;
            for (b.data.animations[0..b.data.animations_count], 0..) |an, i| {
                const nm: []const u8 = if (an.name != null and cstr(an.name).len != 0) cstr(an.name) else try std.fmt.allocPrint(a, "animation{d}", .{i});
                if (std.mem.eql(u8, nm, want)) found = true;
            }
            if (!found) try b.warn("anim_additive names '{s}', but the file has no animation of that name", .{want});
        }
        for (used, 0..) |u, i| if (!u and b.animationHasChannels(i)) {
            try b.warn("animation '{s}' drives no joint of a baked skin and is ignored", .{cstr(b.data.animations[i].name)});
        };
        return gkan.build(a, .{ .skeletons = skeletons }) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => b.fail("the baked animation container is larger than 4 GiB", .{}),
            error.InvalidDescription => b.fail("internal error: invalid animation container description", .{}),
        };
    }

    fn animationHasChannels(b: *Baker, i: usize) bool {
        return b.data.animations[i].channels_count > 0;
    }

    fn bakeMeshes(b: *Baker) kinds.Error!void {
        for (b.mesh_order.items, 0..) |gi, mi| {
            const m: *gltf.cgltf_mesh = @ptrCast(&b.data.meshes[gi]);
            const first: u32 = @intCast(b.prims.items.len);
            var p: usize = 0;
            while (p < m.primitives_count) : (p += 1) {
                try b.bakePrimitive(m, @ptrCast(&m.primitives[p]), p, b.mesh_skin.items[mi]);
            }
            try b.meshes.append(b.c.a, .{
                .name = try b.c.a.dupe(u8, cstr(m.name)),
                .first_primitive = first,
                .primitive_count = @intCast(b.prims.items.len - first),
            });
        }
    }

    fn bakePrimitive(b: *Baker, m: *gltf.cgltf_mesh, p: *gltf.cgltf_primitive, pi: usize, skin: ?u32) kinds.Error!void {
        const c = b.c;
        const a = c.a;
        const mname = cstr(m.name);
        if (p.type != gltf.cgltf_primitive_type_triangles) return b.fail("mesh '{s}' primitive {d}: only triangle lists are supported", .{ mname, pi });
        if (p.has_draco_mesh_compression != 0) return b.fail("mesh '{s}' primitive {d}: Draco compression is not supported", .{ mname, pi });
        if (p.targets_count > 0 and !b.warned_targets) {
            b.warned_targets = true;
            try b.warn("morph targets are ignored", .{});
        }

        var pos_acc: [*c]const gltf.cgltf_accessor = null;
        var nrm_acc: [*c]const gltf.cgltf_accessor = null;
        var tan_acc: [*c]const gltf.cgltf_accessor = null;
        var uv_acc: [*c]const gltf.cgltf_accessor = null;
        var col_acc: [*c]const gltf.cgltf_accessor = null;
        var joints_acc: [*c]const gltf.cgltf_accessor = null;
        var weights_acc: [*c]const gltf.cgltf_accessor = null;
        var ai: usize = 0;
        while (ai < p.attributes_count) : (ai += 1) {
            const at = &p.attributes[ai];
            switch (at.type) {
                gltf.cgltf_attribute_type_position => pos_acc = at.data,
                gltf.cgltf_attribute_type_normal => nrm_acc = at.data,
                gltf.cgltf_attribute_type_tangent => tan_acc = at.data,
                gltf.cgltf_attribute_type_texcoord => {
                    if (at.index == 0) uv_acc = at.data else if (!b.warned_uv1) {
                        b.warned_uv1 = true;
                        try b.warn("texture coordinate sets after TEXCOORD_0 are ignored", .{});
                    }
                },
                gltf.cgltf_attribute_type_color => {
                    if (at.index == 0) col_acc = at.data else if (!b.warned_color1) {
                        b.warned_color1 = true;
                        try b.warn("colour sets after COLOR_0 are ignored", .{});
                    }
                },
                gltf.cgltf_attribute_type_joints => {
                    if (at.index == 0) joints_acc = at.data else if (!b.warned_joints1) {
                        b.warned_joints1 = true;
                        try b.warn("JOINTS_1 and WEIGHTS_1 are ignored: at most four influences per vertex are baked", .{});
                    }
                },
                gltf.cgltf_attribute_type_weights => if (at.index == 0) {
                    weights_acc = at.data;
                },
                else => {},
            }
        }
        if (pos_acc == null) return b.fail("mesh '{s}' primitive {d} has no POSITION", .{ mname, pi });
        const vcount: usize = pos_acc.*.count;
        if (vcount == 0) return b.fail("mesh '{s}' primitive {d} has no vertices", .{ mname, pi });
        if (pos_acc.*.buffer_view == null) return b.fail("mesh '{s}' primitive {d}: POSITION has no bufferView", .{ mname, pi });
        if (p.indices != null and p.indices.*.buffer_view == null) return b.fail("mesh '{s}' primitive {d}: the indices have no bufferView", .{ mname, pi });
        const icount: usize = if (p.indices != null) p.indices.*.count else vcount;
        if (vcount > max_elements or icount > max_elements) return b.fail("mesh '{s}' primitive {d} has {d} vertices and {d} indices; the limit is {d} of each", .{ mname, pi, vcount, icount, max_elements });
        try b.expectAccessor(pos_acc, gltf.cgltf_type_vec3, "POSITION", mname, vcount);
        if (nrm_acc != null) try b.expectAccessor(nrm_acc, gltf.cgltf_type_vec3, "NORMAL", mname, vcount);
        if (tan_acc != null) try b.expectAccessor(tan_acc, gltf.cgltf_type_vec4, "TANGENT", mname, vcount);
        if (uv_acc != null) try b.expectAccessor(uv_acc, gltf.cgltf_type_vec2, "TEXCOORD_0", mname, vcount);
        var col_comps: usize = 0;
        if (col_acc != null) {
            col_comps = gltf.cgltf_num_components(col_acc.*.type);
            if (col_comps != 3 and col_comps != 4) return b.fail("mesh '{s}': COLOR_0 must be a vec3 or vec4", .{mname});
            if (col_acc.*.count != vcount) return b.fail("mesh '{s}': COLOR_0 has {d} elements, POSITION {d}", .{ mname, col_acc.*.count, vcount });
        }

        var skin_vertices: []u8 = &.{};
        var skin_stride: usize = 0;
        if (skin) |si| {
            if (joints_acc == null or weights_acc == null) return b.fail("mesh '{s}' primitive {d} is skinned but has no JOINTS_0 and WEIGHTS_0", .{ mname, pi });
            try b.expectAccessor(joints_acc, gltf.cgltf_type_vec4, "JOINTS_0", mname, vcount);
            try b.expectAccessor(weights_acc, gltf.cgltf_type_vec4, "WEIGHTS_0", mname, vcount);
            if (joints_acc.*.component_type != gltf.cgltf_component_type_r_8u and joints_acc.*.component_type != gltf.cgltf_component_type_r_16u) {
                return b.fail("mesh '{s}': JOINTS_0 must be unsigned byte or unsigned short", .{mname});
            }
            const joint_count: u32 = @intCast(b.skins.items[si].joints.len);
            const wide = fmt_.skinIsWide(joint_count);
            skin_stride = fmt_.skinVertexStride(wide);
            skin_vertices = try b.packSkin(joints_acc, weights_acc, vcount, joint_count, wide, mname, pi);
        } else if (joints_acc != null or weights_acc != null) {
            if (!b.warned_unskinned_joints) {
                b.warned_unskinned_joints = true;
                try b.warn("mesh '{s}' has JOINTS_0 or WEIGHTS_0 but no node skins it; the joints are ignored", .{mname});
            }
        }

        const pos = try b.unpack(pos_acc, 3, mname);
        for (pos) |x| if (!std.math.isFinite(x)) return b.fail("mesh '{s}' primitive {d} has a non-finite position", .{ mname, pi });
        const nrm_v: ?[]f32 = if (nrm_acc != null) try b.unpack(nrm_acc, 3, mname) else null;
        const tan_v: ?[]f32 = if (tan_acc != null) try b.unpack(tan_acc, 4, mname) else null;
        const uv_v: ?[]f32 = if (uv_acc != null) try b.unpack(uv_acc, 2, mname) else null;
        const col_v: ?[]f32 = if (col_acc != null) try b.unpack(col_acc, col_comps, mname) else null;
        if (uv_v) |u| for (u) |x| if (!std.math.isFinite(x)) return b.fail("mesh '{s}' primitive {d} has a non-finite texture coordinate", .{ mname, pi });
        if (col_v) |cv| for (cv) |x| if (!std.math.isFinite(x)) return b.fail("mesh '{s}' primitive {d} has a non-finite vertex colour", .{ mname, pi });

        // Source indices.
        if (icount == 0 or icount % 3 != 0) return b.fail("mesh '{s}' primitive {d}: {d} indices is not a whole number of triangles", .{ mname, pi, icount });
        const src_idx = try a.alloc(u32, icount);
        for (src_idx, 0..) |*ix, k| {
            const v: usize = if (p.indices != null) gltf.cgltf_accessor_read_index(p.indices, k) else k;
            if (v >= vcount) return b.fail("mesh '{s}' primitive {d}: index {d} is out of range", .{ mname, pi, v });
            ix.* = @intCast(v);
        }

        // Per-corner streams: the primitive is expanded so normals and tangents may differ at every corner, then
        // meshoptimizer rebuilds the index buffer from the packed vertices.
        const n = icount;
        const cpos = try a.alloc(f32, n * 3);
        const cnrm = try a.alloc(f32, n * 3);
        const cuv = try a.alloc(f32, n * 2);
        for (src_idx, 0..) |v, k| {
            @memcpy(cpos[k * 3 ..][0..3], pos[v * 3 ..][0..3]);
            if (uv_v) |u| @memcpy(cuv[k * 2 ..][0..2], u[v * 2 ..][0..2]) else {
                cuv[k * 2] = 0;
                cuv[k * 2 + 1] = 0;
            }
        }
        var flags: u32 = 0;
        // Flat: no normal or tangent is read, so the corners merge on position, UV, colour and skin. A normal map needs the tangent frame.
        var flat = b.flat;
        if (flat and p.material != null and p.material.*.normal_texture.texture != null) {
            flat = false;
            if (!b.warned_flat_normal_map) {
                b.warned_flat_normal_map = true;
                try b.warn("flat is ignored on primitives whose material has a normal map", .{});
            }
        }
        if (flat) flags |= fmt_.prim_flat_normals;
        if (uv_v != null) flags |= fmt_.prim_has_uv;
        if (col_v != null) flags |= fmt_.prim_has_color;
        const ctan = try a.alloc(f32, n * 4);
        if (flat) {
            for (0..n) |k| {
                ctan[k * 4 ..][0..4].* = .{ 1, 0, 0, 1 };
                cnrm[k * 3 ..][0..3].* = .{ 0, 1, 0 };
            }
        } else {
            if (nrm_v) |nv| {
                for (src_idx, 0..) |v, k| {
                    const x = nv[v * 3 ..][0..3].*;
                    cnrm[k * 3 ..][0..3].* = normalized3(x) orelse .{ 0, 1, 0 };
                }
            } else {
                flags |= fmt_.prim_generated_normals;
                var t: usize = 0;
                while (t < n / 3) : (t += 1) {
                    const f = faceNormal(cpos[t * 9 ..][0..9]);
                    for (0..3) |k| cnrm[(t * 3 + k) * 3 ..][0..3].* = f;
                }
            }
                if (tan_v != null and nrm_v != null) {
                const tv = tan_v.?;
                for (src_idx, 0..) |v, k| {
                    const t3 = normalized3(tv[v * 4 ..][0..3].*) orelse tangentFromNormal(cnrm[k * 3 ..][0..3].*);
                    ctan[k * 4 ..][0..3].* = t3;
                    ctan[k * 4 + 3] = if (tv[v * 4 + 3] < 0) -1 else 1;
                }
            } else {
                flags |= fmt_.prim_generated_tangents;
                if (uv_v != null) {
                    // MikkTSpace-compatible, as the glTF specification asks for missing tangents.
                    mo.meshopt_generateTangents(ctan.ptr, null, n, cpos.ptr, n, 12, cnrm.ptr, 12, cuv.ptr, 8, mo.meshopt_TangentCompatible);
                    // meshoptimizer takes the bitangent along +V; glTF's normal maps have green along -V (the image's top),
                    // and the sign is defined for B = cross(N, T) * w. Flip w, as three.js does for generated tangents.
                    for (0..n) |k| ctan[k * 4 + 3] = -ctan[k * 4 + 3];
                } else {
                    for (0..n) |k| {
                        ctan[k * 4 ..][0..3].* = tangentFromNormal(cnrm[k * 3 ..][0..3].*);
                        ctan[k * 4 + 3] = 1;
                    }
                }
                for (0..n) |k| {
                    const t3 = ctan[k * 4 ..][0..3].*;
                    const ok = std.math.isFinite(t3[0] + t3[1] + t3[2]) and (t3[0] != 0 or t3[1] != 0 or t3[2] != 0);
                    if (!ok) ctan[k * 4 ..][0..3].* = tangentFromNormal(cnrm[k * 3 ..][0..3].*);
                    ctan[k * 4 + 3] = if (ctan[k * 4 + 3] < 0) -1 else 1;
                }
            }
        }

        // Pack: 40 bytes per corner (format.vertex_stride), then a skinned primitive's skin bytes. The skin stream travels with
        // its vertex through deduplication and reordering as one interleaved record, then is split off again, so a static
        // mesh (stride 40, no skin bytes) takes exactly the path it always did.
        const cstride = fmt_.vertex_stride + skin_stride;
        const packed_corners = try a.alloc(u8, n * cstride);
        @memset(packed_corners, 0);
        for (0..n) |k| {
            if (skin_stride != 0) @memcpy(packed_corners[k * cstride + fmt_.vertex_stride ..][0..skin_stride], skin_vertices[src_idx[k] * skin_stride ..][0..skin_stride]);
            const v = packed_corners[k * cstride ..][0..fmt_.vertex_stride];
            for (0..3) |q| putF32(v, fmt_.vertex_position_offset + q * 4, cpos[k * 3 + q]);
            for (0..3) |q| putSnorm(v, fmt_.vertex_normal_offset + q * 2, cnrm[k * 3 + q]);
            for (0..3) |q| putSnorm(v, fmt_.vertex_tangent_offset + q * 2, ctan[k * 4 + q]);
            putSnorm(v, fmt_.vertex_tangent_offset + 6, ctan[k * 4 + 3]);
            putF32(v, fmt_.vertex_uv_offset, cuv[k * 2]);
            putF32(v, fmt_.vertex_uv_offset + 4, cuv[k * 2 + 1]);
            for (0..4) |q| {
                const x: f32 = if (col_v) |cv| (if (q < col_comps) cv[src_idx[k] * col_comps + q] else 1) else 1;
                v[fmt_.vertex_color_offset + q] = @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
            }
        }

        // Deduplicate to an indexed mesh, then reorder for the GPU.
        const remap = try a.alloc(u32, n);
        const unique = mo.meshopt_generateVertexRemap(remap.ptr, null, n, packed_corners.ptr, n, cstride);
        const idx = try a.alloc(u32, n);
        mo.meshopt_remapIndexBuffer(idx.ptr, null, n, remap.ptr);
        var verts = try a.alignedAlloc(u8, .@"4", unique * cstride);
        mo.meshopt_remapVertexBuffer(verts.ptr, packed_corners.ptr, n, cstride, remap.ptr);
        var vcount_out = unique;
        if (b.optimize) {
            mo.meshopt_optimizeVertexCache(idx.ptr, idx.ptr, n, vcount_out);
            // The position is the first three floats of each record, so the interleaved stride works as it is.
            mo.meshopt_optimizeOverdraw(idx.ptr, idx.ptr, n, @ptrCast(@alignCast(verts.ptr)), vcount_out, cstride, 1.05);
            const fetched = try a.alignedAlloc(u8, .@"4", verts.len);
            vcount_out = mo.meshopt_optimizeVertexFetch(fetched.ptr, idx.ptr, n, verts.ptr, vcount_out, cstride);
            verts = fetched[0 .. vcount_out * cstride];
        }
        var split_skin: []const u8 = &.{};
        if (skin_stride != 0) {
            const geo = try a.alignedAlloc(u8, .@"4", vcount_out * fmt_.vertex_stride);
            const sk = try a.alloc(u8, vcount_out * skin_stride);
            for (0..vcount_out) |k| {
                @memcpy(geo[k * fmt_.vertex_stride ..][0..fmt_.vertex_stride], verts[k * cstride ..][0..fmt_.vertex_stride]);
                @memcpy(sk[k * skin_stride ..][0..skin_stride], verts[k * cstride + fmt_.vertex_stride ..][0..skin_stride]);
            }
            verts = geo;
            split_skin = sk;
            flags |= fmt_.prim_skinned;
        }

        var out: write.PrimitiveIn = .{ .flags = flags, .vertices = verts, .indices = undefined, .skin = skin, .skin_vertices = split_skin };
        if (vcount_out <= 65535) {
            const small = try a.alloc(u16, n);
            for (small, idx) |*d, s| d.* = @intCast(s);
            out.indices = .{ .u16 = small };
        } else out.indices = .{ .u32 = idx };
        const masked = p.material != null and p.material.*.alpha_mode == gltf.cgltf_alpha_mode_mask;
        if (b.shadow_ratio > 0 and !masked) out.caster_indices = try casterIndices(a, idx, verts, vcount_out, split_skin, skin_stride, b.shadow_ratio, b.optimize);
        if (p.material != null) {
            const mi = (@intFromPtr(p.material) - @intFromPtr(b.data.materials)) / @sizeOf(gltf.cgltf_material);
            if (b.material_map[mi] == no_index) {
                b.material_map[mi] = @intCast(b.material_order.items.len);
                try b.material_order.append(a, mi);
            }
            out.material = b.material_map[mi];
        }
        try b.prims.append(a, out);
    }

    /// Skin vertex stream of one primitive: per vertex four joint indices and four weights, strongest first, renormalised to
    /// sum to 255 (8-bit) or 65535 (16-bit). Zero weights keep joint 0; a vertex with no weight binds fully to joint 0.
    fn packSkin(b: *Baker, jacc: [*c]const gltf.cgltf_accessor, wacc: [*c]const gltf.cgltf_accessor, vcount: usize, joint_count: u32, wide: bool, mname: []const u8, pi: usize) kinds.Error![]u8 {
        const stride = fmt_.skinVertexStride(wide);
        const out = try b.c.a.alloc(u8, vcount * stride);
        const w = try b.unpack(wacc, 4, mname);
        const total: u32 = if (wide) fmt_.skin_weight_sum_wide else fmt_.skin_weight_sum_narrow;
        for (0..vcount) |v| {
            var idx: [4]u32 = undefined;
            if (gltf.cgltf_accessor_read_uint(jacc, v, &idx, 4) == 0) return b.fail("mesh '{s}': JOINTS_0 could not be read", .{mname});
            var inf: [4]struct { j: u32, w: f32 } = undefined;
            var n: usize = 0;
            var sum: f32 = 0;
            for (0..4) |q| {
                const wq = w[v * 4 + q];
                if (!std.math.isFinite(wq) or wq < 0) return b.fail("mesh '{s}' primitive {d}: vertex {d} has a negative or non-finite joint weight", .{ mname, pi, v });
                if (wq == 0) continue;
                if (idx[q] >= joint_count) return b.fail("mesh '{s}' primitive {d}: vertex {d} uses joint {d}, but the skin has {d} joints", .{ mname, pi, v, idx[q], joint_count });
                inf[n] = .{ .j = idx[q], .w = wq };
                n += 1;
                sum += wq;
            }
            if (n == 0) {
                inf[0] = .{ .j = 0, .w = 1 };
                n = 1;
                sum = 1;
            }
            // Strongest first (stable): a fixed order makes equal vertices byte-equal for deduplication.
            var i: usize = 1;
            while (i < n) : (i += 1) {
                const x = inf[i];
                var k = i;
                while (k > 0 and inf[k - 1].w < x.w) : (k -= 1) inf[k] = inf[k - 1];
                inf[k] = x;
            }
            // Largest remainder: weights sum to exactly `total`.
            var q: [4]u32 = .{ 0, 0, 0, 0 };
            var frac: [4]f32 = .{ 0, 0, 0, 0 };
            var given: u32 = 0;
            for (0..n) |k| {
                const exact = inf[k].w / sum * @as(f32, @floatFromInt(total));
                q[k] = @intFromFloat(@floor(exact));
                frac[k] = exact - @floor(exact);
                given += q[k];
            }
            while (given < total) : (given += 1) {
                var best: usize = 0;
                for (1..n) |k| if (frac[k] > frac[best]) {
                    best = k;
                };
                q[best] += 1;
                frac[best] = -1;
            }
            const rec = out[v * stride ..][0..stride];
            @memset(rec, 0);
            for (0..n) |k| {
                if (wide) {
                    std.mem.writeInt(u16, rec[k * 2 ..][0..2], @intCast(inf[k].j), .little);
                    std.mem.writeInt(u16, rec[8 + k * 2 ..][0..2], @intCast(q[k]), .little);
                } else {
                    rec[k] = @intCast(inf[k].j);
                    rec[4 + k] = @intCast(q[k]);
                }
            }
        }
        return out;
    }

    fn expectAccessor(b: *Baker, acc: [*c]const gltf.cgltf_accessor, want: gltf.cgltf_type, name: []const u8, mname: []const u8, count: usize) kinds.Error!void {
        if (acc.*.type != want) return b.fail("mesh '{s}': {s} has the wrong element type", .{ mname, name });
        if (acc.*.count != count) return b.fail("mesh '{s}': {s} has {d} elements, POSITION {d}", .{ mname, name, acc.*.count, count });
    }

    fn unpack(b: *Baker, acc: [*c]const gltf.cgltf_accessor, comps: usize, mname: []const u8) kinds.Error![]f32 {
        const total = acc.*.count * comps;
        const out = try b.c.a.alloc(f32, total);
        const got = gltf.cgltf_accessor_unpack_floats(acc, out.ptr, total);
        if (got != total) return b.fail("mesh '{s}': an accessor could not be read", .{mname});
        return out;
    }

    // --- materials -------------------------------------------------------------------------------------------------

    fn bakeMaterials(b: *Baker) kinds.Error!void {
        for (b.material_order.items) |gi| try b.bakeMaterial(@ptrCast(&b.data.materials[gi]));
    }

    fn bakeMaterial(b: *Baker, m: *gltf.cgltf_material) kinds.Error!void {
        var out: write.MaterialIn = .{ .name = try b.c.a.dupe(u8, cstr(m.name)) };
        if (m.has_pbr_metallic_roughness != 0) {
            const pbr = &m.pbr_metallic_roughness;
            out.base_color = pbr.base_color_factor;
            out.metallic = pbr.metallic_factor;
            out.roughness = pbr.roughness_factor;
            try b.bindTexture(&out, .base_color, &pbr.base_color_texture, true);
            try b.bindTexture(&out, .metallic_roughness, &pbr.metallic_roughness_texture, false);
        }
        out.emissive = m.emissive_factor;
        if (m.has_emissive_strength != 0) for (&out.emissive) |*x| {
            x.* *= m.emissive_strength.emissive_strength;
        };
        // cgltf leaves the scale of an absent texture at zero; the glTF default is 1.
        out.normal_scale = if (m.normal_texture.texture != null) m.normal_texture.scale else 1;
        out.occlusion_strength = if (m.occlusion_texture.texture != null) m.occlusion_texture.scale else 1;
        try b.bindTexture(&out, .normal, &m.normal_texture, false);
        try b.bindTexture(&out, .occlusion, &m.occlusion_texture, false);
        try b.bindTexture(&out, .emissive, &m.emissive_texture, true);
        out.alpha_mode = switch (m.alpha_mode) {
            gltf.cgltf_alpha_mode_mask => .mask,
            gltf.cgltf_alpha_mode_blend => .blend,
            else => .@"opaque",
        };
        out.alpha_cutoff = m.alpha_cutoff;
        out.double_sided = m.double_sided != 0;
        for (out.base_color ++ out.emissive ++ [_]f32{ out.metallic, out.roughness, out.normal_scale, out.occlusion_strength, out.alpha_cutoff }) |x|
            if (!std.math.isFinite(x)) return b.fail("material '{s}' has a non-finite factor", .{cstr(m.name)});
        try b.materials.append(b.c.a, out);
    }

    fn bindTexture(b: *Baker, mat: *write.MaterialIn, slot: fmt_.Slot, view: *const gltf.cgltf_texture_view, srgb: bool) kinds.Error!void {
        const tex = view.texture orelse return;
        const mname = mat.name;
        if (view.texcoord != 0) return b.fail("material '{s}': a texture uses TEXCOORD_{d}; only TEXCOORD_0 is supported", .{ mname, view.texcoord });
        const img = tex.*.image orelse return b.fail("material '{s}': a texture has no PNG or JPEG image (basis and WebP textures are not supported)", .{mname});
        const image_index = gltf.cgltf_image_index(b.data, img);
        const image_index_in_mesh = try b.prepareImage(b.c, image_index, mname);
        var ref: write.TextureIn = .{ .image = image_index_in_mesh, .srgb = srgb };
        if (tex.*.sampler != null) {
            const sm = tex.*.sampler;
            ref.wrap_s = wrapOf(sm.*.wrap_s);
            ref.wrap_t = wrapOf(sm.*.wrap_t);
            if (sm.*.mag_filter == gltf.cgltf_filter_type_nearest) ref.filter = .nearest;
        }
        mat.textures[@backingInt(slot)] = ref;
    }
};

fn wrapOf(w: gltf.cgltf_wrap_mode) fmt_.Wrap {
    return switch (w) {
        gltf.cgltf_wrap_mode_clamp_to_edge => .clamp,
        gltf.cgltf_wrap_mode_mirrored_repeat => .mirror,
        else => .repeat,
    };
}

// --- maths ---------------------------------------------------------------------------------------------------------

fn len3(x: f32, y: f32, z: f32) f32 {
    return @sqrt(x * x + y * y + z * z);
}

fn normalized3(v: [3]f32) ?[3]f32 {
    const l = len3(v[0], v[1], v[2]);
    if (!(l > 1e-20) or !std.math.isFinite(l)) return null;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn faceNormal(p: *const [9]f32) [3]f32 {
    const e1 = [3]f32{ p[3] - p[0], p[4] - p[1], p[5] - p[2] };
    const e2 = [3]f32{ p[6] - p[0], p[7] - p[1], p[8] - p[2] };
    const cross = [3]f32{ e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
    return normalized3(cross) orelse .{ 0, 1, 0 };
}

/// Any unit vector perpendicular to `n` (Frisvad-style branch on the smallest axis).
fn tangentFromNormal(n: [3]f32) [3]f32 {
    const ax = @abs(n[0]);
    const ay = @abs(n[1]);
    const az = @abs(n[2]);
    const axis: [3]f32 = if (ax <= ay and ax <= az) .{ 1, 0, 0 } else if (ay <= az) .{ 0, 1, 0 } else .{ 0, 0, 1 };
    const d = axis[0] * n[0] + axis[1] * n[1] + axis[2] * n[2];
    const t = [3]f32{ axis[0] - n[0] * d, axis[1] - n[1] * d, axis[2] - n[2] * d };
    return normalized3(t) orelse .{ 1, 0, 0 };
}

fn normalizeQuat(q: [4]f32) [4]f32 {
    const l = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
    if (!(l > 1e-20) or !std.math.isFinite(l)) return .{ 0, 0, 0, 1 };
    return .{ q[0] / l, q[1] / l, q[2] / l, q[3] / l };
}

/// Quaternion of a rotation matrix given as three columns (column-major 3x3).
fn quatFromColumns(m: [9]f32) [4]f32 {
    const m00 = m[0];
    const m10 = m[1];
    const m20 = m[2];
    const m01 = m[3];
    const m11 = m[4];
    const m21 = m[5];
    const m02 = m[6];
    const m12 = m[7];
    const m22 = m[8];
    const trace = m00 + m11 + m22;
    var q: [4]f32 = undefined;
    if (trace > 0) {
        const s = @sqrt(trace + 1) * 2;
        q = .{ (m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25 * s };
    } else if (m00 > m11 and m00 > m22) {
        const s = @sqrt(1 + m00 - m11 - m22) * 2;
        q = .{ 0.25 * s, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s };
    } else if (m11 > m22) {
        const s = @sqrt(1 + m11 - m00 - m22) * 2;
        q = .{ (m01 + m10) / s, 0.25 * s, (m12 + m21) / s, (m02 - m20) / s };
    } else {
        const s = @sqrt(1 + m22 - m00 - m11) * 2;
        q = .{ (m02 + m20) / s, (m12 + m21) / s, 0.25 * s, (m10 - m01) / s };
    }
    return normalizeQuat(q);
}

fn putF32(v: []u8, off: usize, x: f32) void {
    std.mem.writeInt(u32, v[off..][0..4], @bitCast(x), .little);
}

fn putSnorm(v: []u8, off: usize, x: f32) void {
    const q: i16 = @intFromFloat(@round(std.math.clamp(x, -1, 1) * 32767));
    std.mem.writeInt(i16, v[off..][0..2], q, .little);
}
