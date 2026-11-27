//! Asset roots indexed for the browser and baked through gk_asset_bake on first use. Each root owns its
//! isolated output and cache under --cache, while source files remain in place.
const std = @import("std");
const host = @import("gk_host");
const bake = @import("gk_asset_bake");
const gk_assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const gk_anim3d = @import("gk_anim3d");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpu = host.gpu;
const Packed = struct {
    bytes: []align(gk_assets.alignment) u8,
    view: gk_assets.Pack,
};

pub const File = struct {
    /// Canonical absolute source path.
    path: []const u8,
    /// Path relative to the asset root, as gk_asset_bake names it.
    relative: []const u8,
    root: usize,
};

const Root = struct {
    path: []const u8,
    output: []const u8,
    cache: []const u8,
    packs: std.ArrayList(Packed) = .empty,
    baked: bool = false,
};

fn initRoot(a: Allocator, cache_dir: []const u8, canonical: []const u8) !Root {
    errdefer a.free(canonical);
    const hash = std.hash.Wyhash.hash(0, canonical);
    const sub = try std.fmt.allocPrint(a, "{s}/root-{x:0>16}", .{ cache_dir, hash });
    defer a.free(sub);
    const output = try std.fmt.allocPrint(a, "{s}/out", .{sub});
    errdefer a.free(output);
    const cache = try std.fmt.allocPrint(a, "{s}/bake-cache", .{sub});
    errdefer a.free(cache);
    return .{ .path = canonical, .output = output, .cache = cache };
}

const SharedTexture = struct { root: usize, id: gk_assets.Id, texture: gpu.Texture };

pub const Asset = struct {
    catalog: *Catalog,
    file_index: usize,
    mesh: gk_mesh.Mesh,
    handle: gpu.MeshId,
    rig: ?gk_anim3d.Rig = null,

    pub fn path(asset: *const Asset) []const u8 {
        return asset.catalog.files.items[asset.file_index].path;
    }

    pub fn relative(asset: *const Asset) []const u8 {
        return asset.catalog.files.items[asset.file_index].relative;
    }
};

pub const Catalog = struct {
    a: Allocator,
    io: Io,
    cache_dir: []const u8,
    roots: []Root,
    files: std.ArrayList(File) = .empty,
    /// Allocated to the final browser size up front, so opened Asset pointers never move.
    assets: []?Asset,
    textures: std.ArrayList(SharedTexture) = .empty,
    diagnostics: std.ArrayList([]const u8) = .empty,
    drawer: *gpu.Drawer = undefined,

    pub fn init(a: Allocator, io: Io, root_paths: []const []const u8, cache_dir: []const u8) !Catalog {
        const roots = try a.alloc(Root, root_paths.len);
        var owns_inputs = true;
        errdefer if (owns_inputs) if (roots.len != 0) a.free(roots);
        @memset(roots, .{ .path = "", .output = "", .cache = "" });
        const owned_cache_dir = try a.dupe(u8, cache_dir);
        errdefer if (owns_inputs) a.free(owned_cache_dir);
        var catalog: Catalog = .{
            .a = a,
            .io = io,
            .cache_dir = owned_cache_dir,
            .roots = roots,
            .assets = &.{},
        };
        owns_inputs = false;
        errdefer catalog.deinit(null);
        for (root_paths, 0..) |raw, i| {
            if (raw.len == 0) return error.InvalidRoot;
            const real = try std.Io.Dir.cwd().realPathFileAlloc(io, raw, a);
            defer a.free(real);
            roots[i] = try initRoot(a, cache_dir, try a.dupe(u8, real));
        }
        for (roots, 0..) |root, i| try catalog.indexRoot(root.path, i);
        std.mem.sort(File, catalog.files.items, {}, struct {
            fn less(_: void, x: File, y: File) bool {
                if (x.root != y.root) return x.root < y.root;
                return std.mem.lessThan(u8, x.relative, y.relative);
            }
        }.less);
        catalog.assets = try a.alloc(?Asset, catalog.files.items.len);
        @memset(catalog.assets, null);
        std.debug.print("scene-edit: indexed {d} glTF models across {d} roots\n", .{ catalog.files.items.len, roots.len });
        return catalog;
    }

    fn indexRoot(c: *Catalog, path: []const u8, root_index: usize) !void {
        var dir = try std.Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true });
        defer dir.close(c.io);
        var walker = try dir.walk(c.a);
        defer walker.deinit();
        while (try walker.next(c.io)) |entry| {
            if (entry.kind != .file) continue;
            const ext = std.fs.path.extension(entry.basename);
            if (!std.ascii.eqlIgnoreCase(ext, ".glb") and !std.ascii.eqlIgnoreCase(ext, ".gltf")) continue;
            try c.appendFile(path, entry.path, root_index);
        }
    }

    fn appendFile(c: *Catalog, root_path: []const u8, relative: []const u8, root_index: usize) !void {
        const path = try std.fs.path.join(c.a, &.{ root_path, relative });
        errdefer c.a.free(path);
        const rel = try c.a.dupe(u8, relative);
        errdefer c.a.free(rel);
        try c.files.append(c.a, .{ .path = path, .relative = rel, .root = root_index });
    }

    pub fn ensureRoot(c: *Catalog, root_index: usize) !void {
        if (root_index >= c.roots.len) return error.NoSuchRoot;
        const root = &c.roots[root_index];
        if (root.baked) return;
        errdefer {
            for (root.packs.items) |pack| c.a.free(pack.bytes);
            root.packs.clearRetainingCapacity();
        }
        var stdout = std.Io.Writer.Allocating.init(c.a);
        defer stdout.deinit();
        var stderr = std.Io.Writer.Allocating.init(c.a);
        defer stderr.deinit();
        const started = Io.Timestamp.now(c.io, .real).nanoseconds;
        const result = bake.run(c.a, c.io, .{
            .source = root.path,
            .out = root.output,
            .cache = root.cache,
            .embed_mesh_images = true,
            .scene_edit_filter = true,
        }, &stdout.writer, &stderr.writer) catch |err| {
            try c.reportBake(root.path, stderr.written(), err);
            return error.AssetBakeFailed;
        };
        if (result.status != .ok) {
            try c.reportBake(root.path, stderr.written(), error.AssetBakeFailed);
            return error.AssetBakeFailed;
        }
        var cache_dir = try Io.Dir.cwd().openDir(c.io, root.cache, .{});
        defer cache_dir.close(c.io);
        const publication_lock: ?Io.File = cache_dir.createFile(c.io, "lock", .{ .truncate = false, .lock = .exclusive }) catch |err| switch (err) {
            error.FileLocksUnsupported => blk: {
                std.debug.print("scene-edit: filesystem does not support bake-cache locks; pack reads may race another baker\n", .{});
                break :blk null;
            },
            else => return err,
        };
        defer if (publication_lock) |file| file.close(c.io);
        const dir = try Io.Dir.cwd().openDir(c.io, root.output, .{ .iterate = true });
        defer dir.close(c.io);
        const manifest = try dir.readFileAlloc(c.io, "asset-bake.outputs", c.a, .limited(16 << 20));
        defer c.a.free(manifest);
        var lines = std.mem.splitScalar(u8, manifest, '\n');
        while (lines.next()) |line| {
            const name = std.mem.trim(u8, line, "\r ");
            if (!std.mem.endsWith(u8, name, ".gkpack") or std.fs.path.dirname(name) != null) continue;
            const raw = try dir.readFileAlloc(c.io, name, c.a, .limited(1 << 31));
            defer c.a.free(raw);
            try appendPack(c.a, root, raw);
        }
        if (root.packs.items.len == 0) return error.NoPacks;
        root.baked = true;
        const elapsed = Io.Timestamp.now(c.io, .real).nanoseconds - started;
        std.debug.print("scene-edit: baked root {s} ({d} assets, {d} baked, {d} cached, up_to_date={}) in {d} ms\n", .{
            root.path,
            result.assets,
            result.baked,
            result.cached,
            result.up_to_date,
            @as(u64, @intCast(@max(0, @divTrunc(elapsed, std.time.ns_per_ms)))),
        });
    }

    fn reportBake(c: *Catalog, path: []const u8, message: []const u8, err: anyerror) !void {
        const detail = if (message.len == 0) @errorName(err) else message;
        const text = try std.fmt.allocPrint(c.a, "{s}: {s}", .{ path, detail });
        errdefer c.a.free(text);
        try c.diagnostics.append(c.a, text);
        std.debug.print("scene-edit: {s}\n", .{text});
    }

    fn packWith(c: *Catalog, root_index: usize, id: gk_assets.Id, kind: gk_assets.Kind) ?gk_assets.Pack {
        for (c.roots[root_index].packs.items) |pack| {
            if (pack.view.findKind(id, kind) != null) return pack.view;
        }
        return null;
    }

    pub fn open(c: *Catalog, index: usize, drawer: *gpu.Drawer) !*Asset {
        if (index >= c.files.items.len) return error.NoSuchFile;
        if (c.assets[index]) |*asset| return asset;
        const file = c.files.items[index];
        try c.ensureRoot(file.root);
        const id = gk_assets.idOfPath(file.relative);
        const mesh_pack = c.packWith(file.root, id, .mesh) orelse return error.NoMesh;
        const payload = mesh_pack.findKind(id, .mesh).?.payload;
        const mesh = try gk_mesh.Mesh.parse(payload);
        c.drawer = drawer;
        var asset: Asset = .{ .catalog = c, .file_index = index, .mesh = mesh, .handle = undefined };
        errdefer if (asset.rig) |*rig| rig.deinit(c.a);
        if (mesh_pack.findKind(gk_assets.anim3dId(id), .anim3d)) |anim| {
            asset.rig = try gk_anim3d.Rig.load(c.a, anim.payload);
        }
        var resolve: ResolveContext = .{ .catalog = c, .root = file.root };
        const resolver: gpu.MeshTextureResolver = .{ .ctx = &resolve, .resolve = resolveTexture };
        asset.handle = try drawer.loadMesh(payload, resolver);
        c.assets[index] = asset;
        return &c.assets[index].?;
    }

    fn resolveTexture(ctx: ?*anyopaque, uri: []const u8) ?gpu.Texture {
        const resolve: *ResolveContext = @ptrCast(@alignCast(ctx.?));
        const c = resolve.catalog;
        const id = gk_assets.idOfPath(uri);
        for (c.textures.items) |item| if (item.root == resolve.root and item.id == id) return item.texture;
        for (c.roots, 0..) |root, root_index| {
            if (root_index != resolve.root) continue;
            for (root.packs.items) |pack| {
                if (pack.view.findKind(id, .texture) == null) continue;
                const loaded = host.asset_pack.loadTextureFrom(pack.view, c.drawer, id, false) catch |err| {
                    c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s}: {s}", .{ uri, @errorName(err) }) catch return null);
                    return null;
                };
                c.textures.append(c.a, .{ .root = resolve.root, .id = id, .texture = loaded.texture }) catch {
                    c.drawer.releaseTexture(loaded.texture);
                    return null;
                };
                return loaded.texture;
            }
        }
        c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s} is missing from the baked packs", .{uri}) catch return null);
        return null;
    }

    const ResolveContext = struct { catalog: *Catalog, root: usize };

    fn recordDiagnostic(c: *Catalog, message: []const u8) void {
        c.diagnostics.append(c.a, message) catch {
            c.a.free(message);
            return;
        };
        std.debug.print("scene-edit: {s}\n", .{message});
    }

    pub fn deinit(c: *Catalog, drawer: ?*gpu.Drawer) void {
        if (drawer) |d| {
            for (c.assets) |slot| if (slot) |asset| {
                d.unloadMesh(asset.handle);
                if (asset.rig) |rig| {
                    var owned = rig;
                    owned.deinit(c.a);
                }
            };
            for (c.textures.items) |texture| d.releaseTexture(texture.texture);
        }
        for (c.roots) |*root| {
            for (root.packs.items) |pack| c.a.free(pack.bytes);
            root.packs.deinit(c.a);
            if (root.path.len != 0) c.a.free(root.path);
            if (root.output.len != 0) c.a.free(root.output);
            if (root.cache.len != 0) c.a.free(root.cache);
        }
        if (c.assets.len != 0) c.a.free(c.assets);
        for (c.files.items) |file| {
            c.a.free(file.path);
            c.a.free(file.relative);
        }
        c.files.deinit(c.a);
        c.textures.deinit(c.a);
        for (c.diagnostics.items) |message| c.a.free(message);
        c.diagnostics.deinit(c.a);
        c.a.free(c.cache_dir);
        if (c.roots.len != 0) c.a.free(c.roots);
    }
};

fn appendPack(a: Allocator, root: *Root, raw: []const u8) !void {
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), raw.len);
    errdefer a.free(bytes);
    @memcpy(bytes, raw);
    const view = try gk_assets.Pack.parse(bytes);
    try root.packs.append(a, .{ .bytes = bytes, .view = view });
}
