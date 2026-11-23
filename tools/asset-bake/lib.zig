//! The incremental asset bake: scan, key, bake what changed, assemble packs, write outputs.
//!
//! Output directory (OUT): `<pack>.gkpack` per pack, `assets.zig` (typed ids), `gen/*.zig` (per-asset generated
//! sources) and `asset-bake.outputs`. Cache directory: `objects/<key>.gkobj`, `state.txt` and its own manifest.
//! Every collection is sorted before it is used, so equal inputs give byte-identical outputs.

const std = @import("std");
const assets = @import("gk_assets");
const settings = @import("settings.zig");
const project = @import("project.zig");
const kinds = @import("kinds.zig");
const cache = @import("cache.zig");
const outputs = @import("outputs.zig");
const gen = @import("gen.zig");
const tables = @import("tables.zig");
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
    /// The `ui-bake` executable (the gabkit_ui package); needed only when the root holds `*.ui` folders.
    ui_bake: ?[]const u8 = null,
    /// Packs that must exist (have at least one asset); a missing one is an error.
    require_packs: []const []const u8 = &.{},
    /// Config table schemas this baker links.
    tables: []const tables.TableDef = &.{},
    /// Identity of the baker build, folded into every key so a changed baker rebakes everything.
    identity: Key = .{ 0, 0 },
};

pub const Status = enum { ok, errors, out_of_date };

pub const Outcome = struct {
    status: Status,
    assets: u32 = 0,
    packs: u32 = 0,
    baked: u32 = 0,
    cached: u32 = 0,
    written: u32 = 0,
    removed: u32 = 0,
    /// Nothing was baked, read or written: the aggregate key and the output files matched the last run.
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

const Runner = struct {
    gpa: Allocator,
    a: Allocator,
    io: Io,
    opts: Options,
    diags: Diags,
    out_w: *Io.Writer,
    root: Io.Dir = undefined,
    cache_dir: Io.Dir = undefined,
    list: []const project.Asset = &.{},
    keys: []Key = &.{},
    key_state: []u8 = &.{},
    objects: []?cache.Object = &.{},
    ui_identity: Key = .{ 0, 0 },
    baked: u32 = 0,
    cached: u32 = 0,

    fn go(r: *Runner) !Outcome {
        const cwd = Io.Dir.cwd();
        r.root = cwd.openDir(r.io, r.opts.source, .{ .iterate = true }) catch |e| {
            r.diags.err(r.opts.source, "cannot open the asset root: {s}", .{@errorName(e)});
            return .{ .status = .errors };
        };
        const proj = try project.scan(r.a, r.io, r.root, &r.diags);
        r.list = proj.assets;
        var out: Outcome = .{ .status = .ok, .assets = @intCast(r.list.len) };
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        const pack_names = try r.packNames();
        out.packs = @intCast(pack_names.len);
        for (r.opts.require_packs) |want| {
            if (!contains(pack_names, want)) r.diags.err(r.opts.source, "pack '{s}' is required but no asset belongs to it", .{want});
        }
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        const cache_path = r.opts.cache orelse try std.fs.path.join(r.a, &.{ r.opts.out, ".asset-cache" });
        if (!r.opts.check) {
            try cwd.createDirPath(r.io, r.opts.out);
            try cwd.createDirPath(r.io, try std.fs.path.join(r.a, &.{ cache_path, "objects" }));
        }
        r.cache_dir = cwd.openDir(r.io, cache_path, .{}) catch |e| switch (e) {
            error.FileNotFound => blk: {
                // check mode with no cache yet: nothing is cached, nothing is written.
                break :blk cwd;
            },
            else => return e,
        };
        const cache_missing = r.opts.check and !dirExists(r.io, cwd, cache_path);

        if (r.opts.ui_bake) |exe| {
            var h: cache.Hasher = .{};
            cache.hashFile(r.gpa, r.io, cwd, exe, &h) catch |e| {
                r.diags.err(exe, "cannot read the UI baker: {s}", .{@errorName(e)});
                return .{ .status = .errors, .assets = out.assets };
            };
            r.ui_identity = h.final();
        }

        r.keys = try r.a.alloc(Key, r.list.len);
        r.key_state = try r.a.alloc(u8, r.list.len);
        @memset(r.key_state, 0);
        r.objects = try r.a.alloc(?cache.Object, r.list.len);
        @memset(r.objects, null);
        for (0..r.list.len) |i| _ = try r.keyOf(i);
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets };

        const aggregate = r.aggregateKey();
        const out_dir_path = r.opts.out;
        var out_dir = cwd.openDir(r.io, out_dir_path, .{}) catch |e| switch (e) {
            error.FileNotFound => blk: {
                if (!r.opts.check) return e;
                break :blk null;
            },
            else => return e,
        };
        defer if (out_dir) |*d| d.close(r.io);

        // Fast path: the last run's aggregate key matches and its outputs are intact.
        if (!cache_missing) if (try r.upToDate(aggregate, out_dir)) {
            out.up_to_date = true;
            try r.out_w.print("asset-bake: up to date ({d} assets, {d} packs, nothing to do)\n", .{ out.assets, out.packs });
            try r.out_w.flush();
            return out;
        };

        for (0..r.list.len) |i| _ = try r.objectOf(i);
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets, .baked = r.baked, .cached = r.cached };

        const files = try r.assemble(pack_names);
        if (r.diags.errors != 0) return .{ .status = .errors, .assets = out.assets, .baked = r.baked, .cached = r.cached };

        out.baked = r.baked;
        out.cached = r.cached;
        var names: std.ArrayList([]const u8) = .empty;
        for (files) |f| try names.append(r.a, f.name);

        if (r.opts.check) {
            var pending: u32 = 0;
            for (files) |f| {
                if (!(try sameOnDisk(r.a, r.io, out_dir, f))) {
                    pending += 1;
                    if (r.opts.verbose) try r.out_w.print("  would write {s}\n", .{f.name});
                }
            }
            if (out_dir) |d| {
                const previous = try outputs.readPrevious(r.a, r.io, d);
                for (previous) |p| if (!contains(names.items, p)) {
                    pending += 1;
                    if (r.opts.verbose) try r.out_w.print("  would remove {s}\n", .{p});
                };
            }
            out.written = pending;
            out.status = if (pending == 0 and r.baked == 0) .ok else .out_of_date;
            if (pending == 0 and r.baked != 0) out.status = .out_of_date;
            try r.out_w.print("asset-bake: {s} ({d} assets, {d} would bake, {d} outputs would change)\n", .{
                if (out.status == .ok) "ok" else "out of date", out.assets, r.baked, pending,
            });
            try r.out_w.flush();
            return out;
        }

        var d = out_dir.?;
        try d.createDirPath(r.io, "gen");
        for (files) |f| {
            if (try sameOnDisk(r.a, r.io, d, f)) continue;
            try d.writeFile(r.io, .{ .sub_path = f.name, .data = f.bytes });
            out.written += 1;
        }
        const previous = try outputs.readPrevious(r.a, r.io, d);
        out.removed = try outputs.removeStale(r.io, d, previous, names.items);
        try outputs.write(r.a, r.io, d, names.items);
        try r.saveState(aggregate, files, cache_path);

        try r.out_w.print("asset-bake: {d} assets, {d} packs: {d} baked, {d} cached; wrote {d} files, removed {d}\n", .{
            out.assets, out.packs, out.baked, out.cached, out.written, out.removed,
        });
        try r.out_w.flush();
        return out;
    }

    fn packNames(r: *Runner) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (r.list) |asset| if (!contains(names.items, asset.pack)) try names.append(r.a, asset.pack);
        std.mem.sort([]const u8, names.items, {}, outputs.lessThan);
        return names.items;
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
        h.key(r.opts.identity);
        h.framed(@tagName(asset.kind));
        h.framed(try asset.settings.canonical(r.a));
        h.framed(asset.path);
        h.framed(asset.name);
        for (asset.files) |file| {
            h.framed(file);
            cache.hashFile(r.gpa, r.io, r.root, file, &h) catch |e| {
                r.diags.err(file, "cannot read: {s}", .{@errorName(e)});
            };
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
            else => {},
        }
        r.keys[i] = h.final();
        r.key_state[i] = 2;
        return r.keys[i];
    }

    fn aggregateKey(r: *Runner) Key {
        var h: cache.Hasher = .{};
        h.int(u32, cache.baker_version);
        h.key(r.opts.identity);
        h.int(u64, r.list.len);
        for (r.list, r.keys) |asset, k| {
            h.framed(asset.path);
            h.framed(asset.pack);
            h.framed(asset.name);
            h.key(k);
        }
        return h.final();
    }

    /// Baked asset `i`: from the cache when intact, else baked now (and stored unless this is a check). Null after
    /// failure, with diagnostics recorded.
    fn objectOf(r: *Runner, i: usize) !?cache.Object {
        if (r.objects[i]) |o| return o;
        const asset = &r.list[i];
        const path = try cache.objectPath(r.a, r.keys[i]);
        if (r.cache_dir.readFileAlloc(r.io, path, r.a, .limited(1 << 31))) |bytes| {
            if (try cache.decodeObject(r.a, bytes)) |o| {
                r.objects[i] = o;
                r.cached += 1;
                if (r.opts.verbose) try r.out_w.print("  cached {s}\n", .{asset.path});
                r.diags.addTextLines(asset.path, .warn, o.notes);
                return o;
            }
        } else |_| {}

        var dep_blobs: std.ArrayList(kinds.Context.DepBlob) = .empty;
        if (asset.settings == .config_table) {
            for (asset.settings.config_table.deps) |dep| {
                const j = r.findTable(dep) orelse continue;
                const dep_obj = (try r.objectOf(j)) orelse return null;
                try dep_blobs.append(r.a, .{ .name = dep, .bytes = dep_obj.entries[0].payload });
            }
        }
        var ctx: kinds.Context = .{
            .a = r.a,
            .gpa = r.gpa,
            .io = r.io,
            .root = r.root,
            .root_path = r.opts.source,
            .cache_path = r.opts.cache orelse try std.fs.path.join(r.a, &.{ r.opts.out, ".asset-cache" }),
            .asset = asset,
            .diags = &r.diags,
            .ui_bake = r.opts.ui_bake,
            .tables = r.opts.tables,
            .dep_blobs = dep_blobs.items,
        };
        const o = kinds.bake(&ctx) catch |e| switch (e) {
            error.BakeFailed => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        r.baked += 1;
        if (r.opts.verbose) try r.out_w.print("  baked  {s} ({s})\n", .{ asset.path, @tagName(asset.kind) });
        r.objects[i] = o;
        if (!r.opts.check) try r.store(path, o);
        return o;
    }

    fn store(r: *Runner, path: []const u8, o: cache.Object) !void {
        const bytes = try cache.encodeObject(r.a, o);
        const tmp = try std.fmt.allocPrint(r.a, "{s}.tmp", .{path});
        try r.cache_dir.writeFile(r.io, .{ .sub_path = tmp, .data = bytes });
        try r.cache_dir.rename(tmp, r.cache_dir, path, r.io);
    }

    /// Packs, `assets.zig` and the generated sources, sorted by name.
    fn assemble(r: *Runner, pack_names: []const []const u8) ![]const OutFile {
        var files: std.ArrayList(OutFile) = .empty;
        var gens: std.ArrayList(gen.GenFile) = .empty;
        for (pack_names) |pack| {
            var entries: std.ArrayList(assets.NewEntry) = .empty;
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
                    try entries.append(r.a, .{ .id = e.id, .kind = e.kind, .flags = e.flags, .payload = e.payload });
                }
            }
            if (r.diags.errors != 0) continue;
            const bytes = assets.build(r.a, entries.items) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    r.diags.err(pack, "cannot build pack: {s}", .{@errorName(e)});
                    continue;
                },
            };
            try files.append(r.a, .{ .name = try std.fmt.allocPrint(r.a, "{s}.gkpack", .{pack}), .bytes = bytes });
        }
        for (r.list, 0..) |_, i| {
            for (r.objects[i].?.gens) |g| {
                try files.append(r.a, .{ .name = g.name, .bytes = g.bytes });
                try gens.append(r.a, .{ .asset_index = i, .name = g.name });
            }
        }
        try files.append(r.a, .{ .name = "assets.zig", .bytes = try gen.render(r.a, r.list, gens.items, pack_names) });
        std.mem.sort(OutFile, files.items, {}, struct {
            fn less(_: void, x: OutFile, y: OutFile) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        for (files.items, 0..) |f, i| {
            if (!outputs.validName(f.name)) r.diags.err(f.name, "invalid output name", .{});
            if (i > 0 and std.mem.eql(u8, files.items[i - 1].name, f.name)) r.diags.err(f.name, "two assets generate this file", .{});
        }
        return files.items;
    }

    fn upToDate(r: *Runner, aggregate: Key, out_dir: ?Io.Dir) !bool {
        const d = out_dir orelse return false;
        const text = r.cache_dir.readFileAlloc(r.io, "state.txt", r.a, .limited(16 << 20)) catch return false;
        const state = (try cache.State.decode(r.a, text)) orelse return false;
        if (!std.meta.eql(state.aggregate, aggregate)) return false;
        for (state.files) |f| {
            const bytes = d.readFileAlloc(r.io, f.name, r.a, .limited(1 << 31)) catch return false;
            if (bytes.len != f.size) return false;
            if (!std.meta.eql(contentKey(bytes), f.key)) return false;
        }
        return true;
    }

    fn saveState(r: *Runner, aggregate: Key, files: []const OutFile, cache_path: []const u8) !void {
        _ = cache_path;
        var records: std.ArrayList(cache.State.FileRecord) = .empty;
        for (files) |f| try records.append(r.a, .{ .name = f.name, .key = contentKey(f.bytes), .size = f.bytes.len });
        const text = try (cache.State{ .aggregate = aggregate, .files = records.items }).encode(r.a);
        try r.cache_dir.writeFile(r.io, .{ .sub_path = "state.txt", .data = text });

        // The cache keeps exactly the objects this run used.
        var used: std.ArrayList([]const u8) = .empty;
        for (r.keys) |k| try used.append(r.a, try cache.objectPath(r.a, k));
        std.mem.sort([]const u8, used.items, {}, outputs.lessThan);
        const previous = try outputs.readPrevious(r.a, r.io, r.cache_dir);
        _ = try outputs.removeStale(r.io, r.cache_dir, previous, used.items);
        try outputs.write(r.a, r.io, r.cache_dir, used.items);
    }
};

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

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}
