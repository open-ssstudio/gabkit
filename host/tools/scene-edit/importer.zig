//! Asset roots are indexed for browsing. The selected mesh and its textures bake in place through gk_asset_bake.
const std = @import("std");
const host = @import("gk_host");
const bake = @import("gk_asset_bake");
const gk_assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const gk_anim3d = @import("gk_anim3d");

const baker_identity = @import("scene_bake_options").identity;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpu = host.gpu;
const Packed = struct {
    name: []const u8,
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

const OwnedTexture = struct { id: gk_assets.Id, texture: gpu.Texture };

const Baked = struct {
    packs: std.ArrayList(Packed) = .empty,
    textures: std.ArrayList(OwnedTexture) = .empty,
    asset: ?Asset = null,

    fn deinit(b: *Baked, a: Allocator, drawer: ?*gpu.Drawer) void {
        if (b.asset) |*asset| {
            drawer.?.unloadMesh(asset.handle);
            if (asset.rig) |*rig| rig.deinit(a);
        }
        for (b.textures.items) |item| drawer.?.releaseTexture(item.texture);
        b.textures.deinit(a);
        for (b.packs.items) |pack| {
            a.free(pack.name);
            a.free(pack.bytes);
        }
        b.packs.deinit(a);
    }

    fn same(b: *const Baked, other: *const Baked) bool {
        if (b.packs.items.len != other.packs.items.len) return false;
        for (b.packs.items, other.packs.items) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.bytes, y.bytes)) return false;
        }
        return true;
    }

    fn packWith(b: *const Baked, id: gk_assets.Id, kind: gk_assets.Kind) ?gk_assets.Pack {
        for (b.packs.items) |pack| {
            if (pack.view.findKind(id, kind) != null) return pack.view;
        }
        return null;
    }
};

const State = struct { baked: ?*Baked = null, failed: ?u64 = null };

pub const Asset = struct {
    mesh: gk_mesh.Mesh,
    handle: gpu.MeshId,
    rig: ?gk_anim3d.Rig = null,
    placed: bool = false,
};

pub const Catalog = struct {
    a: Allocator,
    io: Io,
    cache_dir: []const u8,
    roots: [][:0]const u8,
    files: std.ArrayList(File) = .empty,
    states: []State = &.{},
    // Placed objects and undo history still reference old mesh versions after an asset is edited.
    retired: std.ArrayList(*Baked) = .empty,
    diagnostics: std.ArrayList([]const u8) = .empty,

    pub fn init(a: Allocator, io: Io, root_paths: []const []const u8, cache_dir: []const u8) !Catalog {
        const roots = try a.alloc([:0]const u8, root_paths.len);
        var owns_inputs = true;
        errdefer if (owns_inputs) if (roots.len != 0) a.free(roots);
        @memset(roots, "");
        const owned_cache_dir = try a.dupe(u8, cache_dir);
        errdefer if (owns_inputs) a.free(owned_cache_dir);
        var catalog: Catalog = .{
            .a = a,
            .io = io,
            .cache_dir = owned_cache_dir,
            .roots = roots,
        };
        owns_inputs = false;
        errdefer catalog.deinit(null);
        for (root_paths, 0..) |raw, i| {
            if (raw.len == 0) return error.InvalidRoot;
            roots[i] = try Io.Dir.cwd().realPathFileAlloc(io, raw, a);
        }
        for (roots, 0..) |root, i| try catalog.indexRoot(root, i);
        std.mem.sort(File, catalog.files.items, {}, struct {
            fn less(_: void, x: File, y: File) bool {
                if (x.root != y.root) return x.root < y.root;
                return std.mem.lessThan(u8, x.relative, y.relative);
            }
        }.less);
        catalog.states = try a.alloc(State, catalog.files.items.len);
        @memset(catalog.states, .{});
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

    pub fn reload(c: *Catalog) void {
        for (c.states) |*state| state.failed = null;
    }

    /// Check one source and its import settings. Successful bakes let the baker validate all content/dependency keys.
    /// Failed files are retried when the source or applicable settings change, or on an explicit Reload.
    pub fn ensureFile(c: *Catalog, index: usize) !*Baked {
        if (index >= c.files.items.len) return error.NoSuchFile;
        const file = c.files.items[index];
        const state = &c.states[index];
        const stamp = try c.sourceStamp(file);
        if (state.failed == stamp) return error.AssetBakeFailed;
        var stderr = Io.Writer.Allocating.init(c.a);
        defer stderr.deinit();
        var stdout = Io.Writer.Discarding.init(&.{});
        var fresh: Baked = .{};
        defer fresh.deinit(c.a, null);
        c.bakeFile(file, &fresh, &stdout.writer, &stderr.writer) catch |err| {
            if (err == error.OutOfMemory) return err;
            try c.reportBake(file.relative, stderr.written(), err);
            state.failed = stamp;
            return error.AssetBakeFailed;
        };
        state.failed = null;
        if (state.baked) |old| if (old.same(&fresh)) return old;
        const stored = try c.a.create(Baked);
        errdefer c.a.destroy(stored);
        if (state.baked) |old| {
            if (old.asset != null) {
                try c.retired.append(c.a, old);
            } else {
                old.deinit(c.a, null);
                c.a.destroy(old);
            }
        }
        stored.* = fresh;
        fresh = .{};
        state.baked = stored;
        return stored;
    }

    fn sourceStamp(c: *const Catalog, file: File) !u64 {
        var arena: std.heap.ArenaAllocator = .init(c.a);
        defer arena.deinit();
        const a = arena.allocator();
        const root = c.roots[file.root];
        var stamp = std.hash.Wyhash.init(0);
        c.statInput(&stamp, file.path);
        c.statInput(&stamp, try std.fmt.allocPrint(a, "{s}.import.zon", .{file.path}));
        var dir = std.fs.path.dirname(file.path) orelse unreachable;
        while (true) {
            c.statInput(&stamp, try std.fs.path.join(a, &.{ dir, "folder.import.zon" }));
            if (std.mem.eql(u8, dir, root)) break;
            dir = std.fs.path.dirname(dir) orelse unreachable;
        }
        return stamp.final();
    }

    fn statInput(c: *const Catalog, hash: *std.hash.Wyhash, path: []const u8) void {
        const stat = Io.Dir.cwd().statFile(c.io, path, .{}) catch |err| {
            hash.update(@errorName(err));
            return;
        };
        hash.update(std.mem.asBytes(&stat.inode));
        hash.update(std.mem.asBytes(&stat.size));
        hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
        hash.update(std.mem.asBytes(&stat.ctime.nanoseconds));
    }

    fn bakeFile(c: *Catalog, file: File, fresh: *Baked, stdout: *Io.Writer, stderr: *Io.Writer) !void {
        var arena: std.heap.ArenaAllocator = .init(c.a);
        defer arena.deinit();
        const a = arena.allocator();
        const sub = try std.fmt.allocPrint(a, "{s}/root-{x:0>16}/mesh-{x:0>16}", .{
            c.cache_dir, std.hash.Wyhash.hash(0, c.roots[file.root]), std.hash.Wyhash.hash(0, file.relative),
        });
        const output = try std.fs.path.join(a, &.{ sub, "out" });
        const cache = try std.fs.path.join(a, &.{ sub, "bake-cache" });
        const result = try bake.run(c.a, c.io, .{
            .source = c.roots[file.root],
            .out = output,
            .cache = cache,
            .embed_mesh_images = true,
            .scene_mesh = file.relative,
            .identity = baker_identity,
        }, stdout, stderr);
        if (result.status != .ok) return error.AssetBakeFailed;

        var cache_dir = try Io.Dir.cwd().openDir(c.io, cache, .{});
        defer cache_dir.close(c.io);
        const publication_lock: ?Io.File = cache_dir.createFile(c.io, "lock", .{ .truncate = false, .lock = .exclusive }) catch |err| switch (err) {
            error.FileLocksUnsupported => null,
            else => return err,
        };
        defer if (publication_lock) |lock| lock.close(c.io);
        const dir = try Io.Dir.cwd().openDir(c.io, output, .{});
        defer dir.close(c.io);
        const manifest = try dir.readFileAlloc(c.io, "asset-bake.outputs", a, .limited(16 << 20));
        var lines = std.mem.splitScalar(u8, manifest, '\n');
        while (lines.next()) |line| {
            const name = std.mem.trim(u8, line, "\r ");
            if (!std.mem.endsWith(u8, name, ".gkpack") or std.fs.path.dirname(name) != null) continue;
            const bytes = try dir.readFileAllocOptions(c.io, name, c.a, .limited(1 << 31), .fromByteUnits(gk_assets.alignment), null);
            errdefer c.a.free(bytes);
            const view = try gk_assets.Pack.parse(bytes);
            const owned_name = try c.a.dupe(u8, name);
            errdefer c.a.free(owned_name);
            try fresh.packs.append(c.a, .{ .name = owned_name, .bytes = bytes, .view = view });
        }
        if (fresh.packWith(gk_assets.idOfPath(file.relative), .mesh) == null) return error.NoMesh;
    }

    fn reportBake(c: *Catalog, path: []const u8, message: []const u8, err: anyerror) !void {
        const detail = if (message.len == 0) @errorName(err) else message;
        const text = try std.fmt.allocPrint(c.a, "{s}: {s}", .{ path, detail });
        errdefer c.a.free(text);
        try c.diagnostics.append(c.a, text);
        std.debug.print("scene-edit: {s}\n", .{text});
    }

    pub fn open(c: *Catalog, index: usize, drawer: *gpu.Drawer) !*Asset {
        const baked = try c.ensureFile(index);
        if (baked.asset) |*asset| return asset;
        const id = gk_assets.idOfPath(c.files.items[index].relative);
        const mesh_pack = baked.packWith(id, .mesh).?;
        const payload = mesh_pack.findKind(id, .mesh).?.payload;
        const mesh = try gk_mesh.Mesh.parse(payload);
        var asset: Asset = .{ .mesh = mesh, .handle = undefined };
        errdefer if (asset.rig) |*rig| rig.deinit(c.a);
        if (mesh_pack.findKind(gk_assets.anim3dId(id), .anim3d)) |anim| {
            asset.rig = try gk_anim3d.Rig.load(c.a, anim.payload);
        }
        try baked.textures.ensureUnusedCapacity(c.a, mesh.image_count);
        errdefer {
            for (baked.textures.items) |item| drawer.releaseTexture(item.texture);
            baked.textures.clearRetainingCapacity();
        }
        var resolve: ResolveContext = .{ .catalog = c, .baked = baked, .drawer = drawer };
        const resolver: gpu.MeshTextureResolver = .{ .ctx = &resolve, .resolve = resolveTexture };
        asset.handle = try drawer.loadMesh(payload, resolver);
        baked.asset = asset;
        return &baked.asset.?;
    }

    const ResolveContext = struct { catalog: *Catalog, baked: *Baked, drawer: *gpu.Drawer };

    fn resolveTexture(ctx: ?*anyopaque, uri: []const u8) ?gpu.Texture {
        const resolve: *ResolveContext = @ptrCast(@alignCast(ctx.?));
        const c = resolve.catalog;
        const id = gk_assets.idOfPath(uri);
        for (resolve.baked.textures.items) |item| if (item.id == id) return item.texture;
        if (resolve.baked.packWith(id, .texture)) |pack| {
            const loaded = host.asset_pack.loadTextureFrom(pack, resolve.drawer, id, false) catch |err| {
                c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s}: {s}", .{ uri, @errorName(err) }) catch return null);
                return null;
            };
            resolve.baked.textures.append(c.a, .{ .id = id, .texture = loaded.texture }) catch {
                resolve.drawer.releaseTexture(loaded.texture);
                return null;
            };
            return loaded.texture;
        }
        c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s} is missing from the baked packs", .{uri}) catch return null);
        return null;
    }

    fn recordDiagnostic(c: *Catalog, message: []const u8) void {
        c.diagnostics.append(c.a, message) catch {
            c.a.free(message);
            return;
        };
        std.debug.print("scene-edit: {s}\n", .{message});
    }

    pub fn discardRetired(c: *Catalog, index: usize, drawer: *gpu.Drawer) void {
        const baked = c.retired.swapRemove(index);
        std.debug.assert(!baked.asset.?.placed);
        baked.deinit(c.a, drawer);
        c.a.destroy(baked);
    }

    pub fn deinit(c: *Catalog, drawer: ?*gpu.Drawer) void {
        for (c.states) |state| if (state.baked) |baked| {
            baked.deinit(c.a, drawer);
            c.a.destroy(baked);
        };
        for (c.retired.items) |baked| {
            baked.deinit(c.a, drawer);
            c.a.destroy(baked);
        }
        c.retired.deinit(c.a);
        c.a.free(c.states);
        for (c.roots) |root| if (root.len != 0) c.a.free(root);
        for (c.files.items) |file| {
            c.a.free(file.path);
            c.a.free(file.relative);
        }
        c.files.deinit(c.a);
        for (c.diagnostics.items) |message| c.a.free(message);
        c.diagnostics.deinit(c.a);
        c.a.free(c.cache_dir);
        if (c.roots.len != 0) c.a.free(c.roots);
    }
};
