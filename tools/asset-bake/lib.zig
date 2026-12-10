//! The incremental asset bake: scan, key, bake what changed, assemble packs, write outputs.
//!
//! Output directory (OUT): `<pack>.gkpack` per pack, `assets.zig` (typed ids), `gen/*.zig` (per-asset generated
//! sources) and `asset-bake.outputs`. Cache directory: `objects/<key>.gkobj`, `state.txt` and its own manifest.
//! Every collection is sorted before it is used, so equal inputs give byte-identical outputs.

const std = @import("std");
const assets = @import("gk_assets");
const gk_mesh = @import("gabkit").mesh;
const settings = @import("settings.zig");
const project = @import("project.zig");
const kinds = @import("kinds.zig");
const cache = @import("cache.zig");
const outputs = @import("outputs.zig");
const gen = @import("gen.zig");
const tables = @import("tables.zig");
const seal_tool = @import("seal_tool.zig");
const scene_bake = @import("scene_bake.zig");
const diag = @import("diag.zig");
const Diags = diag.Diags;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Key = cache.Key;

pub const Options = struct {
    /// The asset root.
    source: []const u8,
    out: []const u8,
    /// Where baked objects live between runs. Default: `<out>/.asset-cache`.
    cache: ?[]const u8 = null,
    /// Bake nothing to disk: report whether the outputs are current and the sources are valid.
    check: bool = false,
    verbose: bool = false,
    /// Bake PNG and JPEG images stored in glTF buffer views as texture entries beside their mesh. The default keeps
    /// rejecting embedded images, so regular game asset roots keep the external-file contract.
    embed_mesh_images: bool = false,
    /// Scene-editor importer mode: bake one root-relative mesh and its textures into a shared object cache.
    /// Packs are delivered in memory. Supply `cache`; `out` and `check` are for the disk-output mode.
    scene_mesh: ?SceneMesh = null,
    /// The `ui-bake` executable (the gabkit_ui package); needed only when the root holds `*.ui` folders.
    ui_bake: ?[]const u8 = null,
    /// The `ui-glyph-bake` executable (the gabkit_ui package); needed only when a UI bundle sets `.glyphs`.
    glyph_bake: ?[]const u8 = null,
    /// The key that seals the entries of assets with `.seal` (docs/assets.md "Sealing"). Required when any asset asks for it.
    /// A different key bakes every pack again (the cache objects stay); the key itself is never written anywhere.
    seal_key: ?assets.Key = null,
    /// Packs that must exist (have at least one asset); a missing one is an error.
    require_packs: []const []const u8 = &.{},
    /// Config table schemas this baker links.
    tables: []const tables.TableDef = &.{},
    /// The scene component types this baker links (`scene_bake.sceneDef(game_components)`); default: the built-in ones.
    scenes: *const scene_bake.SceneDef = &scene_bake.builtin_only,
    /// Identity of the baker build, folded into every key so a changed baker rebakes everything. Null: the content hash
    /// of the running executable (`executableIdentity`), which is right for a game's own baker built around this
    /// library too.
    identity: ?Key = null,
    /// Testing seam: called with the asset's path just before it is baked (after every key was computed), so a test can
    /// edit a source inside the window between keying and baking.
    before_bake: ?*const fn (userdata: ?*anyopaque, asset_path: []const u8) void = null,
    before_bake_userdata: ?*anyopaque = null,
    /// Test hook: runs right after an input file was read for the content key, with its path relative to the source.
    after_key_read: ?*const fn (userdata: ?*anyopaque, file: []const u8) void = null,
    after_key_read_userdata: ?*anyopaque = null,
};

pub const SceneMesh = struct {
    path: []const u8,
    /// Reuse paths discovered by `project.sceneTexturePaths` for this model and root, when already available.
    texture_paths: ?[]const []const u8 = null,
    context: *anyopaque,
    /// Called for each assembled pack. The byte slice is owned by the baker for the duration of the call.
    receive: *const fn (*anyopaque, name: []const u8, bytes: []const u8) anyerror!void,
};

/// A hash of the running executable: a rebuilt baker may bake differently, so it invalidates the cache.
pub fn executableIdentity(gpa: Allocator, io: Io) !Key {
    const path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(path);
    var h: cache.Hasher = .{};
    try cache.hashFile(gpa, io, Io.Dir.cwd(), path, &h);
    return h.final();
}

pub const Status = enum { ok, errors, out_of_date };

pub const Outcome = struct {
    status: Status,
    assets: u32 = 0,
    packs: u32 = 0,
    baked: u32 = 0,
    cached: u32 = 0,
    written: u32 = 0,
    removed: u32 = 0,
    /// Nothing was baked or written: the aggregate key and the output files matched the last run.
    up_to_date: bool = false,
    errors: u32 = 0,
    warnings: u32 = 0,
};

const OutFile = struct { name: []const u8, bytes: []const u8 };

pub fn run(gpa: Allocator, io: Io, opts: Options, out_w: *Io.Writer, err_w: *Io.Writer) !Outcome {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var r: Runner = .{ .gpa = gpa, .a = a, .io = io, .opts = opts, .diags = Diags.init(a), .out_w = out_w };
    const outcome = r.go() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Reported => Outcome{ .status = .errors },
        else => blk: {
            r.diags.err(opts.source, "{s}", .{@errorName(e)});
            break :blk Outcome{ .status = .errors };
        },
    };
    var result = outcome;
    result.errors = r.diags.errors;
    result.warnings = r.diags.warnings;
    try r.diags.write(err_w);
    if (r.diags.errors != 0) result.status = .errors;
    return result;
}

/// More sealed bytes than this in one pack draw a warning: the unseal pass runs at load time.
const sealed_warn_bytes: u64 = 8 << 20;

const Runner = struct {
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    diags: Diags,
    out_w: *Io.Writer,
    root: Io.Dir = undefined,
    identity: Key = .{ 0, 0 },
    cache_path: []const u8 = "",
    /// Null in check mode when there is no cache yet: nothing is cached and nothing is created.
    cache_dir: ?Io.Dir = null,
    /// Unique to this run: scratch directories of concurrent runs never share a name.
    token: u64 = 0,
    list: []const project.Asset = &.{},
    /// The content key of each asset (what its object is stored under) and, for UI bundles, the key before the
    /// dependency record is folded in.
    keys: []Key = &.{},
    base_keys: []Key = &.{},
    /// Content hash of each asset's own input files at keying time; compared again after its bake.
    file_keys: []Key = &.{},
    key_state: []u8 = &.{},
    objects: []?cache.Object = &.{},
    ui_identity: Key = .{ 0, 0 },
    glyph_identity: Key = .{ 0, 0 },
    /// Set when an input changed while its bundle was being baked: the outputs of this run are not recorded as current.
    unstable: bool = false,
    baked: u32 = 0,
    cached: u32 = 0,

    const Reported = error{Reported};

    /// Records an I/O failure with the path and the operation that failed, then stops the run.
    fn ioFail(r: *Runner, comptime op: []const u8, path: []const u8, e: anyerror) (Reported || Allocator.Error) {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        r.diags.err(path, "cannot " ++ op ++ ": {s}", .{@errorName(e)});
        return error.Reported;
    }

    /// Where UI bakes keep their scratch directories. Check mode (which takes no lock) has a root of its own, so a check
    /// and a locked bake never delete each other's scratch; every run removes only the `<key>-<token>` directories it made.
    fn scratchRoot(r: *Runner) []const u8 {
        return if (r.opts.check) "tmp-check" else "tmp";
    }

    /// Check mode creates nothing that stays: its scratch root and a cache directory it created go away again when empty
    /// (a concurrent check or bake that still uses them keeps them).
    fn cleanupCheck(r: *Runner, cache_existed: bool) void {
        const cwd = Io.Dir.cwd();
        const tmp = std.fmt.allocPrint(r.a, "{s}/{s}", .{ r.cache_path, r.scratchRoot() }) catch return;
        cwd.deleteDir(r.io, tmp) catch {};
        if (!cache_existed) cwd.deleteDir(r.io, r.cache_path) catch {};
    }

    /// Scratch directories a killed run left behind. Under the lock no bake is running, so every `tmp/` entry is dead; a
    /// running check uses `tmp-check/` (not ours to clear), whose entries only count as dead after a day.
    fn sweepScratch(r: *Runner) void {
        const dir = r.cache_dir.?;
        dir.deleteTree(r.io, "tmp") catch {};
        var checks = dir.openDir(r.io, "tmp-check", .{ .iterate = true }) catch return;
        defer checks.close(r.io);
        const day: i96 = 24 * 60 * 60 * std.time.ns_per_s;
        const now = Io.Timestamp.now(r.io, .real).nanoseconds;
        var doomed: std.ArrayList([]const u8) = .empty;
        var it = checks.iterate();
        while (it.next(r.io) catch return) |entry| {
            const stat = checks.statFile(r.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            if (now - stat.mtime.nanoseconds > day) doomed.append(r.a, r.a.dupe(u8, entry.name) catch return) catch return;
        }
        for (doomed.items) |name| checks.deleteTree(r.io, name) catch {};
    }

    fn join(r: *Runner, a: []const u8, b: []const u8) ![]const u8 {
        return std.fs.path.join(r.a, &.{ a, b });
    }

    fn go(r: *Runner) !Outcome {
        const cwd = Io.Dir.cwd();
        r.identity = r.opts.identity orelse executableIdentity(r.gpa, r.io) catch |e| {
            r.diags.err("gk-asset-bake", "cannot hash the baker executable for the cache key: {s} (set `Options.identity`)", .{@errorName(e)});
            return .{ .status = .errors };
        };
        var token: [8]u8 = undefined;
        r.io.random(&token);
        r.token = std.mem.readInt(u64, &token, .little);

        r.root = cwd.openDir(r.io, r.opts.source, .{ .iterate = true }) catch |e| {
            r.diags.err(r.opts.source, "cannot open the asset root: {s}", .{@errorName(e)});
            return .{ .status = .errors };
        };
        defer r.root.close(r.io);
        const proj = if (r.opts.scene_mesh) |scene|
            try project.scanSceneMesh(r.a, r.io, r.root, &r.diags, scene.path, scene.texture_paths)
        else
            try project.scan(r.a, r.io, r.root, &r.diags);
        r.list = proj.assets;
        var out: Outcome = .{ .status = .ok, .assets = @intCast(r.list.len) };
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        const pack_names = try r.packNames();
        out.packs = @intCast(pack_names.len);
        for (r.opts.require_packs) |want| {
            if (!contains(pack_names, want)) r.diags.err(r.opts.source, "pack '{s}' is required but no asset belongs to it", .{want});
        }
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        if (r.opts.scene_mesh != null and (r.opts.cache == null or r.opts.check)) return error.InvalidSceneBakeOptions;
        r.cache_path = r.opts.cache orelse try r.join(r.opts.out, ".asset-cache");
        const cache_existed = dirExists(r.io, cwd, r.cache_path);
        if (!r.opts.check) {
            if (r.opts.scene_mesh == null)
                cwd.createDirPath(r.io, r.opts.out) catch |e| return r.ioFail("create the output directory", r.opts.out, e);
            inline for (.{ "objects", "deps" }) |sub| {
                const dir = try r.join(r.cache_path, sub);
                cwd.createDirPath(r.io, dir) catch |e| return r.ioFail("create the cache directory", dir, e);
            }
            if (r.opts.scene_mesh == null) {
                // The cache and the outputs are different directories: pruning the cache must never reach an output.
                const real_out = cwd.realPathFileAlloc(r.io, r.opts.out, r.a) catch |e| return r.ioFail("resolve the output directory", r.opts.out, e);
                const real_cache = cwd.realPathFileAlloc(r.io, r.cache_path, r.a) catch |e| return r.ioFail("resolve the cache directory", r.cache_path, e);
                if (std.mem.eql(u8, real_out, real_cache)) {
                    r.diags.err(r.cache_path, "the cache directory must differ from the output directory", .{});
                    return error.Reported;
                }
            }
        }
        r.cache_dir = cwd.openDir(r.io, r.cache_path, .{}) catch |e| switch (e) {
            error.FileNotFound => if (r.opts.check) null else return r.ioFail("open the cache directory", r.cache_path, e),
            else => return r.ioFail("open the cache directory", r.cache_path, e),
        };
        defer if (r.cache_dir) |*d| d.close(r.io);
        // Check mode creates nothing; the scratch directory of a UI bake goes away again.
        defer if (r.opts.check) r.cleanupCheck(cache_existed);

        // One run at a time per cache: bakes that share a cache directory take turns, so objects, the run state and the
        // pruning never interleave. The lock is released when the file closes (also if this process dies).
        var lock_file: ?Io.File = null;
        defer if (lock_file) |f| f.close(r.io);
        if (!r.opts.check) {
            const lock_path = try r.join(r.cache_path, "lock");
            lock_file = r.cache_dir.?.createFile(r.io, "lock", .{ .truncate = false, .lock = .exclusive }) catch |e| switch (e) {
                error.FileLocksUnsupported => blk: {
                    r.diags.warn(lock_path, "this file system does not support locks; concurrent bakes sharing this cache are not safe", .{});
                    break :blk null;
                },
                else => return r.ioFail("lock the cache", lock_path, e),
            };
            if (r.opts.scene_mesh == null) r.sweepScratch();
        }

        if (r.opts.ui_bake) |exe| {
            var h: cache.Hasher = .{};
            cache.hashFile(r.gpa, r.io, cwd, exe, &h) catch |e| {
                r.diags.err(exe, "cannot read the UI baker: {s}", .{@errorName(e)});
                return .{ .status = .errors, .assets = out.assets };
            };
            r.ui_identity = h.final();
        }
        if (r.opts.glyph_bake) |exe| {
            var h: cache.Hasher = .{};
            cache.hashFile(r.gpa, r.io, cwd, exe, &h) catch |e| {
                r.diags.err(exe, "cannot read the glyph baker: {s}", .{@errorName(e)});
                return .{ .status = .errors, .assets = out.assets };
            };
            r.glyph_identity = h.final();
        }

        r.keys = try r.a.alloc(Key, r.list.len);
        r.base_keys = try r.a.alloc(Key, r.list.len);
        r.file_keys = try r.a.alloc(Key, r.list.len);
        r.key_state = try r.a.alloc(u8, r.list.len);
        @memset(r.key_state, 0);
        r.objects = try r.a.alloc(?cache.Object, r.list.len);
        @memset(r.objects, null);
        for (0..r.list.len) |i| _ = try r.keyOf(i);
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        if (r.opts.scene_mesh) |scene| {
            try r.bakeObjects();
            out.baked = r.baked;
            out.cached = r.cached;
            if (r.diags.errors != 0) return out;
            const packs = try r.assemblePacks(pack_names);
            if (r.diags.errors == 0) for (packs.items) |pack| try scene.receive(scene.context, pack.name, pack.bytes);
            // Other meshes use this cache too. Keep their objects, and publish no per-mesh copies of the packs.
            return out;
        }

        const aggregate = r.aggregateKey();
        var out_dir = cwd.openDir(r.io, r.opts.out, .{}) catch |e| switch (e) {
            error.FileNotFound => if (r.opts.check) null else return r.ioFail("open the output directory", r.opts.out, e),
            else => return r.ioFail("open the output directory", r.opts.out, e),
        };
        defer if (out_dir) |*d| d.close(r.io);

        // Fast path: the last run's aggregate key matches and its outputs are intact.
        if (try r.upToDate(aggregate, out_dir)) {
            out.up_to_date = true;
            try r.out_w.print("asset-bake: up to date ({d} assets, {d} packs, nothing to do)\n", .{ out.assets, out.packs });
            try r.out_w.flush();
            return out;
        }

        try r.bakeObjects();
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets, .baked = r.baked, .cached = r.cached };

        const files = try r.assemble(pack_names);
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets, .baked = r.baked, .cached = r.cached };

        out.baked = r.baked;
        out.cached = r.cached;
        var names: std.ArrayList([]const u8) = .empty;
        for (files) |f| try names.append(r.a, f.name);

        if (r.opts.check) {
            // Out of date means: running the bake would change an output file. Whether the objects are cached does not
            // matter (a fresh clone has no cache and is still current).
            var pending: u32 = 0;
            for (files) |f| {
                if (!(try sameOnDisk(r.a, r.io, out_dir, f))) {
                    pending += 1;
                    if (r.opts.verbose) try r.out_w.print("  would write {s}\n", .{f.name});
                }
            }
            if (out_dir) |d| {
                const previous = outputs.readPrevious(r.a, r.io, d) catch |e| return r.ioFail("read the output manifest in", r.opts.out, e);
                for (previous) |p| if (!contains(names.items, p)) {
                    pending += 1;
                    if (r.opts.verbose) try r.out_w.print("  would remove {s}\n", .{p});
                };
            }
            out.written = pending;
            out.status = if (pending == 0) .ok else .out_of_date;
            if (pending == 0) {
                try r.out_w.print("asset-bake: up to date ({d} assets, {d} packs, outputs identical)\n", .{ out.assets, out.packs });
            } else {
                try r.out_w.print("asset-bake: out of date ({d} assets, {d} would bake, {d} outputs would change)\n", .{ out.assets, r.baked, pending });
            }
            try r.out_w.flush();
            return out;
        }

        var d = out_dir.?;
        if (d.statFile(r.io, "gen", .{ .follow_symlinks = false })) |stat| {
            if (stat.kind == .sym_link) {
                r.diags.err(try r.join(r.opts.out, "gen"), "is a symbolic link; the generated sources need a real directory", .{});
                return error.Reported;
            }
        } else |_| {}
        d.createDirPath(r.io, "gen") catch |e| return r.ioFail("create", try r.join(r.opts.out, "gen"), e);
        for (files) |f| {
            if (try sameOnDisk(r.a, r.io, d, f)) continue;
            // A reader (a running game, a hot-reload watcher) sees the old file or the new one, never half of one.
            atomicWrite(r.io, d, f.name, f.bytes) catch |e| return r.ioFail("write", try r.join(r.opts.out, f.name), e);
            out.written += 1;
        }
        const previous = outputs.readPrevious(r.a, r.io, d) catch |e| return r.ioFail("read the output manifest in", r.opts.out, e);
        out.removed = outputs.removeStale(r.io, d, previous, names.items) catch |e| return r.ioFail("remove stale outputs from", r.opts.out, e);
        outputs.write(r.a, r.io, d, names.items) catch |e| return r.ioFail("write the output manifest in", r.opts.out, e);
        if (!r.unstable) try r.saveState(files);

        try r.out_w.print("asset-bake: {d} assets, {d} packs: {d} baked, {d} cached; wrote {d} files, removed {d}\n", .{
            out.assets, out.packs, out.baked, out.cached, out.written, out.removed,
        });
        try r.out_w.flush();
        return out;
    }

    fn bakeObjects(r: *Runner) !void {
        for (0..r.list.len) |i| _ = try r.objectOf(i);
        if (r.diags.errors == 0) try r.checkMeshImages();
    }

    fn packNames(r: *Runner) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (r.list) |asset| if (!contains(names.items, asset.pack)) try names.append(r.a, asset.pack);
        std.mem.sort([]const u8, names.items, {}, outputs.lessThan);
        return names.items;
    }

    fn findAsset(r: *Runner, kind: settings.AssetKind, path: []const u8) ?usize {
        for (r.list, 0..) |asset, i| {
            if (asset.kind == kind and std.mem.eql(u8, asset.path, path)) return i;
        }
        return null;
    }

    const GlyphInputs = struct { uib: []const u8, fonts: ?[]const u8, gkloc: []const u8 };

    /// The baked bundle and locale catalog a glyph atlas reads; null after a failure, with diagnostics recorded. Bakes
    /// them (or takes them from the cache) while keying, since the atlas's key holds their bytes.
    fn glyphInputs(r: *Runner, s: settings.GlyphAtlas) anyerror!?GlyphInputs {
        const ui_i = r.findAsset(.ui, s.ui).?;
        const loc_i = r.findAsset(.loc, s.loc).?;
        _ = try r.keyOf(ui_i);
        _ = try r.keyOf(loc_i);
        if (r.diags.errors != 0) return null;
        const ui = (try r.objectOf(ui_i)) orelse return null;
        const loc = (try r.objectOf(loc_i)) orelse return null;
        var out: GlyphInputs = .{ .uib = "", .fonts = null, .gkloc = "" };
        const fonts_id = assets.subId(r.list[ui_i].id, "fonts");
        for (ui.entries) |e| {
            if (e.kind == .ui) out.uib = e.payload;
            if (e.kind == .ui_fonts and e.id == fonts_id) out.fonts = e.payload;
        }
        const blob_id = assets.localeId(r.list[loc_i].id, s.locale);
        for (loc.entries) |e| {
            if (e.kind == .loc_blob and e.id == blob_id) out.gkloc = e.payload;
        }
        if (out.gkloc.len == 0) {
            r.diags.err(try std.fmt.allocPrint(r.a, "{s}#glyphs/{s}", .{ s.ui, s.locale }), "{s} baked no catalog for locale '{s}'", .{ s.loc, s.locale });
            return null;
        }
        return out;
    }

    fn findTable(r: *Runner, name: []const u8) ?usize {
        for (r.list, 0..) |asset, i| {
            if (asset.kind == .config_table and std.mem.eql(u8, asset.name, name)) return i;
        }
        return null;
    }

    /// The content key of asset `i`: everything its bake depends on.
    fn keyOf(r: *Runner, i: usize) !Key {
        switch (r.key_state[i]) {
            2 => return r.keys[i],
            1 => {
                r.diags.err(r.list[i].path, "config table dependencies form a cycle", .{});
                return .{ 0, 0 };
            },
            else => {},
        }
        r.key_state[i] = 1;
        const asset = r.list[i];
        var h: cache.Hasher = .{};
        h.int(u32, cache.baker_version);
        h.key(r.identity);
        h.framed(@tagName(asset.kind));
        h.framed(try asset.settings.canonical(r.a));
        h.framed(asset.path);
        h.framed(asset.name);
        if (asset.kind == .mesh) h.int(u8, @intFromBool(r.opts.embed_mesh_images));
        // Each input is read once: its digest feeds both the content key and the files key, so an edit between two reads
        // cannot leave the object stored under a key that names other bytes than the files key recorded.
        var fh: cache.Hasher = .{};
        for (asset.files) |file| {
            h.framed(file);
            fh.framed(file);
            if (r.fileDigest(file)) |digest| {
                h.key(digest);
                fh.key(digest);
            } else |e| {
                r.diags.err(file, "cannot read: {s}", .{@errorName(e)});
                fh.int(u8, 0xff);
            }
            if (r.opts.after_key_read) |hook| hook(r.opts.after_key_read_userdata, file);
        }
        switch (asset.settings) {
            .config_table => |s| {
                if (tables.find(r.opts.tables, s.table)) |def| h.int(u64, def.schema_id);
                for (s.deps) |dep| {
                    h.framed(dep);
                    if (r.findTable(dep)) |j| h.key(try r.keyOf(j));
                }
            },
            .ui => h.key(r.ui_identity),
            .scene => {
                // Asset references resolve against the whole root: an asset added, removed or changed in kind rebakes
                // every scene (cheap: no scene reads another asset's bytes). Scene files it instances are its deps.
                h.framed(r.opts.scenes.signature);
                for (r.list) |other| {
                    h.framed(other.path);
                    h.framed(@tagName(other.kind));
                }
            },
            .glyph_atlas => |s| {
                // What the atlas is baked from: the bundle's baked bytes (not its key, which changes once its dependency
                // record exists) and this locale's catalog alone, so editing another locale's text leaves it cached.
                h.key(r.glyph_identity);
                const inputs = (try r.glyphInputs(s)) orelse {
                    r.key_state[i] = 2;
                    r.keys[i] = .{ 0, 0 };
                    return r.keys[i];
                };
                h.framed(inputs.uib);
                h.framed(inputs.fonts orelse "");
                h.framed(inputs.gkloc);
            },
            else => {},
        }
        r.base_keys[i] = h.final();
        r.file_keys[i] = fh.final();
        // A UI bundle also depends on files its bake read outside its folder (palette, textures, font map). The last bake
        // recorded them in `deps/<base key>.txt`; their contents join the key. No record yet: the base key, which has no
        // object, so the bundle bakes and records its files.
        r.keys[i] = if (usesDeps(asset.kind)) try r.uiKey(r.base_keys[i]) else r.base_keys[i];
        r.key_state[i] = 2;
        return r.keys[i];
    }

    /// A hash of the contents of asset `i`'s input files (null-key marker for a file that cannot be read).
    fn filesKey(r: *Runner, i: usize) !Key {
        var h: cache.Hasher = .{};
        for (r.list[i].files) |file| {
            h.framed(file);
            if (r.fileDigest(file)) |digest| h.key(digest) else |_| h.int(u8, 0xff);
        }
        return h.final();
    }

    /// The digest of one input file's bytes.
    fn fileDigest(r: *Runner, file: []const u8) !Key {
        var h: cache.Hasher = .{};
        try cache.hashFile(r.gpa, r.io, r.root, file, &h);
        return h.final();
    }

    fn uiKey(r: *Runner, base: Key) !Key {
        const dir = r.cache_dir orelse return base;
        const text = dir.readFileAlloc(r.io, try cache.depsPath(r.a, base), r.a, .limited(16 << 20)) catch return base;
        return r.depsKey(base, try cache.decodeDeps(r.a, text));
    }

    /// The base key and the content of each dependency file (or the fact that it is gone).
    fn depsKey(r: *Runner, base: Key, files: []const []const u8) !Key {
        var h: cache.Hasher = .{};
        h.framed("ui-deps");
        h.key(base);
        h.int(u64, files.len);
        for (files) |file| {
            h.framed(file);
            // Recorded relative to the asset root, or absolute for files outside it.
            const dir = if (std.fs.path.isAbsolute(file)) Io.Dir.cwd() else r.root;
            const data = dir.readFileAlloc(r.io, file, r.gpa, .limited(1 << 31)) catch {
                h.int(u8, 0);
                continue;
            };
            defer r.gpa.free(data);
            h.int(u8, 1);
            h.framed(data);
        }
        return h.final();
    }

    fn aggregateKey(r: *Runner) Key {
        var h: cache.Hasher = .{};
        h.int(u32, cache.baker_version);
        h.key(r.identity);
        h.int(u64, r.list.len);
        // Only when something is sealed, so a root that seals nothing keeps its state with or without a key at hand.
        const any_seal = for (r.list) |asset| {
            if (asset.seal) break true;
        } else false;
        if (any_seal) if (r.opts.seal_key) |*key| h.key(seal_tool.fingerprint(key));
        for (r.list, r.keys) |asset, k| {
            h.framed(asset.path);
            h.framed(asset.pack);
            h.framed(asset.name);
            // Mixed in only when set, so a root that seals nothing keeps the state it had before sealing existed.
            if (asset.seal) h.int(u8, 1);
            h.key(k);
        }
        return h.final();
    }

    /// Baked asset `i`: from the cache when intact, else baked now (and stored unless this is a check). Null after
    /// failure, with diagnostics recorded.
    fn objectOf(r: *Runner, i: usize) !?cache.Object {
        if (r.objects[i]) |o| return o;
        const asset = &r.list[i];
        if (r.cache_dir) |dir| {
            const path = try cache.objectPath(r.a, r.keys[i]);
            if (dir.readFileAlloc(r.io, path, r.a, .limited(1 << 31))) |bytes| {
                if (try cache.decodeObject(r.a, bytes)) |o| {
                    r.objects[i] = o;
                    r.cached += 1;
                    if (r.opts.verbose) try r.out_w.print("  cached {s}\n", .{asset.path});
                    r.diags.addTextLines(asset.path, .warn, o.notes);
                    return o;
                }
            } else |_| {}
        }

        var dep_blobs: std.ArrayList(kinds.Context.DepBlob) = .empty;
        if (asset.settings == .config_table) {
            for (asset.settings.config_table.deps) |dep| {
                const j = r.findTable(dep) orelse continue;
                const dep_obj = (try r.objectOf(j)) orelse return null;
                try dep_blobs.append(r.a, .{ .name = dep, .bytes = dep_obj.entries[0].payload });
            }
        }
        if (asset.settings == .glyph_atlas) {
            const inputs = (try r.glyphInputs(asset.settings.glyph_atlas)) orelse return null;
            try dep_blobs.append(r.a, .{ .name = "uib", .bytes = inputs.uib });
            if (inputs.fonts) |f| try dep_blobs.append(r.a, .{ .name = "fonts", .bytes = f });
            try dep_blobs.append(r.a, .{ .name = "gkloc", .bytes = inputs.gkloc });
        }
        const scratch = try std.fmt.allocPrint(r.a, "{s}/{s}/{s}-{x:0>16}", .{ r.cache_path, r.scratchRoot(), cache.keyHex(r.keys[i]), r.token });
        var ctx: kinds.Context = .{
            .a = r.a,
            .gpa = r.gpa,
            .io = r.io,
            .root = r.root,
            .root_path = r.opts.source,
            .tmp_dir = scratch,
            .asset = asset,
            .diags = &r.diags,
            .ui_bake = r.opts.ui_bake,
            .glyph_bake = r.opts.glyph_bake,
            .tables = r.opts.tables,
            .dep_blobs = dep_blobs.items,
            .embed_mesh_images = r.opts.embed_mesh_images,
            .list = r.list,
            .scenes = r.opts.scenes,
        };
        // What a UI bundle read last time, hashed now: compared after the bake (an edit inside the bake changes it).
        const recorded = if (usesDeps(asset.kind) and !r.opts.check) try r.recordedDeps(r.base_keys[i]) else null;
        const deps_before: ?Key = if (recorded) |list| try r.depsKey(r.base_keys[i], list) else null;
        if (r.opts.before_bake) |hook| hook(r.opts.before_bake_userdata, asset.path);
        const started = Io.Timestamp.now(r.io, .real);
        const o = kinds.bake(&ctx) catch |e| switch (e) {
            error.BakeFailed => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        r.baked += 1;
        if (r.opts.verbose) try r.out_w.print("  baked  {s} ({s})\n", .{ asset.path, @tagName(asset.kind) });
        r.objects[i] = o;
        if (!r.opts.check) {
            // The key was computed at the start of the run. An input edited since then (the watcher's save-and-undo) means the
            // bake may have read either version: use the result now, but never store it under a key that names other bytes.
            const edited_files = !std.meta.eql(try r.filesKey(i), r.file_keys[i]);
            const edited_deps = if (deps_before) |before| !std.meta.eql(try r.depsKey(r.base_keys[i], recorded.?), before) else false;
            const edited_new = usesDeps(asset.kind) and r.newDepTouched(asset, o.deps, recorded orelse &.{}, o.missing, started);
            if (edited_files or edited_deps or edited_new) {
                // The result may mix old and new content: using it is fine, but recording it under the new content's key
                // would serve it as current later.
                r.unstable = true;
                r.diags.warn(asset.path, "an input changed while the asset was being baked; the result is not cached, bake again", .{});
                return o;
            }
            if (usesDeps(asset.kind)) {
                // Record what the bake read, and key the object by it, so the next run notices a change in any of it.
                const record = try cache.encodeDeps(r.a, o.deps);
                r.storeFile(try cache.depsPath(r.a, r.base_keys[i]), record);
                r.keys[i] = try r.depsKey(r.base_keys[i], try cache.decodeDeps(r.a, record));
            }
            r.storeFile(try cache.objectPath(r.a, r.keys[i]), try cache.encodeObject(r.a, o));
        }
        return o;
    }

    /// The dependency list the last bake of this bundle recorded, or null when there is none.
    fn recordedDeps(r: *Runner, base: Key) !?[]const []const u8 {
        const dir = r.cache_dir orelse return null;
        const text = dir.readFileAlloc(r.io, try cache.depsPath(r.a, base), r.a, .limited(16 << 20)) catch return null;
        return try cache.decodeDeps(r.a, text);
    }

    /// Files the bake read that the previous record did not list (a bundle's first bake, or a newly referenced texture)
    /// cannot be compared with a hash from before the bake; for them the file time is the only evidence. One that is
    /// gone was deleted after the bake read it, unless the tool reported it probed and absent (`missing`).
    fn newDepTouched(r: *Runner, asset: *const project.Asset, deps: []const []const u8, known: []const []const u8, missing: []const []const u8, started: Io.Timestamp) bool {
        _ = asset;
        const now = Io.Timestamp.now(r.io, .real).nanoseconds;
        for (deps) |f| {
            if (contains(known, f)) continue;
            const dir = if (std.fs.path.isAbsolute(f)) Io.Dir.cwd() else r.root;
            // A file the tool probed and found absent, still absent, was not edited: its later creation changes the
            // dependency key instead.
            const stat = dir.statFile(r.io, f, .{}) catch |e| switch (e) {
                error.FileNotFound => if (contains(missing, f)) continue else return true,
                else => return true,
            };
            if (mtimeInBakeWindow(stat.mtime.nanoseconds, started.nanoseconds, now)) return true;
        }
        return false;
    }

    /// Stores a cache file atomically. The cache is advisory: a failure costs a rebake next time, so it is a warning.
    fn storeFile(r: *Runner, path: []const u8, bytes: []const u8) void {
        const dir = r.cache_dir orelse return;
        atomicWrite(r.io, dir, path, bytes) catch |e| r.diags.warn(r.cache_path, "cannot store '{s}' in the cache: {s}", .{ path, @errorName(e) });
    }

    /// A mesh names its texture images by project path. Each must be a standalone `texture` asset of the project, in any
    /// pack (the game loads the texture's pack before it uses the mesh). A file that merely exists (ignored, forced to
    /// another kind, inside a sprite set) would otherwise be a dangling reference at runtime. This runs on cached meshes
    /// too, because the project around a mesh changes without the mesh changing.
    fn checkMeshImages(r: *Runner) !void {
        for (r.list, 0..) |asset, i| {
            if (asset.kind != .mesh) continue;
            const o = r.objects[i] orelse continue;
            const m = gk_mesh.Mesh.parse(o.entries[0].payload) catch continue;
            var k: u32 = 0;
            while (k < m.image_count) : (k += 1) {
                const uri = m.image(k).uri;
                if (r.opts.embed_mesh_images) {
                    const embedded_id = assets.idOfPath(uri);
                    var embedded = false;
                    for (o.entries) |entry| {
                        if (entry.id != embedded_id) continue;
                        if (entry.kind == .texture) {
                            embedded = true;
                        } else {
                            r.diags.err(asset.path, "embedded image '{s}' is a {s} entry, not a texture", .{ uri, @tagName(entry.kind) });
                        }
                        break;
                    }
                    if (embedded) continue;
                }
                const target = for (r.list) |other| {
                    if (std.mem.eql(u8, other.path, uri)) break other;
                } else {
                    r.diags.err(asset.path, "texture '{s}' is not an asset of this project (it is missing, ignored by an import rule, or part of a sprite set)", .{uri});
                    continue;
                };
                if (target.kind != .texture) {
                    r.diags.err(asset.path, "texture '{s}' is a {s} asset, not a texture; a mesh can only use standalone texture assets", .{ uri, @tagName(target.kind) });
                }
            }
        }
    }

    fn assemblePacks(r: *Runner, pack_names: []const []const u8) !std.ArrayList(OutFile) {
        var files: std.ArrayList(OutFile) = .empty;
        for (pack_names) |pack| {
            var entries: std.ArrayList(assets.NewEntry) = .empty;
            var sealed_bytes: u64 = 0;
            var owner: std.AutoHashMapUnmanaged(assets.Id, []const u8) = .empty;
            for (r.list, 0..) |asset, i| {
                if (!std.mem.eql(u8, asset.pack, pack)) continue;
                const o = r.objects[i].?;
                for (o.entries) |e| {
                    const got = try owner.getOrPut(r.a, e.id);
                    if (got.found_existing) {
                        r.diags.err(asset.path, "id {x:0>16} is also used by '{s}' in pack '{s}'", .{ e.id, got.value_ptr.*, pack });
                        continue;
                    }
                    got.value_ptr.* = asset.path;
                    try entries.append(r.a, .{ .id = e.id, .kind = e.kind, .flags = e.flags, .payload = e.payload, .seal = asset.seal });
                    if (asset.seal) sealed_bytes += e.payload.len;
                }
                if (asset.seal and r.opts.seal_key == null)
                    r.diags.err(asset.path, "has `.seal` set but the bake has no seal key (`--seal-key FILE`, or `seal_key` in `addAssets`; `zig build pack-key` makes one)", .{});
            }
            if (r.diags.errors != 0) continue;
            if (sealed_bytes > sealed_warn_bytes)
                r.diags.warn(pack, "{d} MiB of sealed entries: they are decrypted when the pack loads, which costs load time", .{sealed_bytes >> 20});
            const bytes = assets.buildSealed(r.a, entries.items, if (r.opts.seal_key) |*key| key else null) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    r.diags.err(pack, "cannot build pack: {s}", .{@errorName(e)});
                    continue;
                },
            };
            try files.append(r.a, .{ .name = try std.fmt.allocPrint(r.a, "{s}.gkpack", .{pack}), .bytes = bytes });
        }
        return files;
    }

    /// The entry ids of the sealed assets of each pack (empty when no asset seals).
    fn sealedIds(r: *Runner, pack_names: []const []const u8) ![]const gen.SealedIds {
        const any = for (r.list) |asset| {
            if (asset.seal) break true;
        } else false;
        if (!any) return &.{};
        var out: std.ArrayList(gen.SealedIds) = .empty;
        for (pack_names) |pack| {
            var ids: std.ArrayList(assets.Id) = .empty;
            for (r.list, 0..) |asset, i| {
                if (!asset.seal or !std.mem.eql(u8, asset.pack, pack)) continue;
                for (r.objects[i].?.entries) |e| try ids.append(r.a, e.id);
            }
            std.mem.sort(assets.Id, ids.items, {}, std.sort.asc(assets.Id));
            try out.append(r.a, .{ .pack = pack, .ids = ids.items });
        }
        return out.items;
    }

    /// Packs, `assets.zig` and the generated sources, sorted by name.
    fn assemble(r: *Runner, pack_names: []const []const u8) ![]const OutFile {
        var files = try r.assemblePacks(pack_names);
        var gens: std.ArrayList(gen.GenFile) = .empty;
        for (r.list, 0..) |_, i| {
            for (r.objects[i].?.gens) |g| {
                try files.append(r.a, .{ .name = g.name, .bytes = g.bytes });
                try gens.append(r.a, .{ .asset_index = i, .name = g.name });
            }
        }
        try files.append(r.a, .{ .name = "assets.zig", .bytes = try gen.render(r.a, r.list, gens.items, pack_names, try r.sealedIds(pack_names)) });
        std.mem.sort(OutFile, files.items, {}, struct {
            fn less(_: void, x: OutFile, y: OutFile) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        // Output names must differ on case-insensitive file systems too (macOS, Windows).
        var lowered: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (files.items, 0..) |f, i| {
            if (!outputs.validName(f.name)) r.diags.err(f.name, "invalid output name", .{});
            if (i > 0 and std.mem.eql(u8, files.items[i - 1].name, f.name)) r.diags.err(f.name, "two assets generate this file", .{});
            const seen = try lowered.getOrPut(r.a, try std.ascii.allocLowerString(r.a, f.name));
            if (seen.found_existing and !std.mem.eql(u8, seen.value_ptr.*, f.name)) {
                r.diags.err(f.name, "differs only by case from the output '{s}' (they would collide on case-insensitive file systems); rename an asset or set `.name`", .{seen.value_ptr.*});
            }
            seen.value_ptr.* = f.name;
        }
        return files.items;
    }

    fn upToDate(r: *Runner, aggregate: Key, out_dir: ?Io.Dir) !bool {
        const d = out_dir orelse return false;
        const cd = r.cache_dir orelse return false;
        const text = cd.readFileAlloc(r.io, "state.txt", r.a, .limited(16 << 20)) catch return false;
        const state = (try cache.State.decode(r.a, text)) orelse return false;
        if (!std.meta.eql(state.aggregate, aggregate)) return false;
        const manifest = try outputs.readPrevious(r.a, r.io, d);
        if (manifest.len != state.files.len) return false;
        for (manifest, state.files) |name, file| if (!std.mem.eql(u8, name, file.name)) return false;
        for (state.files) |f| {
            const bytes = d.readFileAlloc(r.io, f.name, r.a, .limited(1 << 31)) catch return false;
            if (bytes.len != f.size) return false;
            if (!std.meta.eql(contentKey(bytes), f.key)) return false;
        }
        return true;
    }

    fn saveState(r: *Runner, files: []const OutFile) !void {
        const dir = r.cache_dir.?;
        var records: std.ArrayList(cache.State.FileRecord) = .empty;
        for (files) |f| try records.append(r.a, .{ .name = f.name, .key = contentKey(f.bytes), .size = f.bytes.len });
        // Keys may have changed while baking (UI bundles are keyed by their recorded files): the state holds the final ones.
        const text = try (cache.State{ .aggregate = r.aggregateKey(), .files = records.items }).encode(r.a);
        atomicWrite(r.io, dir, "state.txt", text) catch |e| return r.ioFail("write", try r.join(r.cache_path, "state.txt"), e);

        // The cache keeps exactly what this run used: whatever else is in `objects/` and `deps/` (objects of old keys,
        // files a killed run left behind) goes.
        var objects: std.StringHashMapUnmanaged(void) = .empty;
        var deps: std.StringHashMapUnmanaged(void) = .empty;
        for (r.keys, r.base_keys, r.list) |k, base, asset| {
            try objects.put(r.a, (try cache.objectPath(r.a, k))["objects/".len..], {});
            if (usesDeps(asset.kind)) try deps.put(r.a, (try cache.depsPath(r.a, base))["deps/".len..], {});
        }
        try r.prune("objects", &objects);
        try r.prune("deps", &deps);
    }

    fn prune(r: *Runner, sub: []const u8, keep: *const std.StringHashMapUnmanaged(void)) !void {
        const path = try r.join(r.cache_path, sub);
        var dir = r.cache_dir.?.openDir(r.io, sub, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return,
            else => return r.ioFail("open the cache directory", path, e),
        };
        defer dir.close(r.io);
        var doomed: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(r.io) catch |e| return r.ioFail("list the cache directory", path, e)) |entry| {
            if (!keep.contains(entry.name)) try doomed.append(r.a, try r.a.dupe(u8, entry.name));
        }
        for (doomed.items) |name| dir.deleteFile(r.io, name) catch {};
    }
};

/// How far past the end of a bake a file time may lie and still count as an edit made during it (coarse file systems
/// round times up: FAT to two seconds).
pub const mtime_slack_ns: i96 = 2 * std.time.ns_per_s;

/// Whether a file time says the file was edited while a bake that began at `started` ran until `now` (all in the same
/// clock). A time before the start is an older edit; a time further in the future than `now` plus the slack is a file
/// system or clock skew (a VM share, an archive) that says nothing about the bake, and must neither warn nor stop the
/// run from being cached.
pub fn mtimeInBakeWindow(mtime: i96, started: i96, now: i96) bool {
    return mtime > started and mtime <= now + mtime_slack_ns;
}

/// Writes `bytes` to a new unnamed file and renames it over `sub_path`: readers see the old file or the new one.
fn atomicWrite(io: Io, dir: Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
    var af = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    try af.replace(io);
}

fn contentKey(bytes: []const u8) Key {
    var h: cache.Hasher = .{};
    h.framed(bytes);
    return h.final();
}

fn sameOnDisk(a: Allocator, io: Io, dir: ?Io.Dir, f: OutFile) !bool {
    const d = dir orelse return false;
    const existing = d.readFileAlloc(io, f.name, a, .limited(1 << 31)) catch return false;
    return std.mem.eql(u8, existing, f.bytes);
}

fn dirExists(io: Io, parent: Io.Dir, path: []const u8) bool {
    parent.access(io, path, .{}) catch return false;
    return true;
}

/// Kinds whose bake reads files beyond the asset's own inputs and reports them (`cache.Object.deps`): a UI bundle's
/// palette and textures, a glTF's external buffers, a glyph atlas's font files and `glyphs.zon`, the scenes a scene
/// instances or extends. Their contents join the cache key.
fn usesDeps(kind: settings.AssetKind) bool {
    return kind == .ui or kind == .mesh or kind == .glyph_atlas or kind == .scene;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}
