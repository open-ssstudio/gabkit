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

const TextureKey = struct { root: usize, id: gk_assets.Id, payload_hash: u64 };
const SharedTexture = struct { texture: gpu.Texture, refs: usize = 1 };

const Baked = struct {
    packs: std.ArrayList(Packed) = .empty,
    textures: std.ArrayList(TextureKey) = .empty,
    asset: ?Asset = null,

    fn deinit(b: *Baked, c: *Catalog, drawer: ?*gpu.Drawer) void {
        const a = c.a;
        if (b.asset) |*asset| {
            drawer.?.unloadMesh(asset.handle);
            if (asset.rig) |*rig| rig.deinit(a);
        }
        if (drawer) |d| c.releaseTextures(b, d);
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
    textures: std.AutoHashMapUnmanaged(TextureKey, SharedTexture) = .empty,

    pub fn init(a: Allocator, io: Io, root_paths: []const []const u8, cache_dir: []const u8) !Catalog {
        var catalog: Catalog = .{
            .a = a,
            .io = io,
            .cache_dir = try a.dupe(u8, cache_dir),
            .roots = &.{},
        };
        errdefer catalog.deinit(null);
        for (root_paths) |path| _ = try catalog.addRoot(path);
        std.debug.print("scene-edit: indexed {d} glTF models across {d} roots\n", .{ catalog.files.items.len, catalog.roots.len });
        return catalog;
    }

    /// Appends a root without moving the IDs or invalidating the paths of existing assets.
    pub fn addRoot(c: *Catalog, raw: []const u8) !usize {
        if (raw.len == 0) return error.InvalidRoot;
        const a = c.a;
        const path = try Io.Dir.cwd().realPathFileAlloc(c.io, raw, a);
        errdefer a.free(path);
        for (c.roots, 0..) |root, index| {
            if (std.mem.eql(u8, root, path)) {
                a.free(path);
                return index;
            }
        }
        const count = c.files.items.len;
        errdefer {
            for (c.files.items[count..]) |file| {
                a.free(file.path);
                a.free(file.relative);
            }
            c.files.shrinkRetainingCapacity(count);
        }
        const index = c.roots.len;
        try c.indexRoot(path, index);
        std.mem.sort(File, c.files.items[count..], {}, struct {
            fn less(_: void, x: File, y: File) bool {
                return std.mem.lessThan(u8, x.relative, y.relative);
            }
        }.less);
        const roots = try a.alloc([:0]const u8, index + 1);
        errdefer a.free(roots);
        const states = try a.alloc(State, c.files.items.len);
        @memcpy(roots[0..index], c.roots);
        roots[index] = path;
        @memcpy(states[0..count], c.states);
        @memset(states[count..], .{});
        a.free(c.roots);
        a.free(c.states);
        c.roots = roots;
        c.states = states;
        return index;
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

    /// A failed bake can be retried after an input edit or Reload. The baker validates successful content keys.
    pub fn ensureFile(c: *Catalog, index: usize) !*Baked {
        if (index >= c.files.items.len) return error.NoSuchFile;
        const file = c.files.items[index];
        const state = &c.states[index];
        var arena: std.heap.ArenaAllocator = .init(c.a);
        defer arena.deinit();
        const a = arena.allocator();
        const inputs = c.readInputs(a, file) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                try c.reportBake(file.relative, "", err);
                return error.AssetBakeFailed;
            },
        };
        if (state.failed == inputs.stamp) {
            try c.reportBake(file.relative, "last bake failed; edit it or click Reload", error.AssetBakeFailed);
            return error.AssetBakeFailed;
        }
        var stderr = Io.Writer.Allocating.init(c.a);
        defer stderr.deinit();
        var stdout = Io.Writer.Discarding.init(&.{});
        var fresh: Baked = .{};
        defer fresh.deinit(c, null);
        c.bakeFile(a, file, inputs.textures, &fresh, &stdout.writer, &stderr.writer) catch |err| {
            if (err == error.OutOfMemory) return err;
            try c.reportBake(file.relative, stderr.written(), err);
            state.failed = inputs.stamp;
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
                old.deinit(c, null);
                c.a.destroy(old);
            }
        }
        stored.* = fresh;
        fresh = .{};
        state.baked = stored;
        return stored;
    }

    const Inputs = struct { stamp: u64, textures: []const []const u8 };

    fn readInputs(c: *const Catalog, a: Allocator, file: File) !Inputs {
        const root = try Io.Dir.cwd().openDir(c.io, c.roots[file.root], .{});
        defer root.close(c.io);
        var stamp = std.hash.Wyhash.init(0);
        try c.stampAsset(a, root, &stamp, file.relative);
        const textures = try bake.project.sceneTexturePaths(a, c.io, root, file.relative);
        for (textures) |texture| try c.stampAsset(a, root, &stamp, texture);
        return .{ .stamp = stamp.final(), .textures = textures };
    }

    fn stampAsset(c: *const Catalog, a: Allocator, root: Io.Dir, stamp: *std.hash.Wyhash, path: []const u8) !void {
        c.statInput(root, stamp, path);
        c.statInput(root, stamp, try std.fmt.allocPrint(a, "{s}{s}", .{ path, bake.project.sidecar_suffix }));
        var parent = std.fs.path.dirnamePosix(path);
        while (parent) |dir| : (parent = std.fs.path.dirnamePosix(dir)) {
            c.statInput(root, stamp, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, bake.project.defaults_file }));
        }
        c.statInput(root, stamp, bake.project.defaults_file);
    }

    fn statInput(c: *const Catalog, root: Io.Dir, hash: *std.hash.Wyhash, path: []const u8) void {
        hash.update(path);
        const stat = root.statFile(c.io, path, .{}) catch |err| {
            hash.update(@errorName(err));
            return;
        };
        hash.update(std.mem.asBytes(&stat.inode));
        hash.update(std.mem.asBytes(&stat.size));
        hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
        hash.update(std.mem.asBytes(&stat.ctime.nanoseconds));
    }

    fn bakeFile(c: *Catalog, a: Allocator, file: File, textures: []const []const u8, fresh: *Baked, stdout: *Io.Writer, stderr: *Io.Writer) !void {
        const cache = try std.fmt.allocPrint(a, "{s}/root-{x:0>16}/bake-cache", .{
            c.cache_dir, std.hash.Wyhash.hash(0, c.roots[file.root]),
        });
        var receiver: PackReceiver = .{ .a = c.a, .baked = fresh };
        const result = try bake.run(c.a, c.io, .{
            .source = c.roots[file.root],
            .out = "",
            .cache = cache,
            .embed_mesh_images = true,
            .scene_mesh = .{ .path = file.relative, .texture_paths = textures, .context = &receiver, .receive = PackReceiver.receive },
            .identity = baker_identity,
        }, stdout, stderr);
        if (result.status != .ok) return error.AssetBakeFailed;
        if (fresh.packWith(gk_assets.idOfPath(file.relative), .mesh) == null) return error.NoMesh;
    }

    const PackReceiver = struct {
        a: Allocator,
        baked: *Baked,

        fn receive(ctx: *anyopaque, name: []const u8, payload: []const u8) !void {
            const r: *PackReceiver = @ptrCast(@alignCast(ctx));
            const bytes = try r.a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), payload.len);
            errdefer r.a.free(bytes);
            @memcpy(bytes, payload);
            const view = try gk_assets.Pack.parse(bytes);
            const owned_name = try r.a.dupe(u8, name);
            errdefer r.a.free(owned_name);
            try r.baked.packs.append(r.a, .{ .name = owned_name, .bytes = bytes, .view = view });
        }
    };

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
        try c.textures.ensureUnusedCapacity(c.a, mesh.image_count);
        errdefer c.releaseTextures(baked, drawer);
        var resolve: ResolveContext = .{ .catalog = c, .baked = baked, .drawer = drawer, .root = c.files.items[index].root };
        const resolver: gpu.MeshTextureResolver = .{ .ctx = &resolve, .resolve = resolveTexture };
        asset.handle = try drawer.loadMesh(payload, resolver);
        baked.asset = asset;
        return &baked.asset.?;
    }

    const ResolveContext = struct { catalog: *Catalog, baked: *Baked, drawer: *gpu.Drawer, root: usize };

    fn resolveTexture(ctx: ?*anyopaque, uri: []const u8) ?gpu.Texture {
        const resolve: *ResolveContext = @ptrCast(@alignCast(ctx.?));
        const c = resolve.catalog;
        const id = gk_assets.idOfPath(uri);
        for (resolve.baked.textures.items) |key| {
            if (key.id == id) return c.textures.get(key).?.texture;
        }
        if (resolve.baked.packWith(id, .texture)) |pack| {
            const key: TextureKey = .{ .root = resolve.root, .id = id, .payload_hash = pack.findKind(id, .texture).?.content_hash };
            if (c.textures.getPtr(key)) |shared| {
                shared.refs += 1;
                resolve.baked.textures.appendAssumeCapacity(key);
                return shared.texture;
            }
            const loaded = host.asset_pack.loadTextureFrom(pack, resolve.drawer, id, false) catch |err| {
                c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s}: {s}", .{ uri, @errorName(err) }) catch return null);
                return null;
            };
            c.textures.putAssumeCapacityNoClobber(key, .{ .texture = loaded.texture });
            resolve.baked.textures.appendAssumeCapacity(key);
            return loaded.texture;
        }
        c.recordDiagnostic(std.fmt.allocPrint(c.a, "texture {s} is missing from the baked packs", .{uri}) catch return null);
        return null;
    }

    fn releaseTextures(c: *Catalog, baked: *Baked, drawer: *gpu.Drawer) void {
        for (baked.textures.items) |key| {
            const shared = c.textures.getPtr(key).?;
            shared.refs -= 1;
            if (shared.refs == 0) drawer.releaseTexture(c.textures.fetchRemove(key).?.value.texture);
        }
        baked.textures.clearRetainingCapacity();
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
        baked.deinit(c, drawer);
        c.a.destroy(baked);
    }

    pub fn deinit(c: *Catalog, drawer: ?*gpu.Drawer) void {
        for (c.states) |state| if (state.baked) |baked| {
            baked.deinit(c, drawer);
            c.a.destroy(baked);
        };
        for (c.retired.items) |baked| {
            baked.deinit(c, drawer);
            c.a.destroy(baked);
        }
        c.retired.deinit(c.a);
        std.debug.assert(c.textures.count() == 0);
        c.textures.deinit(c.a);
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
