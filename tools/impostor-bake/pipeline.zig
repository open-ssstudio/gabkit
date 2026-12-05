//! The model-to-atlas pipeline of `impostor-bake`: the asset baker in process, then the CPU rasteriser. `main.zig` is the command line around
//! it; the tests call it directly.
const std = @import("std");
const asset_bake = @import("gk_asset_bake");
const assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const bake = @import("bake.zig");
const image = @import("image.zig");
const Io = std.Io;

pub const ClipArg = struct { name: []const u8, frames: ?u32 = null, once: ?bool = null };

pub const Request = struct {
    model: []const u8,
    /// Names the set; default the model's file name.
    name: ?[]const u8 = null,
    clips: []const ClipArg = &.{},
    frames: u32 = 8,
    directions: u32 = 8,
    pitch_deg: f32 = 35,
    ppm: f32 = 24,
    scale: f32 = 1,
    /// Bake the normal texture (sprite frames need it too).
    normals: bool = true,
    emission: bake.Emission = .auto,
    alpha_cut: f32 = 0.25,
    supersample: u32 = 4,
    atlas_width: u32 = 1024,
    /// The rate the animation is sampled at: null is 30, or the model's own `.import.zon`.
    vat_fps: ?u32 = null,
    /// Scratch and cache directory.
    work: []const u8,
};

/// What the model's JSON says: whether it has a skin, and the files it names.
const ModelInfo = struct { skinned: bool, uris: []const []const u8 };

fn inspectModel(a: std.mem.Allocator, bytes: []const u8) !ModelInfo {
    var json: []const u8 = bytes;
    if (bytes.len >= 20 and std.mem.eql(u8, bytes[0..4], "glTF")) {
        const len = std.mem.readInt(u32, bytes[12..16], .little);
        if (bytes.len < 20 + len or !std.mem.eql(u8, bytes[16..20], "JSON")) return error.BadModel;
        json = bytes[20..][0..len];
    }
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return error.BadModel;
    if (root != .object) return error.BadModel;
    var uris: std.ArrayList([]const u8) = .empty;
    inline for (.{ "images", "buffers" }) |key| if (root.object.get(key)) |list| if (list == .array) for (list.array.items) |item| {
        if (item == .object) if (item.object.get("uri")) |u| if (u == .string and !std.mem.startsWith(u8, u.string, "data:")) try uris.append(a, std.Uri.percentDecodeInPlace(try a.dupe(u8, u.string)));
    };
    const skinned = if (root.object.get("skins")) |s| s == .array and s.array.items.len > 0 else false;
    return .{ .skinned = skinned, .uris = uris.items };
}

/// Clips that play once and hold their last pose, by name, when the author did not say.
fn playsOnce(name: []const u8) bool {
    for ([_][]const u8{ "attack", "hit", "death", "die", "dead", "hurt", "spawn" }) |p| {
        if (std.ascii.startsWithIgnoreCase(name, p)) return true;
    }
    return false;
}

fn runAssetBake(gpa: std.mem.Allocator, io: Io, src: []const u8, out: []const u8, cache: []const u8, log: *Io.Writer) !void {
    var err_buf: [4096]u8 = undefined;
    var e = Io.File.stderr().writer(io, &err_buf);
    const outcome = try asset_bake.run(gpa, io, .{ .source = src, .out = out, .cache = cache, .embed_mesh_images = true }, log, &e.interface);
    try e.interface.flush();
    if (outcome.status != .ok) return error.AssetBakeFailed;
}

fn readPack(a: std.mem.Allocator, io: Io, path: []const u8) ![]align(assets.alignment) u8 {
    const file = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), file.len);
    @memcpy(bytes, file);
    return bytes;
}

const UserVat = struct {
    vat: ?bool = null,
    vat_fps: ?u32 = null,
    vat_clips: ?[]const []const u8 = null,
    vat_once: ?[]const []const u8 = null,
};

fn listHas(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn writeList(w: *Io.Writer, names: []const []const u8) !void {
    try w.writeAll(".{");
    for (names, 0..) |n, k| try w.print("{s}\"{f}\"", .{ if (k > 0) ", " else "", std.zig.fmtString(n) });
    try w.writeAll("}");
}

/// The sidecar the asset baker reads. Without the model's own `.import.zon` it is generated from the request. With one, the model's settings
/// stay and the request only adds what they leave out; a setting the request names that the file sets differently is an error, never ignored.
/// `once` is the clips to hold: the request's explicit modes and, for a clip without one, the names that usually play once.
fn sidecarFor(a: std.mem.Allocator, user: ?[]const u8, skinned: bool, req: Request, once: []const []const u8) ![]const u8 {
    var w: Io.Writer.Allocating = .init(a);
    const out = &w.writer;
    const text = user orelse {
        if (!skinned) return ".{}\n";
        try out.print(".{{ .vat = true, .vat_fps = {d}", .{req.vat_fps orelse 30});
        if (req.clips.len > 0) {
            try out.writeAll(", .vat_clips = ");
            var names: std.ArrayList([]const u8) = .empty;
            for (req.clips) |c| try names.append(a, c.name);
            try writeList(out, names.items);
        }
        if (once.len > 0) {
            try out.writeAll(", .vat_once = ");
            try writeList(out, once);
        }
        try out.writeAll(" }\n");
        return w.written();
    };
    if (!skinned) return text;
    var diag: std.zon.parse.Diagnostics = undefined;
    const u = std.zon.parse.fromSlice(UserVat, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, text, 0), .diagnostics = &diag, .ignore_unknown_fields = true }) catch return error.BadSidecar;
    if (u.vat != null and !u.vat.?) return error.SidecarVatOff;
    if (u.vat_fps != null and req.vat_fps != null and u.vat_fps.? != req.vat_fps.?) return error.SidecarRateConflict;
    if (u.vat_clips) |list| for (req.clips) |c| if (!listHas(list, c.name)) return error.SidecarClipConflict;
    if (u.vat_once) |list| for (req.clips) |c| if (c.once) |want| if (want != listHas(list, c.name)) return error.SidecarModeConflict;

    // Insert the missing fields before the closing brace.
    const close = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.BadSidecar;
    const head = std.mem.trimEnd(u8, text[0..close], " \t\r\n");
    try out.writeAll(head);
    var comma = head.len > 0 and head[head.len - 1] != ',' and head[head.len - 1] != '{';
    if (u.vat == null) {
        try out.writeAll(if (comma) ", .vat = true" else " .vat = true");
        comma = true;
    }
    if (u.vat_fps == null and req.vat_fps != null) {
        try out.print("{s} .vat_fps = {d}", .{ if (comma) "," else "", req.vat_fps.? });
        comma = true;
    }
    if (u.vat_clips == null and req.clips.len > 0) {
        try out.writeAll(if (comma) ", .vat_clips = " else " .vat_clips = ");
        var names: std.ArrayList([]const u8) = .empty;
        for (req.clips) |c| try names.append(a, c.name);
        try writeList(out, names.items);
        comma = true;
    }
    if (u.vat_once == null and once.len > 0) {
        try out.writeAll(if (comma) ", .vat_once = " else " .vat_once = ");
        try writeList(out, once);
    }
    try out.writeAll(" }");
    try out.writeAll(text[close + 1 ..]);
    return w.written();
}

/// Bakes `req.model`. The result is owned by `gpa` (`Baked.deinit`); every scratch allocation goes to a private arena.
pub fn bakeModel(gpa: std.mem.Allocator, io: Io, req: Request) !bake.Baked {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cwd = Io.Dir.cwd();

    const model_file = std.fs.path.basename(req.model);
    const stem = model_file[0 .. std.mem.lastIndexOfScalar(u8, model_file, '.') orelse model_file.len];
    const src_dir = try std.fs.path.join(a, &.{ req.work, ".impostor-src" });
    const out_dir = try std.fs.path.join(a, &.{ req.work, "out" });
    const cache_dir = try std.fs.path.join(a, &.{ req.work, "cache" });

    const model_bytes = try cwd.readFileAlloc(io, req.model, a, .limited(1 << 30));
    const info = try inspectModel(a, model_bytes);

    // The asset root: the model, the files it names and its import settings. A model that names files above its own folder sits as deep in
    // the root as it needs, so every name stays inside the root.
    var depth: usize = 0;
    for (info.uris) |uri| {
        // Only plain relative names: they are copied into the work directory, so nothing may point out of it.
        if (uri.len == 0 or uri[0] == '/' or std.mem.indexOfScalar(u8, uri, '\\') != null or std.mem.indexOfScalar(u8, uri, ':') != null) return error.BadModel;
        var ups: usize = 0;
        var leading = true;
        var parts = std.mem.splitScalar(u8, uri, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) {
                if (!leading) return error.BadModel;
                ups += 1;
            } else leading = false;
        }
        depth = @max(depth, ups);
    }
    cwd.deleteTree(io, src_dir) catch {};
    var model_rel: []const u8 = "";
    for (0..depth) |_| model_rel = try std.fmt.allocPrint(a, "{s}d/", .{model_rel});
    const model_root = try std.fs.path.join(a, &.{ src_dir, model_rel });
    try cwd.createDirPath(io, model_root);
    const model_dir = std.fs.path.dirname(req.model) orelse ".";
    const asset_path = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ model_rel, stem, std.fs.path.extension(model_file) });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ src_dir, asset_path }), .data = model_bytes });
    for (info.uris) |uri| {
        const to = try std.fs.path.join(a, &.{ model_root, uri });
        const to_dir = std.fs.path.dirname(to) orelse model_root;
        try cwd.createDirPath(io, to_dir);
        const bytes = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ model_dir, uri }), a, .limited(1 << 30));
        try cwd.writeFile(io, .{ .sub_path = to, .data = bytes });
    }
    // glTF buffers are read by the mesh bake through the asset root; they are not assets themselves.
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ model_root, "folder.import.zon" }), .data = ".{ .ignore = .{\".bin\"} }\n" });
    for (info.uris) |uri| {
        const dir = std.fs.path.dirname(try std.fs.path.join(a, &.{ model_root, uri })) orelse continue;
        cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "folder.import.zon" }), .data = ".{ .ignore = .{\".bin\"} }\n" }) catch {};
    }
    const sidecar_path = try std.fmt.allocPrint(a, "{s}/{s}.import.zon", .{ src_dir, asset_path });
    const user_sidecar = cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.import.zon", .{req.model}), a, .limited(1 << 16)) catch null;

    var once_names: std.ArrayList([]const u8) = .empty;
    for (req.clips) |c| if (c.once orelse playsOnce(c.name)) try once_names.append(a, c.name);
    // Without clip names the model's own are only known after a first bake: the ones that should play once get their settings in a second.
    const stage_two = info.skinned and req.clips.len == 0;

    const asset_id = assets.idOfPath(asset_path);
    var log: Io.Writer.Allocating = .init(a);
    var pack_bytes: []align(assets.alignment) u8 = undefined;
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const sidecar = try sidecarFor(a, user_sidecar, info.skinned, req, once_names.items);
        try cwd.writeFile(io, .{ .sub_path = sidecar_path, .data = sidecar });
        try runAssetBake(gpa, io, src_dir, out_dir, cache_dir, &log.writer);
        pack_bytes = try readPack(a, io, try std.fs.path.join(a, &.{ out_dir, "main.gkpack" }));
        if (!stage_two or attempt > 0) break;
        const pack = try assets.Pack.parse(pack_bytes);
        const vat_asset = pack.findKind(assets.vatId(asset_id), .vat) orelse break;
        const vat = try gk_mesh.Vat.parse(vat_asset.payload);
        var ci: u32 = 0;
        while (ci < vat.clip_count) : (ci += 1) if (playsOnce(vat.clip(ci).name)) try once_names.append(a, vat.clip(ci).name);
        if (once_names.items.len == 0) break;
    }

    const pack = try assets.Pack.parse(pack_bytes);
    try pack.verify();
    const mesh_asset = pack.findKind(asset_id, .mesh) orelse return error.NoMesh;
    const mesh = try gk_mesh.Mesh.parse(mesh_asset.payload);
    const vat: ?gk_mesh.Vat = if (pack.findKind(assets.vatId(asset_id), .vat)) |v| try gk_mesh.Vat.parse(v.payload) else null;
    if (info.skinned and vat == null) return error.NoVat;

    // The model's textures, decoded. An image the bake dropped or that is not PNG or JPEG leaves its material untextured.
    const images = try a.alloc(?bake.Image, mesh.image_count);
    for (images, 0..) |*slot, i| {
        slot.* = null;
        const tex = pack.findKind(assets.idOfPath(mesh.image(@intCast(i)).uri), .texture) orelse continue;
        const parsed = assets.texture.parse(tex.payload) catch continue;
        if (parsed.header.format == .astc) continue;
        const dec = image.decode(a, parsed.image) catch continue;
        slot.* = .{ .width = dec.width, .height = dec.height, .rgba = dec.rgba };
    }

    const clips = try a.alloc(bake.ClipSpec, req.clips.len);
    for (req.clips, clips) |c, *out| out.* = .{ .name = c.name, .frames = c.frames orelse req.frames };
    return bake.bake(gpa, .{ .mesh = mesh, .vat = vat, .images = images }, .{
        .name = req.name orelse stem,
        .pitch = req.pitch_deg * std.math.pi / 180.0,
        .pixels_per_metre = req.ppm,
        .directions = req.directions,
        .scale = req.scale,
        .clips = clips,
        .default_frames = req.frames,
        .supersample = req.supersample,
        .atlas_width = req.atlas_width,
        .normals = req.normals,
        .emission = req.emission,
        .alpha_cut = req.alpha_cut,
    });
}
