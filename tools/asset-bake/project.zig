//! Scans an asset root into a sorted list of assets: what each one is (by extension or folder suffix), where it goes
//! (pack), what it is called (name), its id and its effective import settings.
//!
//! Layout rules:
//!   - A file's kind comes from its name: `.png .jpg .jpeg` texture, `.ogg .wav .flac .mp3` audio, `.ttf .otf .ttc`
//!     font, `.gltf .glb` mesh, `.fx.zon` particles, `.scene.zon` scene, `.constants.json` config constants, `.table.json .table.csv` config table.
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
    /// Seal the entries of this asset (`.seal`, inherited down folders).
    seal: bool = false,
    id: assets.Id,
    /// Project-relative paths of every input file, sorted.
    files: []const []const u8,
    settings: settings.Effective,
    /// A texture whose `mips` setting some layer named; the mesh default (`meshTextureMips`) leaves those alone.
    mips_named: bool = false,
};

pub const Project = struct {
    assets: []const Asset,
};

const suffixes = [_]struct { []const u8, AssetKind }{
    .{ ".png", .texture },             .{ ".jpg", .texture },            .{ ".jpeg", .texture },
    .{ ".ogg", .audio },               .{ ".wav", .audio },              .{ ".flac", .audio },
    .{ ".mp3", .audio },               .{ ".ttf", .font },               .{ ".otf", .font },
    .{ ".ttc", .font },                .{ ".fx.zon", .particles },       .{ ".constants.json", .config_constants },
    .{ ".table.json", .config_table }, .{ ".table.csv", .config_table }, .{ ".gltf", .mesh },
    .{ ".glb", .mesh },                .{ ".scene.zon", .scene },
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
    scene_edit: bool = false,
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
                if (!names.contains(target))
                    s.diags.err(try s.join(rel, e.name), "settings for '{s}', which does not exist here", .{target});
                continue;
            }
            if (matchesAny(e.name, layers.ignore)) continue;
            const path = try s.join(rel, e.name);
            switch (e.kind) {
                .directory => {
                    const classified_dir = classifyDir(e.name);
                    var sub = try dir.openDir(s.io, e.name, .{ .iterate = true });
                    defer sub.close(s.io);
                    if (classified_dir) |c| {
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

    /// Read only the selected file and the settings on its path from the root.
    fn scanFile(s: *Scanner, dir: Io.Dir, rel: []const u8, remaining: []const u8, layers_in: settings.Layers, kind: AssetKind) !void {
        var layers = layers_in;
        if (try s.readOptional(dir, defaults_file)) |source| {
            const path = try s.join(rel, defaults_file);
            if (s.parseZon(settings.Defaults, path, source, false)) |d| layers = try layers.apply(s.a, d);
        }
        const slash = std.mem.indexOfScalar(u8, remaining, '/');
        const name = if (slash) |i| remaining[0..i] else remaining;
        if (name.len == 0 or name[0] == '.' or matchesAny(name, layers.ignore)) return;
        const path = try s.join(rel, name);
        if (slash) |i| {
            if (classifyDir(name)) |c| if (c.kind != .ui) return;
            var sub = try dir.openDir(s.io, name, .{});
            defer sub.close(s.io);
            return s.scanFile(sub, path, remaining[i + 1 ..], layers, kind);
        }
        const classified = classifyFile(name) orelse return;
        if (classified.kind != kind) return;
        const before = s.found.items.len;
        try s.addAsset(dir, null, path, name, false, classified, layers);
        if (s.found.items.len > before and s.found.items[s.found.items.len - 1].kind != kind) {
            const asset = s.found.pop().?;
            s.diags.err(path, "expected a {s} asset, found {s}", .{ @tagName(kind), @tagName(asset.kind) });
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
        var mips_named = false;
        switch (kind) {
            // Never scanned: the glyph atlases are added after the scan (`addGlyphAtlases`).
            .glyph_atlas => unreachable,
            inline else => |k| {
                const K = settings.Of(k);
                var layered = @field(layers, @tagName(k));
                if (sidecar) |source| {
                    const side = s.parseZon(settings.Sidecar(k), sidecar_path, source, false) orelse return;
                    var own: settings.Partial(K) = .{};
                    inline for (@typeInfo(K).@"struct".field_names) |f| @field(own, f) = @field(side, f);
                    settings.overlay(&layered, own);
                    common = .{ .pack = side.pack, .name = side.name, .kind = null, .seal = side.seal };
                }
                if (k == .texture) mips_named = layered.mips != null;
                effective = @unionInit(settings.Effective, @tagName(k), settings.finish(K, layered));
            },
        }

        const pack = if (common.pack) |p| (if (p.len != 0) p else null) else null;
        const chosen_pack = pack orelse (if (layers.pack.len != 0) layers.pack else "main");
        const seal = common.seal orelse layers.seal;
        if (!validPackName(chosen_pack)) {
            s.diags.err(path, "pack name '{s}' must be letters, digits, '_' or '-'", .{chosen_pack});
            return;
        }
        if (!s.validPathSettings(path, sidecar_path, effective)) return;
        if (sub) |d| if (effective == .sprite_set and !s.validDescriptorImage(d, path, effective.sprite_set)) return;
        const chosen_name = if (common.name) |n| (if (n.len != 0) n else stem) else stem;
        const safe_name = try identifier(s.a, chosen_name);
        const generated_name = if (s.scene_edit)
            try std.fmt.allocPrint(s.a, "{s}_{x:0>16}", .{ safe_name, assets.idOfPath(path) })
        else
            safe_name;
        const files = if (sub) |d| try s.listFiles(d, path, kind) else try s.a.dupe([]const u8, &.{path});
        try s.found.append(s.a, .{
            .path = path,
            .kind = kind,
            .is_dir = is_dir,
            .name = generated_name,
            .pack = try s.a.dupe(u8, chosen_pack),
            .seal = seal,
            .id = assets.idOfPath(path),
            .files = files,
            .settings = effective,
            .mips_named = mips_named,
        });
    }

    /// Settings that name files must stay where the bake can see them: sprite-bake reads only plain file names in the
    /// folder; a UI bundle may name files elsewhere in the asset root (`../palette.json`), which its dependency list
    /// then tracks, but never absolute paths.
    fn validPathSettings(s: *Scanner, path: []const u8, sidecar_path: []const u8, effective: settings.Effective) bool {
        var ok = true;
        switch (effective) {
            .sprite_set => |v| inline for (.{ "manifest", "descriptor", "image" }) |f| {
                const value = @field(v, f);
                if (value.len != 0 and !validSpriteFile(value)) {
                    s.diags.err(sidecar_path, "`.{s}` = '{s}' must be a plain file name inside {s}", .{ f, value, path });
                    ok = false;
                }
            },
            .ui => |v| {
                inline for (.{ "fonts", "palette", "rich_names" }) |f| {
                    const value = @field(v, f);
                    if (value.len != 0 and !validRelativePath(value)) {
                        s.diags.err(sidecar_path, "`.{s}` = '{s}' must be a relative path (no leading '/', backslash or ':')", .{ f, value });
                        ok = false;
                    }
                }
                if (v.glyphs.loc.len != 0) {
                    const g = v.glyphs;
                    inline for (.{ "loc", "config", "font_root" }) |f| {
                        const value = @field(g, f);
                        if (value.len != 0 and !validRelativePath(value)) {
                            s.diags.err(sidecar_path, "`.glyphs.{s}` = '{s}' must be a relative path (no leading '/', backslash or ':')", .{ f, value });
                            ok = false;
                        }
                    }
                    if (std.mem.count(u8, g.pack, "{locale}") != 1) {
                        s.diags.err(sidecar_path, "`.glyphs.pack` = '{s}' must name `{{locale}}` once (one pack per locale)", .{g.pack});
                        ok = false;
                    }
                    if (g.page_size < 8 or g.page_size > 4096 or g.page_size % 8 != 0 or g.max_pages == 0) {
                        s.diags.err(sidecar_path, "`.glyphs.page_size` must be a multiple of 8 from 8 to 4096 and `.max_pages` at least 1", .{});
                        ok = false;
                    }
                }
            },
            else => {},
        }
        return ok;
    }

    /// One virtual `glyph_atlas` asset per locale of each UI bundle whose `.glyphs` is set: the locales `languages.json`
    /// lists in its loc folder, plus `pseudo` and `length` when that folder's settings bake them. Path
    /// `<bundle>#glyphs/<code>`, id `glyphAtlasId(bundle, code)`, no input files of its own (the bake keys it by the
    /// bundle's baked bytes, that locale's baked catalog and the files `ui-glyph-bake` reads). A `languages.json` that does not parse
    /// adds nothing here; the loc bake reports it.
    fn addGlyphAtlases(s: *Scanner) !void {
        const count = s.found.items.len;
        for (0..count) |i| {
            const ui = s.found.items[i];
            if (ui.kind != .ui) continue;
            const g = ui.settings.ui.glyphs;
            if (g.loc.len == 0) continue;
            const sidecar = try std.fmt.allocPrint(s.a, "{s}{s}", .{ ui.path, sidecar_suffix });
            const loc = for (s.found.items[0..count]) |other| {
                if (other.kind == .loc and std.mem.eql(u8, other.path, g.loc)) break other;
            } else {
                s.diags.err(sidecar, "`.glyphs.loc` = '{s}' is not a `.loc` folder of this asset root (a path from the root)", .{g.loc});
                continue;
            };
            var codes: std.ArrayList([]const u8) = .empty;
            const json_path = try s.join(loc.path, "languages.json");
            if (s.root.readFileAlloc(s.io, json_path, s.a, .limited(16 << 20))) |json| {
                const Wire = struct { locales: []const struct { code: []const u8 } };
                if (std.json.parseFromSliceLeaky(Wire, s.a, json, .{ .ignore_unknown_fields = true })) |parsed| {
                    for (parsed.locales) |l| try codes.append(s.a, l.code);
                } else |_| {}
            } else |_| {}
            // Without languages the folder bakes no atlases, but a typo in `.strict_locales` is still worth reporting.
            const has_languages = codes.items.len != 0;
            if (has_languages and loc.settings.loc.pseudo) try codes.append(s.a, "pseudo");
            if (has_languages and loc.settings.loc.length) try codes.append(s.a, "length");
            for (g.strict_locales) |wanted| {
                const known = for (codes.items) |code| {
                    if (std.mem.eql(u8, code, wanted)) break true;
                } else false;
                if (!known) s.diags.err(sidecar, "`.glyphs.strict_locales` names '{s}', which is not a locale this bundle bakes (the locales of {s}, plus pseudo and length when that folder bakes them)", .{ wanted, json_path });
            }
            if (!has_languages) continue;
            for (codes.items) |code| {
                if (code.len == 0 or code.len > 64 or !validPackName(code)) {
                    s.diags.err(json_path, "locale code '{s}' cannot name a glyph pack (letters, digits, '_' or '-')", .{code});
                    continue;
                }
                const pack = try std.mem.replaceOwned(u8, s.a, g.pack, "{locale}", code);
                if (!validPackName(pack)) {
                    s.diags.err(sidecar, "glyph pack name '{s}' must be letters, digits, '_' or '-'", .{pack});
                    continue;
                }
                try s.found.append(s.a, .{
                    .path = try std.fmt.allocPrint(s.a, "{s}#glyphs/{s}", .{ ui.path, code }),
                    .kind = .glyph_atlas,
                    .is_dir = false,
                    .name = try identifier(s.a, try std.fmt.allocPrint(s.a, "{s}_glyphs_{s}", .{ ui.name, code })),
                    .pack = pack,
                    .id = assets.glyphAtlasId(ui.id, code),
                    .files = &.{},
                    .settings = .{ .glyph_atlas = .{
                        .ui = ui.path,
                        .loc = loc.path,
                        .locale = code,
                        .rich_names = ui.settings.ui.rich_names,
                        .config = g.config,
                        .font_root = g.font_root,
                        .max_pages = g.max_pages,
                        .page_size = g.page_size,
                        .strict = g.strict or for (g.strict_locales) |wanted| {
                            if (std.mem.eql(u8, wanted, code)) break true;
                        } else false,
                    } },
                });
            }
        }
    }

    /// The sheet image a sprite descriptor names (`meta.image`) is read by sprite-bake like the `.image` setting: a plain
    /// file name in the folder. A descriptor that cannot be read or parsed is left for the bake to report.
    fn validDescriptorImage(s: *Scanner, dir: Io.Dir, path: []const u8, v: settings.SpriteSet) bool {
        if (v.descriptor.len == 0 or v.image.len != 0 or !validSpriteFile(v.descriptor)) return true;
        const json = dir.readFileAlloc(s.io, v.descriptor, s.a, .limited(32 << 20)) catch return true;
        const root = std.json.parseFromSliceLeaky(std.json.Value, s.a, json, .{}) catch return true;
        if (root != .object) return true;
        const meta = root.object.get("meta") orelse return true;
        if (meta != .object) return true;
        const image = meta.object.get("image") orelse return true;
        if (image != .string or validSpriteFile(image.string)) return true;
        const file = s.join(path, v.descriptor) catch return true;
        s.diags.err(file, "`meta.image` = '{s}' must be a plain file name inside {s}", .{ image.string, path });
        return false;
    }

    /// The files a folder asset's baker reads, as paths from the asset root, sorted. Each baker's own rule decides:
    /// sprite-bake and loc-bake read the folder's top-level files (dot files included). `ui-bake` may open any file below
    /// the folder (textures, fonts, documents), so a UI folder lists every file in it except sidecars and dot files (editor
    /// swap files, `.DS_Store`, a `.git` folder: they would rebake the bundle for nothing; what `ui-bake` really reads is
    /// recorded by its dependency list). Files outside the
    /// folder that a UI bundle references are found by `ui-bake` itself (its dependency list), not here.
    fn listFiles(s: *Scanner, dir: Io.Dir, rel: []const u8, kind: AssetKind) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (kind == .ui) {
            var walker = try dir.walk(s.a);
            defer walker.deinit();
            while (try walker.next(s.io)) |e| {
                if (e.kind != .file and e.kind != .sym_link) continue;
                if (hasDotComponent(e.path)) continue;
                if (!std.mem.endsWith(u8, e.basename, sidecar_suffix)) try s.listed(&out, rel, e.path);
            }
        } else {
            var it = dir.iterate();
            while (try it.next(s.io)) |e| {
                if (e.kind != .file and e.kind != .sym_link) continue;
                if (std.mem.endsWith(u8, e.name, sidecar_suffix)) continue;
                try s.listed(&out, rel, e.name);
            }
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return out.items;
    }

    fn listed(s: *Scanner, out: *std.ArrayList([]const u8), rel: []const u8, name: []const u8) !void {
        const path = try s.join(rel, name);
        if (std.mem.indexOfAny(u8, name, "\\\x00") != null or !std.unicode.utf8ValidateSlice(name)) {
            s.diags.err(path, "file names must be UTF-8 without backslashes", .{});
            return;
        }
        try out.append(s.a, path);
    }
};

/// True when any path component starts with a dot.
pub fn hasDotComponent(path: []const u8) bool {
    var it = std.mem.splitAny(u8, path, "/\\");
    while (it.next()) |part| if (part.len > 0 and part[0] == '.') return true;
    return false;
}

/// What sprite-bake accepts as an input file name: no separators, `.`/`..`, `:` or NUL.
pub fn validSpriteFile(name: []const u8) bool {
    return name.len != 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..") and
        std.mem.findAny(u8, name, "/\\:\x00") == null;
}

/// A relative path (`..` segments allowed): not absolute, no backslash, drive colon or NUL, no empty segments.
pub fn validRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".")) return false;
    return true;
}

fn matchesAny(name: []const u8, patterns: []const []const u8) bool {
    for (patterns) |p| if (p.len != 0 and std.ascii.endsWithIgnoreCase(name, p)) return true;
    return false;
}

/// Scans `root` (opened with `.iterate = true`). Problems go to `diags`; the returned assets are sorted by path and free
/// of id and name collisions (a collision is reported and the later asset dropped).
pub fn scan(a: Allocator, io: Io, root: Io.Dir, diags: *Diags) !Project {
    var s: Scanner = .{ .a = a, .io = io, .root = root, .diags = diags };
    try s.scanDir(root, "", .{}, false);
    try s.addGlyphAtlases();
    const result = try finishScan(a, diags, s.found.items);
    meshTextureMips(a, io, root, result, diags);
    return .{ .assets = result };
}

/// Select one editor mesh and the external textures its materials reference, using project-relative IDs and settings.
pub fn scanSceneMesh(a: Allocator, io: Io, root: Io.Dir, diags: *Diags, path: []const u8, texture_paths: ?[]const []const u8) !Project {
    var s: Scanner = .{ .a = a, .io = io, .root = root, .diags = diags, .scene_edit = true };
    try s.scanFile(root, "", path, .{}, .mesh);
    if (s.found.items.len == 0 and diags.errors == 0) diags.err(path, "mesh is excluded by the asset import rules", .{});
    if (diags.errors != 0) return .{ .assets = s.found.items };

    for (texture_paths orelse try sceneTexturePaths(a, io, root, path)) |texture_path| {
        const before = s.found.items.len;
        s.scanFile(root, "", texture_path, .{}, .texture) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                diags.err(texture_path, "cannot read texture referenced by '{s}': {s}", .{ path, @errorName(err) });
                continue;
            },
            else => return err,
        };
        if (s.found.items.len != before) applyMeshMips(&s.found.items[before], path, diags);
    }
    return .{ .assets = try finishScan(a, diags, s.found.items) };
}

/// External, root-relative texture paths in the selected scene, including paths that do not exist yet.
pub fn sceneTexturePaths(a: Allocator, io: Io, root: Io.Dir, path: []const u8) ![]const []const u8 {
    // An unreadable or invalid document is diagnosed by its bake.
    const bytes = root.readFileAlloc(io, path, a, .limited(1 << 30)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const json = gltfJson(bytes) orelse return &.{};
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const base = std.fs.path.dirnamePosix(path) orelse "";
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    const used_materials = try sceneMaterials(a, doc);
    for (try materialTextureUris(a, doc, used_materials)) |uri| {
        const texture_path = resolveUri(a, base, uri) orelse continue;
        if (!(try seen.getOrPut(a, texture_path)).found_existing) try paths.append(a, texture_path);
    }
    return paths.items;
}

fn finishScan(a: Allocator, diags: *Diags, found: []Asset) ![]Asset {
    std.mem.sort(Asset, found, {}, struct {
        fn less(_: void, x: Asset, y: Asset) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var kept: std.ArrayList(Asset) = .empty;
    var by_id: std.AutoHashMapUnmanaged(assets.Id, []const u8) = .empty;
    var by_name: std.StringHashMapUnmanaged([]const u8) = .empty;
    var by_pack: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (found) |asset| {
        // Pack file names must differ on case-insensitive file systems too.
        const lower_pack = try std.ascii.allocLowerString(a, asset.pack);
        const seen = try by_pack.getOrPut(a, lower_pack);
        if (seen.found_existing and !std.mem.eql(u8, seen.value_ptr.*, asset.pack)) {
            diags.err(asset.path, "pack '{s}' differs only by case from pack '{s}' (their files would collide on case-insensitive file systems)", .{ asset.pack, seen.value_ptr.* });
            continue;
        }
        seen.value_ptr.* = asset.pack;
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
    return kept.items;
}

/// A texture a mesh's material names is seen at many sizes, so it gets a mip chain unless a settings layer named `mips`.
/// An ASTC texture cannot have one yet (ASTC uploads without a chain): that is a warning, not a change. A mesh that cannot
/// be read or parsed here is left for its own bake to report.
fn meshTextureMips(a: Allocator, io: Io, root: Io.Dir, list: []Asset, diags: *Diags) void {
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    for (list, 0..) |asset, i| if (asset.kind == .texture) by_path.put(a, asset.path, i) catch @panic("out of memory");
    if (by_path.count() == 0) return;
    const warned = a.alloc(bool, list.len) catch @panic("out of memory");
    @memset(warned, false);
    for (list) |mesh_asset| {
        if (mesh_asset.kind != .mesh) continue;
        const bytes = root.readFileAlloc(io, mesh_asset.path, a, .limited(1 << 30)) catch continue;
        const json = gltfJson(bytes) orelse continue;
        const doc = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch continue;
        for (materialTextureUris(a, doc, null) catch continue) |uri| {
            const path = resolveUri(a, std.fs.path.dirnamePosix(mesh_asset.path) orelse "", uri) orelse continue;
            const at = by_path.get(path) orelse continue;
            if (!warned[at]) applyMeshMips(&list[at], mesh_asset.path, diags);
            warned[at] = true;
        }
    }
}

fn applyMeshMips(asset: *Asset, mesh_path: []const u8, diags: *Diags) void {
    if (asset.settings.texture.astc != .none) {
        diags.warn(asset.path, "'{s}' uses this ASTC texture, which has no mip chain yet, so it shimmers at a distance; bake meshes' textures as PNG until ASTC mips exist", .{mesh_path});
    } else if (!asset.mips_named) asset.settings.texture.mips = true;
}

/// The JSON of a `.gltf`, or of a `.glb`'s first chunk.
fn gltfJson(bytes: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, bytes, "glTF")) return bytes;
    if (bytes.len < 20 or !std.mem.eql(u8, bytes[16..20], "JSON")) return null;
    const len = std.mem.readInt(u32, bytes[12..16], .little);
    if (len > bytes.len - 20) return null;
    return bytes[20..][0..len];
}

/// Keep the dependencies of the nodes reachable from the same scene the mesh baker picks.
fn sceneMaterials(a: Allocator, doc: std.json.Value) ![]const bool {
    if (doc != .object) return &.{};
    const nodes = arrayOf(doc.object.get("nodes")) orelse return &.{};
    const meshes = arrayOf(doc.object.get("meshes")) orelse return &.{};
    const materials = arrayOf(doc.object.get("materials")) orelse return &.{};

    const used = try a.alloc(bool, materials.len);
    @memset(used, false);
    const seen = try a.alloc(bool, nodes.len);
    @memset(seen, false);
    const used_meshes = try a.alloc(bool, meshes.len);
    @memset(used_meshes, false);
    var pending: std.ArrayList(usize) = .empty;
    const scenes = arrayOf(doc.object.get("scenes")) orelse &.{};
    if (scenes.len != 0) {
        const scene = scenes[indexOf(doc.object.get("scene"), scenes.len) orelse 0];
        if (scene != .object) return used;
        for (arrayOf(scene.object.get("nodes")) orelse &.{}) |root| {
            if (indexOf(root, nodes.len)) |i| try pending.append(a, i);
        }
    } else {
        // With no scene, every node in the file's forest is reachable from one of its roots.
        for (nodes, 0..) |_, i| try pending.append(a, i);
    }
    while (pending.pop()) |id| {
        if (seen[id]) continue;
        seen[id] = true;
        const node = nodes[id];
        if (node != .object) continue;
        if (indexOf(node.object.get("mesh"), meshes.len)) |mesh| used_meshes[mesh] = true;
        for (arrayOf(node.object.get("children")) orelse &.{}) |child| {
            if (indexOf(child, nodes.len)) |i| try pending.append(a, i);
        }
    }
    for (meshes, used_meshes) |mesh, active| {
        if (!active or mesh != .object) continue;
        for (arrayOf(mesh.object.get("primitives")) orelse &.{}) |primitive| {
            if (primitive != .object) continue;
            if (indexOf(primitive.object.get("material"), used.len)) |i| used[i] = true;
        }
    }
    return used;
}

/// The image URIs of the textures the materials use (base colour, metallic-roughness, normal, occlusion, emissive).
fn materialTextureUris(a: Allocator, doc: std.json.Value, selected: ?[]const bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (doc != .object) return out.items;
    const textures = arrayOf(doc.object.get("textures")) orelse return out.items;
    const images = arrayOf(doc.object.get("images")) orelse return out.items;
    const materials = arrayOf(doc.object.get("materials")) orelse return out.items;
    for (materials, 0..) |m, i| {
        if (selected) |set| if (i >= set.len or !set[i]) continue;
        if (m != .object) continue;
        var views: [5]?std.json.Value = .{ null, null, m.object.get("normalTexture"), m.object.get("occlusionTexture"), m.object.get("emissiveTexture") };
        if (m.object.get("pbrMetallicRoughness")) |pbr| if (pbr == .object) {
            views[0] = pbr.object.get("baseColorTexture");
            views[1] = pbr.object.get("metallicRoughnessTexture");
        };
        for (views) |view| {
            const v = view orelse continue;
            if (v != .object) continue;
            const t = indexOf(v.object.get("index"), textures.len) orelse continue;
            if (textures[t] != .object) continue;
            const img = indexOf(textures[t].object.get("source"), images.len) orelse continue;
            if (images[img] != .object) continue;
            const uri = images[img].object.get("uri") orelse continue;
            if (uri == .string) try out.append(a, uri.string);
        }
    }
    return out.items;
}

fn arrayOf(v: ?std.json.Value) ?[]const std.json.Value {
    const x = v orelse return null;
    return if (x == .array) x.array.items else null;
}

fn indexOf(v: ?std.json.Value, len: usize) ?usize {
    const x = v orelse return null;
    if (x != .integer or x.integer < 0 or x.integer >= len) return null;
    return @intCast(x.integer);
}

/// `uri` (percent-encoded, relative) below the folder `dir`, as a normalized asset path; null when it leaves the root.
fn resolveUri(a: Allocator, dir: []const u8, uri: []const u8) ?[]const u8 {
    if (uri.len == 0 or uri[0] == '/' or std.mem.startsWith(u8, uri, "data:") or std.mem.indexOfAny(u8, uri, ":\\") != null) return null;
    const decoded = a.alloc(u8, uri.len) catch return null;
    var n: usize = 0;
    var k: usize = 0;
    while (k < uri.len) : (n += 1) {
        if (uri[k] == '%' and k + 2 < uri.len) {
            decoded[n] = std.fmt.parseInt(u8, uri[k + 1 ..][0..2], 16) catch return null;
            k += 3;
        } else {
            decoded[n] = uri[k];
            k += 1;
        }
    }
    const relative = decoded[0..n];
    if (relative[0] == '/' or std.mem.indexOfAny(u8, relative, ":\\\x00") != null or !std.unicode.utf8ValidateSlice(relative)) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var dirs = std.mem.splitScalar(u8, dir, '/');
    while (dirs.next()) |p| if (p.len != 0) parts.append(a, p) catch return null;
    var it = std.mem.splitScalar(u8, relative, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.pop() == null) return null;
        } else parts.append(a, p) catch return null;
    }
    if (parts.items.len == 0) return null;
    return std.mem.join(a, "/", parts.items) catch null;
}

test "texture URIs are validated after percent decoding" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "%2Ftexture.png", "C%3A%2Ftexture.png", "%5C%5Chost%5Ctexture.png", "texture.png%00", "%ff.png", "%2E%2E/%2E%2E/texture.png" }) |uri|
        try std.testing.expect(resolveUri(a, "models", uri) == null);
    try std.testing.expectEqualStrings("textures/hero color.png", resolveUri(a, "models", "../textures/hero%20color.png").?);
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

test "a texture a mesh uses gets mips by default, unless named or ASTC" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = tmp.dir;
    try d.createDirPath(io, "models");
    try d.createDirPath(io, "tex");
    for ([_][]const u8{ "base", "named", "packed", "plain" }) |n| try d.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "tex/{s}.png", .{n}), .data = "x" });
    try d.writeFile(io, .{ .sub_path = "tex/named.png.import.zon", .data = ".{ .mips = false }" });
    try d.writeFile(io, .{ .sub_path = "tex/packed.png.import.zon", .data = ".{ .astc = .@\"4x4\" }" });
    try d.writeFile(io, .{ .sub_path = "models/m.gltf", .data =
        \\{"asset":{"version":"2.0"},
        \\ "images":[{"uri":"../tex/base.png"},{"uri":"../tex/named.png"},{"uri":"../tex/packed.png"}],
        \\ "textures":[{"source":0},{"source":1},{"source":2}],
        \\ "materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}},"normalTexture":{"index":1},"emissiveTexture":{"index":2}}]}
    });
    var diags = Diags.init(a);
    const proj = try scan(a, io, d, &diags);
    try std.testing.expectEqual(@as(u32, 0), diags.errors);
    try std.testing.expectEqual(@as(u32, 1), diags.warnings);
    for (proj.assets) |asset| {
        if (asset.kind != .texture) continue;
        const want = std.mem.eql(u8, asset.path, "tex/base.png");
        try std.testing.expectEqual(want, asset.settings.texture.mips);
    }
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

test "scene-edit scans only the selected mesh and its textures with sidecars" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = tmp.dir;
    try d.createDirPath(io, "characters");
    try d.createDirPath(io, "models");
    try d.createDirPath(io, "textures");
    try d.createDirPath(io, "art/icons.sprites");
    try d.createDirPath(io, "art/preview.ui");
    try d.createDirPath(io, "audio");
    try d.writeFile(io, .{ .sub_path = "folder.import.zon", .data = ".{ .mesh = .{ .optimize = false }, .texture = .{ .mips = true } }" });
    try d.writeFile(io, .{ .sub_path = "models/hero.gltf", .data =
        \\{"asset":{"version":"2.0"},"scene":1,"scenes":[{"nodes":[2]},{"nodes":[0]}],
        \\"nodes":[{"children":[1]},{"mesh":0},{"mesh":1}],
        \\"meshes":[{"primitives":[{"material":0}]},{"primitives":[{"material":1}]}],
        \\"images":[{"uri":"../textures/brick.png"},{"uri":"../textures/other-scene.png"},{"uri":"missing.png"}],
        \\"textures":[{"source":0},{"source":1},{"source":2}],
        \\"materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0}}},{"normalTexture":{"index":1}},{"emissiveTexture":{"index":2}}]}
    });
    try d.writeFile(io, .{ .sub_path = "characters/hero.gltf", .data = "{\"asset\":{\"version\":\"2.0\"}}" });
    try d.writeFile(io, .{ .sub_path = "models/hero.gltf.import.zon", .data = ".{ .optimize = true }" });
    try d.writeFile(io, .{ .sub_path = "textures/brick.png", .data = "not-baked-by-scan" });
    try d.writeFile(io, .{ .sub_path = "textures/brick.png.import.zon", .data = ".{ .mips = false, .pack = \"assets\" }" });
    try d.writeFile(io, .{ .sub_path = "textures/other-scene.png", .data = "unreferenced image" });
    try d.writeFile(io, .{ .sub_path = "textures/other-scene.png.import.zon", .data = "invalid settings" });
    try d.writeFile(io, .{ .sub_path = "audio/click.ogg", .data = "audio" });
    try d.writeFile(io, .{ .sub_path = "audio/ghost.ogg.import.zon", .data = ".{}" });
    try d.writeFile(io, .{ .sub_path = "readme.txt", .data = "unrelated" });
    try d.writeFile(io, .{ .sub_path = "art/icons.sprites/icon.png", .data = "sprite content" });
    try d.writeFile(io, .{ .sub_path = "art/preview.ui/wood.png", .data = "ui texture" });

    var diags = Diags.init(a);
    const selected = try scanSceneMesh(a, io, d, &diags, "models/hero.gltf", null);
    try std.testing.expectEqual(@as(u32, 0), diags.errors);
    try std.testing.expectEqual(@as(usize, 2), selected.assets.len);
    try std.testing.expectEqualStrings("models/hero.gltf", selected.assets[0].path);
    try std.testing.expect(selected.assets[0].settings.mesh.optimize); // file sidecar overrides the folder default.
    try std.testing.expectEqualStrings("textures/brick.png", selected.assets[1].path);
    try std.testing.expectEqualStrings("assets", selected.assets[1].pack);
    try std.testing.expect(!selected.assets[1].settings.texture.mips);

    const other = try scanSceneMesh(a, io, d, &diags, "characters/hero.gltf", null);
    try std.testing.expectEqual(@as(usize, 1), other.assets.len);
    try std.testing.expect(!other.assets[0].settings.mesh.optimize);
    try std.testing.expect(!std.mem.eql(u8, selected.assets[0].name, other.assets[0].name));

    var strict_diags = Diags.init(a);
    _ = try scan(a, io, d, &strict_diags);
    try std.testing.expect(strict_diags.errors >= 2); // unknown file and orphaned unrelated sidecar remain strict.
}

test "folder assets list what their bakers read, and path settings stay inside" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = tmp.dir;
    try d.createDirPath(io, "s.sprites/sub");
    try d.createDirPath(io, "u.ui/deep");
    try d.writeFile(io, .{ .sub_path = "folder.import.zon", .data = ".{ .ignore = .{ \".PSD\", \"palette.json\" } }" });
    try d.writeFile(io, .{ .sub_path = "s.sprites/a.png", .data = "x" });
    // sprite-bake reads dot-file PNGs, so they are inputs of the key.
    try d.writeFile(io, .{ .sub_path = "s.sprites/.hidden.png", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "s.sprites/sub/ignored.png", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "u.ui/A.ui.zon", .data = ".{}" });
    try d.writeFile(io, .{ .sub_path = "u.ui/deep/B.ui.zon", .data = ".{}" });
    try d.writeFile(io, .{ .sub_path = "u.ui/fonts.zon", .data = ".{}" });
    try d.writeFile(io, .{ .sub_path = "u.ui/notes.txt", .data = "x" });
    // ui-bake may open any file below the folder (a texture a document names), so every file is an input.
    try d.writeFile(io, .{ .sub_path = "u.ui/deep/btn.png", .data = "x" });
    // Dot files and dot folders (editor swap files, .DS_Store, .git) are not inputs of a UI bundle.
    try d.writeFile(io, .{ .sub_path = "u.ui/.A.ui.zon.swp", .data = "x" });
    try d.createDirPath(io, "u.ui/.git");
    try d.writeFile(io, .{ .sub_path = "u.ui/.git/HEAD", .data = "x" });
    try d.writeFile(io, .{ .sub_path = "u.ui.import.zon", .data = ".{ .palette = \"../palette.json\" }" });
    try d.writeFile(io, .{ .sub_path = "palette.json", .data = "{}" });
    try d.writeFile(io, .{ .sub_path = "skip.psd", .data = "x" });

    var diags = Diags.init(a);
    const proj = try scan(a, io, d, &diags);
    try std.testing.expectEqual(@as(u32, 0), diags.errors);
    try std.testing.expect(proj.assets.len >= 2);
    var sprite: ?Asset = null;
    var ui_asset: ?Asset = null;
    for (proj.assets) |asset| {
        if (asset.kind == .sprite_set) sprite = asset;
        if (asset.kind == .ui) ui_asset = asset;
        try std.testing.expect(!std.mem.endsWith(u8, asset.path, ".psd")); // `.ignore` matches case-insensitively
    }
    try std.testing.expectEqual(@as(usize, 2), sprite.?.files.len);
    try std.testing.expectEqualStrings("s.sprites/.hidden.png", sprite.?.files[0]);
    try std.testing.expectEqualStrings("s.sprites/a.png", sprite.?.files[1]);
    try std.testing.expectEqual(@as(usize, 5), ui_asset.?.files.len);
    try std.testing.expectEqualStrings("u.ui/A.ui.zon", ui_asset.?.files[0]);
    try std.testing.expectEqualStrings("u.ui/deep/B.ui.zon", ui_asset.?.files[1]);
    try std.testing.expectEqualStrings("u.ui/deep/btn.png", ui_asset.?.files[2]);
    try std.testing.expectEqualStrings("u.ui/fonts.zon", ui_asset.?.files[3]);
    try std.testing.expectEqualStrings("u.ui/notes.txt", ui_asset.?.files[4]);

    // Sprite settings that name files outside the folder are errors; so are absolute UI paths.
    try d.writeFile(io, .{ .sub_path = "s.sprites.import.zon", .data = ".{ .manifest = \"../outside.anim.zon\", .image = \"/etc/x.png\" }" });
    try d.writeFile(io, .{ .sub_path = "u.ui.import.zon", .data = ".{ .palette = \"/abs/palette.json\" }" });
    var bad = Diags.init(a);
    _ = try scan(a, io, d, &bad);
    var out: std.Io.Writer.Allocating = .init(a);
    try bad.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "s.sprites.import.zon: error: `.manifest` = '../outside.anim.zon' must be a plain file name") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "u.ui.import.zon: error: `.palette` = '/abs/palette.json' must be a relative path") != null);
}

test "pack names that differ only by case collide" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ogg", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.ogg.import.zon", .data = ".{ .pack = \"Main\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.ogg", .data = "x" });
    var diags = Diags.init(a);
    _ = try scan(a, io, tmp.dir, &diags);
    try std.testing.expectEqual(@as(u32, 1), diags.errors);
}

test "a sprite descriptor cannot name a sheet image outside its folder" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "s.sprites");
    try tmp.dir.writeFile(io, .{ .sub_path = "s.sprites/sheet.json", .data = "{\"frames\":{},\"meta\":{\"image\":\"../../secret.png\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "s.sprites.import.zon", .data = ".{ .descriptor = \"sheet.json\" }" });
    var diags = Diags.init(a);
    _ = try scan(a, io, tmp.dir, &diags);
    var out: std.Io.Writer.Allocating = .init(a);
    try diags.write(&out.writer);
    try std.testing.expect(std.mem.find(u8, out.written(), "s.sprites/sheet.json: error: `meta.image` = '../../secret.png' must be a plain file name") != null);
}
