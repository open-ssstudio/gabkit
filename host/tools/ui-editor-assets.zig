//! What the UI editor's asset pickers draw on: the project's textures, its palette, the text styles it can name and its
//! loc catalog. Loaded once per project (and again on demand); nothing here touches the document or the screen. Every
//! problem (a bad palette, a loc source that does not bake) becomes a line in `notes` and leaves that asset empty, so a
//! project without a palette, font map or loc source simply has no picker for it.
//!
//! Where each asset comes from (docs/host.md "UI editor"):
//!   textures  every `.png` under the project directory (depth 5, 4096 files), plus the directories of the textures the
//!             baked documents use (a project whose art lives beside it, `../Kit`). Paths are project-relative.
//!   palette   `--palette FILE` or `<project>/palette.json` (the `ui-bake --palette` object: name to `#RRGGBB`).
//!   styles    the families of `--font-map FILE` or `<project>/fonts.zon`, plus every style the baked documents use.
//!   loc       `--loc DIR` or `<project>/loc`. A directory with `languages.json` is a loc-bake source and is baked in
//!             process with the pseudo and length locales; a directory with `*.gkloc` blobs is loaded as is.
const std = @import("std");
const gk_loc = @import("gk_loc");
const loc_bake = @import("gk_loc_bake");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_textures = 4096;
const max_depth = 5;

pub const Tex = struct { path: []const u8, w: u32, h: u32 };

pub const PalColor = struct { name: []const u8, rgba: [4]u8 };

pub const LocaleKind = enum { source, translation, pseudo, length };

pub const Locale = struct {
    code: []const u8,
    name: []const u8,
    kind: LocaleKind,
    catalog: gk_loc.Catalog,
};

pub const Loc = struct {
    /// The source locale first, then the translations, then `pseudo` and `length` when the source could be baked with them.
    locales: []Locale,
    /// One picker row per entry of the source catalog (`Table.key  source text`), indexed by entry id.
    rows: []const []const u8,
    /// Where it came from, for the console.
    origin: []const u8,

    pub fn find(l: *const Loc, kind: LocaleKind) ?u32 {
        for (l.locales, 0..) |x, i| if (x.kind == kind) return @intCast(i);
        return null;
    }

    pub fn has(l: *const Loc, key: []const u8) bool {
        return l.locales[0].catalog.find(key) != null;
    }
};

pub const Sources = struct {
    project: []const u8,
    palette: ?[]const u8 = null,
    font_map: ?[]const u8 = null,
    loc: ?[]const u8 = null,
    /// Project-relative texture paths the baked documents use (their directories are scanned too).
    used_textures: []const []const u8 = &.{},
    /// Project-relative names of the text styles the baked documents use.
    used_styles: []const []const u8 = &.{},
};

pub const Assets = struct {
    arena: std.heap.ArenaAllocator,
    textures: []const Tex = &.{},
    palette: []const PalColor = &.{},
    styles: []const []const u8 = &.{},
    loc: ?Loc = null,
    /// Console lines: what was found and what could not be loaded.
    notes: []const []const u8 = &.{},

    pub fn deinit(a: *Assets) void {
        a.arena.deinit();
    }

    pub fn paletteIndex(a: *const Assets, name: []const u8) ?usize {
        for (a.palette, 0..) |p, i| if (std.mem.eql(u8, p.name, name)) return i;
        return null;
    }

    pub fn textureIndex(a: *const Assets, path: []const u8) ?usize {
        for (a.textures, 0..) |t, i| if (std.mem.eql(u8, t.path, path)) return i;
        return null;
    }

    pub fn hasStyle(a: *const Assets, name: []const u8) bool {
        for (a.styles) |s| if (std.mem.eql(u8, s, name)) return true;
        return false;
    }
};

/// Loads every asset kind the sources name or the project's conventions provide. Only an allocation failure is an error.
pub fn load(gpa: Allocator, io: Io, s: Sources) Allocator.Error!Assets {
    var out: Assets = .{ .arena = .init(gpa) };
    errdefer out.arena.deinit();
    const a = out.arena.allocator();
    var notes: std.ArrayList([]const u8) = .empty;
    const cwd: Io.Dir = .cwd();
    var project = cwd.openDir(io, s.project, .{ .iterate = true }) catch |err| {
        try notes.append(a, try std.fmt.allocPrint(a, "assets: cannot open {s}: {s}", .{ s.project, @errorName(err) }));
        out.notes = notes.items;
        return out;
    };
    defer project.close(io);

    out.textures = try scanTextures(a, io, project, s, &notes);
    out.palette = try loadPalette(a, io, project, s, &notes);
    out.styles = try loadStyles(a, io, project, s, &notes);
    out.loc = try loadLoc(a, io, project, s, &notes);
    out.notes = notes.items;
    return out;
}

// ── textures ─────────────────────────────────────────────────────────────────────────────────

fn scanTextures(a: Allocator, io: Io, project: Io.Dir, s: Sources, notes: *std.ArrayList([]const u8)) Allocator.Error![]const Tex {
    var list: std.ArrayList(Tex) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    scanDir(a, io, project, ".", 0, &list, &seen) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try notes.append(a, try std.fmt.allocPrint(a, "assets: texture scan stopped: {s}", .{@errorName(err)})),
    };
    // The directories of the textures the documents use: art kept outside the project directory, for one.
    for (s.used_textures) |path| {
        const dir = std.fs.path.dirnamePosix(path) orelse ".";
        scanDir(a, io, project, dir, max_depth - 1, &list, &seen) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
    std.mem.sort(Tex, list.items, {}, struct {
        fn less(_: void, x: Tex, y: Tex) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    return list.items;
}

fn skipDir(name: []const u8) bool {
    return name.len == 0 or name[0] == '.' or std.mem.eql(u8, name, "zig-out") or std.mem.eql(u8, name, "zig-cache") or std.mem.eql(u8, name, "artifacts");
}

fn scanDir(a: Allocator, io: Io, project: Io.Dir, rel: []const u8, depth: u8, list: *std.ArrayList(Tex), seen: *std.StringHashMapUnmanaged(void)) (Allocator.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error)!void {
    if (list.items.len >= max_textures) return;
    var dir = try project.openDir(io, rel, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (list.items.len >= max_textures) return;
        const joined = try std.fs.path.resolveAllocPosix(a, &.{ rel, entry.name });
        switch (entry.kind) {
            .directory => if (depth + 1 < max_depth and !skipDir(entry.name)) try scanDir(a, io, project, joined, depth + 1, list, seen),
            .file, .sym_link => {
                if (!std.ascii.endsWithIgnoreCase(entry.name, ".png")) continue;
                if (seen.contains(joined)) continue;
                const size = pngSizeOf(io, project, joined) orelse continue;
                try seen.put(a, joined, {});
                try list.append(a, .{ .path = joined, .w = size[0], .h = size[1] });
            },
            else => {},
        }
    }
}

/// The width and height in a PNG's header, or null when the file is not a readable PNG.
pub fn pngSizeOf(io: Io, dir: Io.Dir, path: []const u8) ?[2]u32 {
    const file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var header: [24]u8 = undefined;
    const n = file.readPositionalAll(io, &header, 0) catch return null;
    return pngSize(header[0..n]);
}

pub fn pngSize(bytes: []const u8) ?[2]u32 {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") or !std.mem.eql(u8, bytes[12..16], "IHDR")) return null;
    const w = std.mem.readInt(u32, bytes[16..20], .big);
    const h = std.mem.readInt(u32, bytes[20..24], .big);
    if (w == 0 or h == 0 or w > 0x7fffffff or h > 0x7fffffff) return null;
    return .{ w, h };
}

/// `to` written relative to the directory `from` (both project-relative and normalized, as the baker joins them: a document
/// writes its texture paths relative to its `.asset_root`). Null when `from` climbs out of the project by more than `to` does.
pub fn relativeTo(a: Allocator, from: []const u8, to: []const u8) Allocator.Error!?[]u8 {
    const f = try std.fs.path.resolveAllocPosix(a, &.{ from, "." });
    defer a.free(f);
    const t = try std.fs.path.resolveAllocPosix(a, &.{to});
    defer a.free(t);
    var fi = std.mem.tokenizeScalar(u8, if (std.mem.eql(u8, f, ".")) "" else f, '/');
    var ti = std.mem.tokenizeScalar(u8, t, '/');
    // Skip the shared leading components.
    var f_rest: std.ArrayList([]const u8) = .empty;
    defer f_rest.deinit(a);
    var t_rest: std.ArrayList([]const u8) = .empty;
    defer t_rest.deinit(a);
    while (fi.next()) |c| try f_rest.append(a, c);
    while (ti.next()) |c| try t_rest.append(a, c);
    var common: usize = 0;
    while (common < f_rest.items.len and common < t_rest.items.len and std.mem.eql(u8, f_rest.items[common], t_rest.items[common])) common += 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (f_rest.items[common..]) |c| {
        // A `..` that is left over cannot be walked back without knowing the directory name behind it.
        if (std.mem.eql(u8, c, "..")) {
            out.deinit(a);
            return null;
        }
        try out.appendSlice(a, "../");
    }
    for (t_rest.items[common..], 0..) |c, i| {
        if (i != 0) try out.append(a, '/');
        try out.appendSlice(a, c);
    }
    return try out.toOwnedSlice(a);
}

// ── palette ──────────────────────────────────────────────────────────────────────────────────

fn hex6(value: []const u8) ?[4]u8 {
    const digits = if (std.mem.startsWith(u8, value, "#")) value[1..] else value;
    if (digits.len != 6) return null;
    const v = std.fmt.parseInt(u24, digits, 16) catch return null;
    return .{ @intCast(v >> 16), @intCast((v >> 8) & 0xff), @intCast(v & 0xff), 255 };
}

fn readText(a: Allocator, io: Io, dir: Io.Dir, path: []const u8) ?[:0]u8 {
    return dir.readFileAllocOptions(io, path, a, .limited(16 << 20), .of(u8), 0) catch null;
}

/// A path the user gave is relative to the working directory, a convention path to the project: both are tried as given.
fn palettePath(a: Allocator, io: Io, project: Io.Dir, s: Sources, name: []const u8, explicit: ?[]const u8) Allocator.Error!?[]const u8 {
    if (explicit) |p| return p;
    const joined = try std.fs.path.join(a, &.{ s.project, name });
    project.access(io, name, .{}) catch return null;
    return joined;
}

fn loadPalette(a: Allocator, io: Io, project: Io.Dir, s: Sources, notes: *std.ArrayList([]const u8)) Allocator.Error![]const PalColor {
    const path = (try palettePath(a, io, project, s, "palette.json", s.palette)) orelse return &.{};
    const text = readText(a, io, .cwd(), path) orelse {
        try notes.append(a, try std.fmt.allocPrint(a, "assets: cannot read the palette {s}", .{path}));
        return &.{};
    };
    var parsed = std.json.parseFromSliceLeaky(std.json.ArrayHashMap([]const u8), a, text, .{ .allocate = .alloc_always }) catch {
        try notes.append(a, try std.fmt.allocPrint(a, "assets: {s} is not a palette object (name to #RRGGBB)", .{path}));
        return &.{};
    };
    var list: std.ArrayList(PalColor) = .empty;
    for (parsed.map.keys(), parsed.map.values()) |name, value| {
        const rgba = hex6(value) orelse {
            try notes.append(a, try std.fmt.allocPrint(a, "assets: palette entry {s} = {s} is not #RRGGBB", .{ name, value }));
            continue;
        };
        try list.append(a, .{ .name = name, .rgba = rgba });
    }
    try notes.append(a, try std.fmt.allocPrint(a, "palette: {d} colors from {s}", .{ list.items.len, path }));
    return list.items;
}

// ── text styles ──────────────────────────────────────────────────────────────────────────────

const FontMap = struct { families: []const struct { name: []const u8 } = &.{} };

fn loadStyles(a: Allocator, io: Io, project: Io.Dir, s: Sources, notes: *std.ArrayList([]const u8)) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var mapped = false;
    if (try palettePath(a, io, project, s, "fonts.zon", s.font_map)) |path| blk: {
        const text = readText(a, io, .cwd(), path) orelse {
            try notes.append(a, try std.fmt.allocPrint(a, "assets: cannot read the font map {s}", .{path}));
            break :blk;
        };
        var diag: std.zon.parse.Diagnostics = undefined;
        const map = std.zon.parse.fromSlice(FontMap, .{ .gpa = a, .arena = a, .source = text, .diagnostics = &diag, .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                try notes.append(a, try std.fmt.allocPrint(a, "assets: {s} is not a font map", .{path}));
                break :blk;
            },
        };
        mapped = true;
        for (map.families) |f| try addUnique(a, &list, f.name);
        try notes.append(a, try std.fmt.allocPrint(a, "styles: {d} families from {s}", .{ map.families.len, path }));
    }
    // With a font map the pickable styles are the map's, and a used name it lacks is flagged; without one the documents' own are all there is.
    if (!mapped) for (s.used_styles) |name| try addUnique(a, &list, name);
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return list.items;
}

fn addUnique(a: Allocator, list: *std.ArrayList([]const u8), name: []const u8) Allocator.Error!void {
    for (list.items) |x| if (std.mem.eql(u8, x, name)) return;
    try list.append(a, try a.dupe(u8, name));
}

// ── loc ──────────────────────────────────────────────────────────────────────────────────────

fn loadLoc(a: Allocator, io: Io, project: Io.Dir, s: Sources, notes: *std.ArrayList([]const u8)) Allocator.Error!?Loc {
    const cwd: Io.Dir = .cwd();
    var dir: Io.Dir = undefined;
    var dir_path: []const u8 = undefined;
    if (s.loc) |p| {
        dir = cwd.openDir(io, p, .{ .iterate = true }) catch |err| {
            try notes.append(a, try std.fmt.allocPrint(a, "assets: cannot open the loc directory {s}: {s}", .{ p, @errorName(err) }));
            return null;
        };
        dir_path = p;
    } else {
        dir = project.openDir(io, "loc", .{ .iterate = true }) catch return null;
        dir_path = try std.fs.path.join(a, &.{ s.project, "loc" });
    }
    defer dir.close(io);

    var locales: std.ArrayList(Locale) = .empty;
    var origin: []const u8 = "";
    const source = loc_bake.source.load(a, io, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try notes.append(a, try std.fmt.allocPrint(a, "loc: cannot read {s}: {s}", .{ dir_path, @errorName(err) }));
            return null;
        },
    };
    if (source) |src| {
        var result = try loc_bake.bake.bake(a, src, .{ .pseudo = true, .length = true });
        if (result.errors != 0) {
            // A real locale named `pseudo` or `length` makes the baker refuse the preview locale of that name: keep the real
            // one, preview only what does not collide.
            const plain = try loc_bake.bake.bake(a, src, .{});
            if (plain.errors == 0) {
                var want_pseudo = true;
                var want_length = true;
                for (plain.blobs) |b| {
                    if (std.mem.eql(u8, b.locale.code, "pseudo")) want_pseudo = false;
                    if (std.mem.eql(u8, b.locale.code, "length")) want_length = false;
                }
                if (!want_pseudo) try notes.append(a, "loc: the catalog has a locale named `pseudo`: no pseudo-localization preview");
                if (!want_length) try notes.append(a, "loc: the catalog has a locale named `length`: no +35% length preview");
                result = if (want_pseudo or want_length) try loc_bake.bake.bake(a, src, .{ .pseudo = want_pseudo, .length = want_length }) else plain;
            }
        }
        for (result.diags) |d| {
            var w: Io.Writer.Allocating = .init(a);
            d.write(&w.writer) catch return error.OutOfMemory;
            try notes.append(a, try std.fmt.allocPrint(a, "loc: {s}", .{w.written()}));
        }
        if (result.errors != 0 or result.blobs.len == 0) {
            try notes.append(a, try std.fmt.allocPrint(a, "loc: {s} does not bake ({d} errors); no catalog", .{ dir_path, result.errors }));
            return null;
        }
        for (result.blobs, 0..) |b, i| {
            const catalog = gk_loc.Catalog.load(b.bytes) catch |err| {
                try notes.append(a, try std.fmt.allocPrint(a, "loc: the baked {s} does not load: {s}", .{ b.locale.code, @errorName(err) }));
                return null;
            };
            const kind: LocaleKind = if (b.locale.pseudo) .pseudo else if (b.locale.length) .length else if (i == 0) .source else .translation;
            try locales.append(a, .{ .code = b.locale.code, .name = b.locale.name, .kind = kind, .catalog = catalog });
        }
        origin = try std.fmt.allocPrint(a, "baked from {s}", .{dir_path});
    } else {
        // Baked blobs: the source locale is the one every catalog names as its source.
        var found: std.ArrayList(Locale) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.name, ".gkloc")) continue;
            const bytes = dir.readFileAlloc(io, entry.name, a, .limited(256 << 20)) catch continue;
            const catalog = gk_loc.Catalog.load(bytes) catch |err| {
                try notes.append(a, try std.fmt.allocPrint(a, "loc: {s} does not load: {s}", .{ entry.name, @errorName(err) }));
                continue;
            };
            try found.append(a, .{ .code = try a.dupe(u8, catalog.locale()), .name = try a.dupe(u8, catalog.locale()), .kind = if (catalog.isPseudo()) .pseudo else .translation, .catalog = catalog });
        }
        if (found.items.len == 0) return null;
        std.mem.sort(Locale, found.items, {}, struct {
            fn less(_: void, x: Locale, y: Locale) bool {
                return std.mem.lessThan(u8, x.code, y.code);
            }
        }.less);
        // The source locale first, the pseudo locale last.
        const src_code = found.items[0].catalog.sourceLocale();
        for (found.items) |*l| {
            if (l.kind == .translation and std.mem.eql(u8, l.code, src_code)) l.kind = .source;
        }
        for ([_]LocaleKind{ .source, .translation, .pseudo }) |k| for (found.items) |l| if (l.kind == k) try locales.append(a, l);
        if (locales.items.len == 0 or locales.items[0].kind != .source) {
            try notes.append(a, try std.fmt.allocPrint(a, "loc: {s} holds no catalog of its source language ({s}); no catalog", .{ dir_path, src_code }));
            return null;
        }
        origin = try std.fmt.allocPrint(a, "loaded from {s} (no length preview: bake the source for it)", .{dir_path});
    }

    const cat = &locales.items[0].catalog;
    const count = cat.entryCount();
    const rows = try a.alloc([]const u8, count);
    for (rows, 0..) |*row, i| {
        const id: u32 = @intCast(i);
        row.* = try std.fmt.allocPrint(a, "{s}  {s}", .{ cat.name(id), cat.plain(id) });
    }
    try notes.append(a, try std.fmt.allocPrint(a, "loc: {d} entries, {d} locales, {s}", .{ count, locales.items.len, origin }));
    return .{ .locales = locales.items, .rows = rows, .origin = origin };
}

// ── search ───────────────────────────────────────────────────────────────────────────────────

/// Whether `hay` holds every blank-separated term of `query`, ignoring case. An empty query matches everything.
pub fn matches(hay: []const u8, query: []const u8) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t");
    while (terms.next()) |term| if (std.ascii.findIgnoreCase(hay, term) == null) return false;
    return true;
}

test "matches: every term, any case" {
    try std.testing.expect(matches("Kit/f-panel.png", ""));
    try std.testing.expect(matches("Kit/f-panel.png", "PANEL kit"));
    try std.testing.expect(!matches("Kit/f-panel.png", "panel icon"));
}

test "relativeTo walks back to the asset root" {
    const a = std.testing.allocator;
    const same = (try relativeTo(a, ".", "Kit/a.png")).?;
    defer a.free(same);
    try std.testing.expectEqualStrings("Kit/a.png", same);
    const up = (try relativeTo(a, "Kit/sub", "Kit/a.png")).?;
    defer a.free(up);
    try std.testing.expectEqualStrings("../a.png", up);
    const out = (try relativeTo(a, "..", "../Kit/a.png")).?;
    defer a.free(out);
    try std.testing.expectEqualStrings("Kit/a.png", out);
    try std.testing.expect((try relativeTo(a, "..", "Kit/a.png")) == null);
}

test "pngSize reads the header" {
    var h: [24]u8 = undefined;
    @memcpy(h[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, h[8..12], 13, .big);
    @memcpy(h[12..16], "IHDR");
    std.mem.writeInt(u32, h[16..20], 7, .big);
    std.mem.writeInt(u32, h[20..24], 9, .big);
    try std.testing.expectEqual([2]u32{ 7, 9 }, pngSize(&h).?);
    try std.testing.expect(pngSize(h[0..10]) == null);
}
