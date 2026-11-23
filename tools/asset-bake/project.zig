//! Scans an asset root into a sorted list of assets: what each one is (by extension or folder suffix), where it goes
//! (pack), what it is called (name), its id and its effective import settings.
//!
//! Layout rules:
//!   - A file's kind comes from its name: `.png .jpg .jpeg` texture, `.ogg .wav .flac .mp3` audio, `.ttf .otf .ttc`
//!     font, `.fx.zon` particles, `.constants.json` config constants, `.table.json .table.csv` config table.
//!   - A folder named `*.sprites`, `*.loc` or `*.ui` is one asset (a sprite set, a loc catalog, a UI bundle). Textures
//!     and fonts inside a `*.ui` folder are also assets in their own right.
//!   - `<name>.import.zon` beside a file or folder holds its import settings; `folder.import.zon` holds defaults for the
//!     folder and everything below it.
//!   - Anything else is an error that names the file, unless a `.kind = .raw` sidecar claims it or an `ignore` default
//!     skips it. Dot files and dot folders are skipped.

const std = @import("std");
const assets = @import("gk_assets");
const settings = @import("settings.zig");
const Diags = @import("diag.zig").Diags;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const AssetKind = settings.AssetKind;

pub const defaults_file = "folder.import.zon";
pub const sidecar_suffix = ".import.zon";

pub const Asset = struct {
    /// Normalized project path, with its extension or folder suffix.
    path: []const u8,
    kind: AssetKind,
    is_dir: bool,
    /// The generated identifier.
    name: []const u8,
    pack: []const u8,
    id: assets.Id,
    /// Project-relative paths of every input file, sorted.
    files: []const []const u8,
    settings: settings.Effective,
};

pub const Project = struct {
    assets: []const Asset,
};

const suffixes = [_]struct { []const u8, AssetKind }{
    .{ ".png", .texture },            .{ ".jpg", .texture },  .{ ".jpeg", .texture },
    .{ ".ogg", .audio },              .{ ".wav", .audio },    .{ ".flac", .audio },
    .{ ".mp3", .audio },              .{ ".ttf", .font },     .{ ".otf", .font },
    .{ ".ttc", .font },               .{ ".fx.zon", .particles },
    .{ ".constants.json", .config_constants },
    .{ ".table.json", .config_table }, .{ ".table.csv", .config_table },
};

const dir_suffixes = [_]struct { []const u8, AssetKind }{
    .{ ".sprites", .sprite_set }, .{ ".loc", .loc }, .{ ".ui", .ui },
};

pub const Classified = struct { kind: AssetKind, stem: []const u8 };

pub fn classifyFile(name: []const u8) ?Classified {
    for (suffixes) |s| {
        if (name.len > s[0].len and std.ascii.endsWithIgnoreCase(name, s[0])) return .{ .kind = s[1], .stem = name[0 .. name.len - s[0].len] };
    }
    return null;
}

pub fn classifyDir(name: []const u8) ?Classified {
    for (dir_suffixes) |s| {
        if (name.len > s[0].len and std.ascii.endsWithIgnoreCase(name, s[0])) return .{ .kind = s[1], .stem = name[0 .. name.len - s[0].len] };
    }
    return null;
}

/// A Zig-identifier-safe version of `raw`: other characters become `_`, a leading digit gets a `_` prefix.
pub fn identifier(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out = try a.alloc(u8, raw.len + 1);
    var n: usize = 0;
    if (raw.len == 0 or std.ascii.isDigit(raw[0])) {
        out[0] = '_';
        n = 1;
    }
    for (raw) |c| {
        out[n] = if (std.ascii.isAlphanumeric(c) or c == '_') c else '_';
        n += 1;
    }
    return out[0..n];
}

pub fn validPackName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

const Scanner = struct {
    a: Allocator,
    io: Io,
    root: Io.Dir,
    diags: *Diags,
    found: std.ArrayList(Asset) = .empty,

    const Entry = struct { name: []const u8, kind: Io.File.Kind };

    fn list(s: *Scanner, dir: Io.Dir) ![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(s.io)) |e| try entries.append(s.a, .{ .name = try s.a.dupe(u8, e.name), .kind = e.kind });
        std.mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, x: Entry, y: Entry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        return entries.items;
    }

    fn readOptional(s: *Scanner, dir: Io.Dir, name: []const u8) !?[:0]const u8 {
        const data = dir.readFileAllocOptions(s.io, name, s.a, .limited(1 << 20), .of(u8), 0) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        return data;
    }

    fn join(s: *Scanner, rel: []const u8, name: []const u8) ![]const u8 {
        return if (rel.len == 0) try s.a.dupe(u8, name) else try std.fmt.allocPrint(s.a, "{s}/{s}", .{ rel, name });
    }

    fn parseZon(s: *Scanner, comptime T: type, path: []const u8, source: [:0]const u8, ignore_unknown: bool) ?T {
        var diag: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(T, .{ .gpa = s.a, .arena = s.a, .source = source, .diagnostics = &diag, .ignore_unknown_fields = ignore_unknown }) catch |e| switch (e) {
            error.OutOfMemory => @panic("out of memory"),
            error.ParseZon => {
                var buf: std.Io.Writer.Allocating = .init(s.a);
                buf.writer.print("{f}", .{diag.fmt(path)}) catch @panic("out of memory");
                s.diags.addTextLines(path, .err, buf.written());
                return null;
            },
        };
    }

    fn scanDir(s: *Scanner, dir: Io.Dir, rel: []const u8, layers_in: settings.Layers, quiet: bool) !void {
        var layers = layers_in;
        if (try s.readOptional(dir, defaults_file)) |source| {
            const path = try s.join(rel, defaults_file);
            if (s.parseZon(settings.Defaults, path, source, false)) |d| layers = try layers.apply(s.a, d);
        }
        const entries = try s.list(dir);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |e| try names.put(s.a, e.name, {});

        for (entries) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            if (std.mem.endsWith(u8, e.name, sidecar_suffix)) {
                const target = e.name[0 .. e.name.len - sidecar_suffix.len];
                if (std.mem.eql(u8, e.name, defaults_file)) continue;
                if (!names.contains(target)) s.diags.err(try s.join(rel, e.name), "settings for '{s}', which does not exist here", .{target});
                continue;
            }
            if (matchesAny(e.name, layers.ignore)) continue;
            const path = try s.join(rel, e.name);
            switch (e.kind) {
                .directory => {
                    var sub = try dir.openDir(s.io, e.name, .{ .iterate = true });
                    defer sub.close(s.io);
                    if (classifyDir(e.name)) |c| {
                        try s.addAsset(dir, sub, path, e.name, true, c, layers);
                        // A UI folder's images and fonts are assets too; everything else in it belongs to the UI bundle.
                        if (c.kind == .ui) try s.scanDir(sub, path, layers, true);
                    } else try s.scanDir(sub, path, layers, quiet);
                },
                .file, .sym_link => {
                    const classified = classifyFile(e.name);
                    if (classified == null and quiet and !names.contains(try std.fmt.allocPrint(s.a, "{s}{s}", .{ e.name, sidecar_suffix }))) continue;
                    try s.addAsset(dir, null, path, e.name, false, classified, layers);
                },
                else => {},
            }
        }
    }

    fn addAsset(s: *Scanner, dir: Io.Dir, sub: ?Io.Dir, path: []const u8, name: []const u8, is_dir: bool, classified: ?Classified, layers: settings.Layers) !void {
        if (std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) {
            s.diags.err(path, "file names must be UTF-8 without backslashes", .{});
            return;
        }
        const sidecar_name = try std.fmt.allocPrint(s.a, "{s}{s}", .{ name, sidecar_suffix });
        const sidecar_path = try std.fmt.allocPrint(s.a, "{s}{s}", .{ path, sidecar_suffix });
        const sidecar = try s.readOptional(dir, sidecar_name);

        var kind: AssetKind = undefined;
        var stem: []const u8 = std.fs.path.stem(name);
        var forced = false;
        if (sidecar) |source| {
            const probe = s.parseZon(settings.CommonProbe, sidecar_path, source, true) orelse return;
            if (probe.kind) |k| if (k != .auto) {
                forced = true;
                kind = std.meta.stringToEnum(AssetKind, @tagName(k)).?;
            };
        }
        if (classified) |c| {
            stem = c.stem;
            if (!forced) kind = c.kind;
        } else if (!forced) {
            s.diags.err(path, "unknown asset kind: no import rule for this {s}; add a '{s}' with `.kind = .raw`, or list it under `.ignore` in {s}", .{ if (is_dir) "folder" else "file", sidecar_name, defaults_file });
            return;
        }
        if (is_dir != (kind == .sprite_set or kind == .loc or kind == .ui)) {
            s.diags.err(path, "kind '{s}' {s}", .{ @tagName(kind), if (is_dir) "applies to files, not folders" else "needs a folder named *.sprites, *.loc or *.ui" });
            return;
        }

        var effective: settings.Effective = undefined;
        var common: settings.Partial(settings.Common) = .{};
        switch (kind) {
            inline else => |k| {
                const K = settings.Of(k);
                var layered = @field(layers, @tagName(k));
                if (sidecar) |source| {
                    const side = s.parseZon(settings.Sidecar(k), sidecar_path, source, false) orelse return;
                    var own: settings.Partial(K) = .{};
                    inline for (@typeInfo(K).@"struct".field_names) |f| @field(own, f) = @field(side, f);
                    settings.overlay(&layered, own);
                    common = .{ .pack = side.pack, .name = side.name, .kind = null };
                }
                effective = @unionInit(settings.Effective, @tagName(k), settings.finish(K, layered));
            },
        }

        const pack = if (common.pack) |p| (if (p.len != 0) p else null) else null;
        const chosen_pack = pack orelse (if (layers.pack.len != 0) layers.pack else "main");
        if (!validPackName(chosen_pack)) {
            s.diags.err(path, "pack name '{s}' must be letters, digits, '_' or '-'", .{chosen_pack});
            return;
        }
        const chosen_name = if (common.name) |n| (if (n.len != 0) n else stem) else stem;
        const files = if (sub) |d| try s.listFiles(d, path) else try s.a.dupe([]const u8, &.{path});
        try s.found.append(s.a, .{
            .path = path,
            .kind = kind,
            .is_dir = is_dir,
            .name = try identifier(s.a, chosen_name),
            .pack = try s.a.dupe(u8, chosen_pack),
            .id = assets.idOfPath(path),
            .files = files,
            .settings = effective,
        });
    }

    fn listFiles(s: *Scanner, dir: Io.Dir, rel: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var walker = try dir.walk(s.a);
        defer walker.deinit();
        while (try walker.next(s.io)) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (hiddenPath(e.path) or std.mem.endsWith(u8, e.basename, sidecar_suffix)) continue;
            try out.append(s.a, try s.join(rel, e.path));
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return out.items;
    }
};

fn hiddenPath(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (p.len != 0 and p[0] == '.') return true;
    return false;
}

fn matchesAny(name: []const u8, patterns: []const []const u8) bool {
    for (patterns) |p| if (p.len != 0 and std.mem.endsWith(u8, name, p)) return true;
    return false;
}

/// Scans `root` (opened with `.iterate = true`). Problems go to `diags`; the returned assets are sorted by path and free
/// of id and name collisions (a collision is reported and the later asset dropped).
pub fn scan(a: Allocator, io: Io, root: Io.Dir, diags: *Diags) !Project {
    var s: Scanner = .{ .a = a, .io = io, .root = root, .diags = diags };
    try s.scanDir(root, "", .{}, false);
    std.mem.sort(Asset, s.found.items, {}, struct {
        fn less(_: void, x: Asset, y: Asset) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var kept: std.ArrayList(Asset) = .empty;
    var by_id: std.AutoHashMapUnmanaged(assets.Id, []const u8) = .empty;
    var by_name: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (s.found.items) |asset| {
        if (by_id.get(asset.id)) |other| {
            diags.err(asset.path, "asset id {x} collides with '{s}'; rename one of them", .{ asset.id, other });
            continue;
        }
        const key = try std.fmt.allocPrint(a, "{s}/{s}", .{ @tagName(asset.kind), asset.name });
        if (by_name.get(key)) |other| {
            diags.err(asset.path, "generated name '{s}' is already used by '{s}' ({s}); set `.name` in its import settings", .{ asset.name, other, @tagName(asset.kind) });
            continue;
        }
        try by_id.put(a, asset.id, asset.path);
        try by_name.put(a, key, asset.path);
        try kept.append(a, asset);
    }
    return .{ .assets = kept.items };
}

test "classification" {
    try std.testing.expectEqual(AssetKind.texture, classifyFile("a.PNG").?.kind);
    try std.testing.expectEqualStrings("hero.idle", classifyFile("hero.idle.png").?.stem);
    try std.testing.expectEqual(AssetKind.particles, classifyFile("spark.fx.zon").?.kind);
    try std.testing.expectEqual(AssetKind.config_table, classifyFile("units.table.csv").?.kind);
    try std.testing.expect(classifyFile("notes.txt") == null);
    try std.testing.expect(classifyFile(".png") == null);
    try std.testing.expectEqual(AssetKind.loc, classifyDir("ui.loc").?.kind);
    try std.testing.expect(classifyDir("plain") == null);
}

test "identifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("hero_idle", try identifier(a, "hero.idle"));
    try std.testing.expectEqualStrings("_2x", try identifier(a, "2x"));
    try std.testing.expectEqualStrings("_", try identifier(a, ""));
}

test "scan layers defaults, sidecars, ignores and collisions" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = tmp.dir;
    try d.createDirPath(io, "art/hero.sprites");
    try d.createDirPath(io, "audio");
    try d.writeFile(io, .{ .sub_path = "folder.import.zon", .data = ".{ .pack = \"main\", .ignore = .{ \".psd\" } }" });
    try d.writeFile(io, .{ .sub_path = "art/folder.import.zon", .data = ".{ .texture = .{ .astc = .@\"4x4\", .mips = true } }" });
    try d.writeFile(io, .{ .sub_path = "art/a.png", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "art/a.png.import.zon", .data = ".{ .mips = false, .pack = \"boot\" }" });
    try d.writeFile(io, .{ .sub_path = "art/b.png", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "art/skip.psd", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "art/hero.sprites/f.png", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "audio/a.ogg", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "audio/blob.dat", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "audio/blob.dat.import.zon", .data = ".{ .kind = .raw, .name = \"payload\" }" });

    var diags = Diags.init(a);
    const proj = try scan(a, io, d, &diags);
    try std.testing.expectEqual(@as(u32, 0), diags.errors);
    try std.testing.expectEqual(@as(usize, 5), proj.assets.len);
    // Sorted by path: art/a.png, art/b.png, art/hero.sprites, audio/a.ogg, audio/blob.dat
    const a_png = proj.assets[0];
    try std.testing.expectEqualStrings("art/a.png", a_png.path);
    try std.testing.expectEqualStrings("boot", a_png.pack);
    try std.testing.expectEqual(settings.Astc.@"4x4", a_png.settings.texture.astc);
    try std.testing.expect(!a_png.settings.texture.mips);
    try std.testing.expect(proj.assets[1].settings.texture.mips);
    try std.testing.expectEqualStrings("main", proj.assets[1].pack);
    try std.testing.expectEqual(AssetKind.sprite_set, proj.assets[2].kind);
    try std.testing.expectEqual(@as(usize, 1), proj.assets[2].files.len);
    try std.testing.expectEqualStrings("payload", proj.assets[4].name);
    try std.testing.expectEqual(AssetKind.raw, proj.assets[4].kind);
    try std.testing.expectEqual(assets.idOfPath("art/b.png"), proj.assets[1].id);

    // Unknown file, orphan sidecar and an unknown sidecar key are errors that name the file.
    try d.writeFile(io, .{ .sub_path = "audio/what.xyz", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "audio/ghost.ogg.import.zon", .data = ".{}" });
    try d.writeFile(io, .{ .sub_path = "audio/a.ogg.import.zon", .data = ".{ .nope = 1 }" });
    var bad = Diags.init(a);
    _ = try scan(a, io, d, &bad);
    try std.testing.expectEqual(@as(u32, 3), bad.errors);
    var out: std.Io.Writer.Allocating = .init(a);
    try bad.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "audio/what.xyz: error: unknown asset kind") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "audio/ghost.ogg.import.zon: error: settings for 'ghost.ogg'") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "audio/a.ogg.import.zon") != null);
}
