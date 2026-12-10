//! One bake function per asset kind. Each calls the kind's existing baker as a library (sprite-bake, loc-bake, the
//! config baker, the particle loader) or, for the UI package, its `ui-bake` executable, and returns the pack entries,
//! generated Zig sources and diagnostics text of one asset. Failures add diagnostics and return `error.BakeFailed`.

const std = @import("std");
const gabkit = @import("gabkit");
const assets = @import("gk_assets");
const sprite_bake = @import("sprite_bake");
const loc_bake = @import("loc_bake");
const settings = @import("settings.zig");
const project = @import("project.zig");
const cache = @import("cache.zig");
const tables = @import("tables.zig");
const scene_bake = @import("scene_bake.zig");
const bake_options = @import("bake_options");
/// The glTF baker needs cgltf and meshoptimizer; without `-Dmesh` the kind reports that instead (docs/3d.md).
pub const mesh_bake = if (bake_options.mesh) @import("mesh_bake.zig") else @import("mesh_off.zig");
const diag = @import("diag.zig");
const Diags = diag.Diags;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = gabkit.config;

pub const Error = error{BakeFailed} || Allocator.Error;

pub const Context = struct {
    /// Arena for this asset's bake; everything in the returned object may live in it.
    a: Allocator,
    gpa: Allocator,
    io: Io,
    root: Io.Dir,
    /// The asset root as given by the caller (a path usable by child processes).
    root_path: []const u8,
    /// A scratch directory path unique to this asset and this run (child processes write their outputs there); the
    /// bake creates and removes it.
    tmp_dir: []const u8,
    asset: *const project.Asset,
    diags: *Diags,
    ui_bake: ?[]const u8,
    glyph_bake: ?[]const u8 = null,
    tables: []const tables.TableDef,
    embed_mesh_images: bool = false,
    /// Baked blobs of the tables this asset depends on, by asset name.
    dep_blobs: []const DepBlob = &.{},
    /// Every asset of the root: what a scene's asset references resolve against.
    list: []const project.Asset = &.{},
    /// The scene bake with the component types this baker was built with.
    scenes: *const scene_bake.SceneDef = &scene_bake.builtin_only,
    /// Set by `scene_bake.outline`: a scene bake records its flattened object names here (the blob has keys only).
    scene_outline: ?*scene_bake.Outline = null,

    pub const DepBlob = struct { name: []const u8, bytes: []const u8 };

    pub fn fail(c: *Context, comptime fmt: []const u8, args: anytype) Error {
        c.diags.err(c.asset.path, fmt, args);
        return error.BakeFailed;
    }

    pub fn readFile(c: *Context, path: []const u8) Error![]u8 {
        return c.root.readFileAlloc(c.io, path, c.a, .limited(1 << 31)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.fail("cannot read '{s}': {s}", .{ path, @errorName(e) }),
        };
    }

    fn openDir(c: *Context) Error!Io.Dir {
        return c.root.openDir(c.io, c.asset.path, .{ .iterate = true }) catch |e| c.fail("cannot open folder: {s}", .{@errorName(e)});
    }

    fn genName(c: *Context, comptime what: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(c.a, "gen/{s}_{s}{s}.zig", .{ @tagName(c.asset.kind), c.asset.name, what });
    }

    fn captureStart(c: *Context) *std.ArrayList(u8) {
        const buf = c.a.create(std.ArrayList(u8)) catch @panic("out of memory");
        buf.* = .empty;
        diag.capture = buf;
        return buf;
    }

    /// Re-issues what a third-party baker logged during the bake as diagnostics under the asset's path.
    fn captureEnd(c: *Context, buf: *std.ArrayList(u8)) void {
        diag.capture = null;
        c.diags.addTextLines(c.asset.path, .err, buf.items);
    }
};

pub fn bake(c: *Context) Error!cache.Object {
    return switch (c.asset.settings) {
        .texture => |s| bakeTexture(c, s),
        .sprite_set => |s| bakeSpriteSet(c, s),
        .audio => |s| passthrough(c, .audio, if (s.stream) assets.flag_stream else 0),
        .font => passthrough(c, .font, 0),
        .raw => passthrough(c, .raw, 0),
        .particles => bakeParticles(c),
        .config_table => |s| bakeTable(c, s),
        .config_constants => |s| bakeConstants(c, s),
        .loc => |s| bakeLoc(c, s),
        .ui => |s| bakeUi(c, s),
        .mesh => |s| mesh_bake.bake(c, s),
        .glyph_atlas => |s| bakeGlyphAtlas(c, s),
        .scene => c.scenes.bake(c),
    };
}

fn single(c: *Context, kind: assets.Kind, flags: u8, payload: []const u8) Error!cache.Object {
    const entries = try c.a.alloc(cache.ObjEntry, 1);
    entries[0] = .{ .id = c.asset.id, .kind = kind, .flags = flags, .payload = payload };
    return .{ .entries = entries };
}

fn passthrough(c: *Context, kind: assets.Kind, flags: u8) Error!cache.Object {
    return single(c, kind, flags, try c.readFile(c.asset.path));
}

// --- texture -------------------------------------------------------------------------------------------------------

const png_magic = "\x89PNG\r\n\x1a\n";

fn bakeTexture(c: *Context, s: settings.Texture) Error!cache.Object {
    const data = try c.readFile(c.asset.path);
    const header_base: assets.texture.Header = .{ .format = .png, .mips = s.mips, .nearest = s.filter == .nearest };
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) {
        if (s.premultiply or s.astc != .none or s.max_size != 0)
            return c.fail("JPEG textures are packed as they are; `premultiply`, `astc` and `max_size` need a PNG source", .{});
        var h = header_base;
        h.format = .jpeg;
        return single(c, .texture, 0, try withHeader(c, h, data));
    }
    if (!std.mem.startsWith(u8, data, png_magic)) return c.fail("not a PNG or JPEG file", .{});
    if (s.astc != .none and s.mips) return c.fail("`mips` cannot be combined with `astc` (ASTC textures upload without a mip chain)", .{});
    var image = sprite_bake.png.decode(c.a, data) catch |e| return c.fail("cannot decode PNG: {s}", .{@errorName(e)});
    var changed = false;
    if (s.max_size != 0 and @max(image.width, image.height) > s.max_size) {
        const long: u32 = @max(image.width, image.height);
        const g = std.math.gcd(s.max_size, long);
        const scale: sprite_bake.Scale = .{ .num = s.max_size / g, .den = long / g };
        const source: sprite_bake.pack.Source = .{ .name = "", .image = image, .source_w = image.width, .source_h = image.height, .pivot_x = 0, .pivot_y = 0 };
        image = (try sprite_bake.pack.downscale(c.a, source, scale, s.premultiply)).image;
        changed = true;
    } else if (s.premultiply) {
        const pixels = try c.a.dupe(sprite_bake.png.Pixel, image.pixels);
        for (pixels) |*px| sprite_bake.pack.premultiplyPixel(px);
        image.pixels = pixels;
        changed = true;
    }
    var h = header_base;
    h.premultiplied = s.premultiply;
    h.width = image.width;
    h.height = image.height;
    if (s.astc != .none) {
        const block = std.meta.stringToEnum(sprite_bake.astc.Block, @tagName(s.astc)).?;
        const encoder = sprite_bake.astc.Encoder.init(block, 0) catch |e| return c.fail("ASTC encoder: {s}", .{@errorName(e)});
        defer encoder.deinit();
        const file = encoder.encode(c.a, image) catch |e| return c.fail("ASTC encode: {s}", .{@errorName(e)});
        h.format = .astc;
        return single(c, .texture, 0, try withHeader(c, h, file));
    }
    const file = if (changed) sprite_bake.png.encode(c.a, image) catch |e| return c.fail("PNG encode: {s}", .{@errorName(e)}) else data;
    return single(c, .texture, 0, try withHeader(c, h, file));
}

fn withHeader(c: *Context, h: assets.texture.Header, file: []const u8) Error![]const u8 {
    const out = try c.a.alloc(u8, assets.texture.header_len + file.len);
    out[0..assets.texture.header_len].* = h.bytes();
    @memcpy(out[assets.texture.header_len..], file);
    return out;
}

// --- sprite set ----------------------------------------------------------------------------------------------------

fn bakeSpriteSet(c: *Context, s: settings.SpriteSet) Error!cache.Object {
    var dir = try c.openDir();
    defer dir.close(c.io);
    var import_options: sprite_bake.import.Options = .{
        .format = std.meta.stringToEnum(sprite_bake.import.Format, @tagName(s.format)).?,
        .descriptor = s.descriptor,
    };
    if (s.manifest.len != 0) import_options.manifest = s.manifest;
    if (s.image.len != 0) import_options.image = s.image;
    if (s.scale.len != 0) import_options.scale = sprite_bake.Scale.parse(s.scale) catch return c.fail("`scale` '{s}': {s}", .{ s.scale, sprite_bake.Scale.diagnostic });
    const block: ?sprite_bake.astc.Block = if (s.astc == .none) null else std.meta.stringToEnum(sprite_bake.astc.Block, @tagName(s.astc)).?;
    const pack_options: sprite_bake.pack.Options = .{ .page_size = s.page_size, .padding = s.padding, .premultiply = s.premultiply, .astc = block };

    const errors_before = c.diags.errors;
    const log = c.captureStart();
    const files = blk: {
        defer c.captureEnd(log);
        const loaded = sprite_bake.import.load(c.a, c.io, dir, import_options) catch |e| {
            if (log.items.len == 0) c.diags.err(c.asset.path, "{s}", .{@errorName(e)});
            return error.BakeFailed;
        };
        break :blk sprite_bake.bake.bake(c.a, loaded, pack_options) catch |e| {
            if (log.items.len == 0) c.diags.err(c.asset.path, "{s}", .{@errorName(e)});
            return error.BakeFailed;
        };
    };
    if (c.diags.errors != errors_before) return error.BakeFailed;

    var entries: std.ArrayList(cache.ObjEntry) = .empty;
    try entries.append(c.a, .{ .id = c.asset.id, .kind = .sprite_set, .flags = 0, .payload = files.blob });
    if (block == null or s.png_fallback) {
        for (files.pages, 0..) |page, i| try entries.append(c.a, .{ .id = assets.pageId(c.asset.id, @intCast(i), false), .kind = .sprite_page, .flags = 0, .payload = page });
    }
    if (block != null) {
        for (files.astc_pages, 0..) |page, i| try entries.append(c.a, .{ .id = assets.pageId(c.asset.id, @intCast(i), true), .kind = .sprite_page, .flags = assets.flag_astc, .payload = page });
    }
    const gens = try c.a.alloc(cache.ObjGen, 1);
    gens[0] = .{ .name = try c.genName(""), .bytes = files.enums };
    return .{ .entries = entries.items, .gens = gens };
}

// --- loc catalog ---------------------------------------------------------------------------------------------------

fn bakeLoc(c: *Context, s: settings.Loc) Error!cache.Object {
    var dir = try c.openDir();
    defer dir.close(c.io);
    const source = (loc_bake.source.load(c.a, c.io, dir) catch |e| return c.fail("cannot read the catalog: {s}", .{@errorName(e)})) orelse
        return c.fail("languages.json is missing", .{});
    const result = try loc_bake.bake.bake(c.a, source, .{
        .fallback = if (s.fallback == .key) .key else .source_language,
        .missing = if (s.missing == .err) .err else .warn,
        .pseudo = s.pseudo,
        .length = s.length,
    });
    var notes: std.Io.Writer.Allocating = .init(c.a);
    for (result.diags) |d| {
        const loc_text = try locDiagLocation(c, d);
        const msg = try locDiagMessage(c, d);
        c.diags.addMessage(if (d.severity == .err) .err else .warn, loc_text, msg);
        if (d.severity == .warn) notes.writer.print("{s}: warning: {s}\n", .{ loc_text, msg }) catch return error.OutOfMemory;
    }
    if (result.errors != 0) return error.BakeFailed;

    var entries: std.ArrayList(cache.ObjEntry) = .empty;
    var codes: std.Io.Writer.Allocating = .init(c.a);
    for (result.blobs) |b| {
        const code = b.file[0 .. b.file.len - ".gkloc".len];
        codes.writer.print("{s}\n", .{code}) catch return error.OutOfMemory;
        try entries.append(c.a, .{ .id = assets.localeId(c.asset.id, code), .kind = .loc_blob, .flags = 0, .payload = b.bytes });
    }
    try entries.append(c.a, .{ .id = c.asset.id, .kind = .loc, .flags = 0, .payload = codes.written() });
    const gens = try c.a.alloc(cache.ObjGen, 1);
    gens[0] = .{ .name = try c.genName(""), .bytes = result.zig_source };
    return .{ .entries = entries.items, .gens = gens, .notes = notes.written() };
}

fn locDiagLocation(c: *Context, d: loc_bake.bake.Diag) Allocator.Error![]const u8 {
    const file = if (d.file.len != 0) d.file else "languages.json";
    if (d.line != 0) return std.fmt.allocPrint(c.a, "{s}/{s}:{d}:1", .{ c.asset.path, file, d.line });
    return std.fmt.allocPrint(c.a, "{s}/{s}", .{ c.asset.path, file });
}

fn locDiagMessage(c: *Context, d: loc_bake.bake.Diag) Allocator.Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(c.a);
    const parts = [_][]const u8{ "table", d.table, "key", d.key, "locale", d.locale };
    var i: usize = 0;
    while (i < parts.len) : (i += 2) {
        if (parts[i + 1].len != 0) w.writer.print("{s} {s}, ", .{ parts[i], parts[i + 1] }) catch return error.OutOfMemory;
    }
    if (d.column != 0) w.writer.print("column {d}, ", .{d.column}) catch return error.OutOfMemory;
    w.writer.writeAll(d.message) catch return error.OutOfMemory;
    return w.written();
}

// --- particles -----------------------------------------------------------------------------------------------------

fn bakeParticles(c: *Context) Error!cache.Object {
    const data = try c.readFile(c.asset.path);
    // The payload is the source text plus a NUL, which the run-time loader (`particles.load`) takes as is.
    const source = try c.a.allocSentinel(u8, data.len, 0);
    @memcpy(source, data);
    var report: std.Io.Writer.Allocating = .init(c.a);
    const loaded = gabkit.particles.load(c.gpa, c.asset.path, source, &report.writer, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            c.diags.addTextLines(c.asset.path, .err, report.written());
            if (c.diags.errors == 0) c.diags.err(c.asset.path, "{s}", .{@errorName(e)});
            return error.BakeFailed;
        },
    };
    loaded.deinit(c.gpa);
    return single(c, .particles, 0, source[0 .. data.len + 1]);
}

// --- config --------------------------------------------------------------------------------------------------------

fn bakeConstants(c: *Context, s: settings.ConfigConstants) Error!cache.Object {
    const data = try c.readFile(c.asset.path);
    var detail: gabkit.foundation.ErrorDetail = .{};
    const g = config.constants.generateWith(c.a, data, std.fs.path.basename(c.asset.path), .{ .float_type = if (s.f32) .f32 else .f64 }, &detail) catch |e|
        return c.fail("{s}: {s}", .{ @errorName(e), detail.message() });
    const gens = try c.a.alloc(cache.ObjGen, 1);
    gens[0] = .{ .name = try c.genName(""), .bytes = g.source };
    var o = try single(c, .config_constants, 0, g.blob);
    o.gens = gens;
    return o;
}

fn bakeTable(c: *Context, s: settings.ConfigTable) Error!cache.Object {
    if (s.table.len == 0) return c.fail("import settings must name the schema: `.table = \"<schema>\"`", .{});
    const def = tables.find(c.tables, s.table) orelse return c.fail("unknown table schema '{s}' (this baker knows: {s})", .{ s.table, try knownTables(c) });
    const data = try c.readFile(c.asset.path);
    var deps: std.ArrayList(config.bake.Dep) = .empty;
    for (s.deps) |dep_name| {
        const blob = for (c.dep_blobs) |d| {
            if (std.mem.eql(u8, d.name, dep_name)) break d.bytes;
        } else return c.fail("dependency '{s}' is not a config table asset", .{dep_name});
        const aligned = try config.ConfigBytes.copyFrom(c.a, blob);
        // The dependency's schema id is in its blob header; the row-ref check inside the baker uses it.
        const info = config.blob.peek(aligned.bytes) catch return c.fail("dependency '{s}' is not a table blob", .{dep_name});
        try deps.append(c.a, .{ .schema_id = info.schema_id, .blob = aligned.bytes });
    }
    var detail: gabkit.foundation.ErrorDetail = .{};
    const csv = std.ascii.endsWithIgnoreCase(c.asset.path, ".csv");
    const blob = def.bake(c.a, data, .{
        .format = if (csv) .csv else .json,
        .deps = deps.items,
        .index = std.meta.stringToEnum(config.bake.IndexMode, @tagName(s.index)).?,
    }, &detail) catch |e| return c.fail("{s}: {s}", .{ @errorName(e), detail.message() });
    var o = try single(c, .config_table, 0, blob);
    if (s.keys.len != 0) {
        var w: std.Io.Writer.Allocating = .init(c.a);
        def.keys(blob, s.keys, &w.writer) catch |e| return c.fail("`keys`: {s} (needs a string-keyed table)", .{@errorName(e)});
        const gens = try c.a.alloc(cache.ObjGen, 1);
        gens[0] = .{ .name = try c.genName(""), .bytes = w.written() };
        o.gens = gens;
    }
    return o;
}

fn knownTables(c: *Context) Allocator.Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(c.a);
    for (c.tables, 0..) |t, i| w.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", t.name }) catch return error.OutOfMemory;
    return if (c.tables.len == 0) "none" else w.written();
}

// --- UI ------------------------------------------------------------------------------------------------------------

/// `ui-bake` lists absolute real paths. A file inside the asset root is stored relative to it (no leading '/'), so the
/// record stays valid when the same project is baked from another directory (the build system hands the baker a new
/// snapshot directory per source change); only files outside the root stay absolute.
fn rootRelativeDeps(c: *Context, absolute: []const []const u8) Error![]const []const u8 {
    const root = c.root.realPathFileAlloc(c.io, ".", c.a) catch |e| return c.fail("cannot resolve the asset root: {s}", .{@errorName(e)});
    var out: std.ArrayList([]const u8) = .empty;
    for (absolute) |file| {
        const inside = file.len > root.len + 1 and std.mem.startsWith(u8, file, root) and file[root.len] == std.fs.path.sep;
        try out.append(c.a, if (inside) file[root.len + 1 ..] else file);
    }
    return cache.normalizeDeps(c.a, out.items);
}

fn bakeUi(c: *Context, s: settings.Ui) Error!cache.Object {
    const exe = c.ui_bake orelse return c.fail("a UI bundle needs the UI baker: pass `--ui-bake PATH` (the `ui-bake` executable of the gabkit_ui package)", .{});
    const cwd = Io.Dir.cwd();
    const tmp_rel = c.tmp_dir;
    cwd.deleteTree(c.io, tmp_rel) catch {};
    cwd.createDirPath(c.io, tmp_rel) catch |e| return c.fail("cannot create '{s}': {s}", .{ tmp_rel, @errorName(e) });
    defer cwd.deleteTree(c.io, tmp_rel) catch {};

    const src = try std.fs.path.join(c.a, &.{ c.root_path, c.asset.path });
    const uib = try std.fmt.allocPrint(c.a, "{s}/out.uib", .{tmp_rel});
    const bindings = try std.fmt.allocPrint(c.a, "{s}/bindings.zig", .{tmp_rel});
    const depfile = try std.fmt.allocPrint(c.a, "{s}/deps.txt", .{tmp_rel});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ exe, src, "-o", uib, "--emit-zig", bindings, "--depfile", depfile });
    var fonts_rel = s.fonts;
    if (fonts_rel.len == 0) {
        const probe = try std.fmt.allocPrint(c.a, "{s}/fonts.zon", .{c.asset.path});
        if (c.root.access(c.io, probe, .{})) |_| fonts_rel = "fonts.zon" else |_| {}
    }
    if (fonts_rel.len != 0) try argv.appendSlice(c.a, &.{ "--fonts", try std.fs.path.join(c.a, &.{ src, fonts_rel }) });
    if (s.palette.len != 0) try argv.appendSlice(c.a, &.{ "--palette", try std.fs.path.join(c.a, &.{ src, s.palette }) });
    if (s.rich_names.len != 0) try argv.appendSlice(c.a, &.{ "--rich-names", try std.fs.path.join(c.a, &.{ src, s.rich_names }) });
    if (s.verify) try argv.append(c.a, "--verify");

    const result = std.process.run(c.gpa, c.io, .{ .argv = argv.items }) catch |e| return c.fail("cannot run '{s}': {s}", .{ exe, @errorName(e) });
    defer c.gpa.free(result.stdout);
    defer c.gpa.free(result.stderr);
    const ok = result.term == .exited and result.term.exited == 0;
    if (!ok) {
        const before = c.diags.errors;
        c.diags.addTextLines(c.asset.path, .err, result.stderr);
        c.diags.addTextLines(c.asset.path, .err, result.stdout);
        if (c.diags.errors == before) c.diags.err(c.asset.path, "ui-bake failed", .{});
        return error.BakeFailed;
    }
    const blob = cwd.readFileAlloc(c.io, uib, c.a, .limited(1 << 30)) catch |e| return c.fail("ui-bake wrote no .uib: {s}", .{@errorName(e)});
    const zig_source = cwd.readFileAlloc(c.io, bindings, c.a, .limited(64 << 20)) catch |e| return c.fail("ui-bake wrote no bindings: {s}", .{@errorName(e)});
    const deps_text = cwd.readFileAlloc(c.io, depfile, c.a, .limited(16 << 20)) catch |e| return c.fail("ui-bake wrote no dependency list: {s}", .{@errorName(e)});
    var entries: std.ArrayList(cache.ObjEntry) = .empty;
    try entries.append(c.a, .{ .id = c.asset.id, .kind = .ui, .flags = 0, .payload = blob });
    if (fonts_rel.len != 0) {
        const sidecar = try std.fmt.allocPrint(c.a, "{s}.fonts.zon", .{uib});
        const text = cwd.readFileAlloc(c.io, sidecar, c.a, .limited(64 << 20)) catch |e| return c.fail("ui-bake wrote no font catalog: {s}", .{@errorName(e)});
        try entries.append(c.a, .{ .id = assets.subId(c.asset.id, "fonts"), .kind = .ui_fonts, .flags = 0, .payload = text });
    }
    const gens = try c.a.alloc(cache.ObjGen, 1);
    gens[0] = .{ .name = try c.genName(""), .bytes = zig_source };
    var notes: []const u8 = "";
    if (std.mem.trim(u8, result.stderr, " \r\n").len != 0) {
        var w: std.Io.Writer.Allocating = .init(c.a);
        var lines = std.mem.splitScalar(u8, result.stderr, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \r");
            if (t.len != 0) w.writer.print("{s}: warning: {s}\n", .{ c.asset.path, t }) catch return error.OutOfMemory;
        }
        notes = w.written();
        c.diags.addTextLines(c.asset.path, .warn, notes);
    }
    const listed = try cache.parseDepfile(c.a, deps_text);
    return .{ .entries = entries.items, .gens = gens, .notes = notes, .deps = try rootRelativeDeps(c, listed.files), .missing = try rootRelativeDeps(c, listed.missing) };
}

fn depBlob(c: *Context, name: []const u8) ?[]const u8 {
    for (c.dep_blobs) |d| if (std.mem.eql(u8, d.name, name)) return d.bytes;
    return null;
}

/// One locale's glyph atlas: `ui-glyph-bake` over the bundle's baked `.uib` and font catalog and that locale's `GKLC`
/// blob (`dep_blobs` "uib", "fonts", "gkloc", written to the scratch directory). The files it reads besides those
/// (font files, `glyphs.zon`, rich names) are the object's dependencies.
fn bakeGlyphAtlas(c: *Context, s: settings.GlyphAtlas) Error!cache.Object {
    const exe = c.glyph_bake orelse return c.fail("`.glyphs` needs the glyph baker: pass `--glyph-bake PATH` (the `ui-glyph-bake` executable of the gabkit_ui package)", .{});
    const fonts = depBlob(c, "fonts") orelse return c.fail("`.glyphs` needs the bundle's font map ({s}/fonts.zon or `.fonts`)", .{s.ui});
    const cwd = Io.Dir.cwd();
    const tmp_rel = c.tmp_dir;
    cwd.deleteTree(c.io, tmp_rel) catch {};
    cwd.createDirPath(c.io, tmp_rel) catch |e| return c.fail("cannot create '{s}': {s}", .{ tmp_rel, @errorName(e) });
    defer cwd.deleteTree(c.io, tmp_rel) catch {};

    const uib = try std.fmt.allocPrint(c.a, "{s}/ui.uib", .{tmp_rel});
    const catalog = try std.fmt.allocPrint(c.a, "{s}/ui.uib.fonts.zon", .{tmp_rel});
    const gkloc = try std.fmt.allocPrint(c.a, "{s}/locale.gkloc", .{tmp_rel});
    for ([_][]const u8{ uib, catalog, gkloc }, [_][]const u8{ depBlob(c, "uib").?, fonts, depBlob(c, "gkloc").? }) |path, data| {
        cwd.writeFile(c.io, .{ .sub_path = path, .data = data }) catch |e| return c.fail("cannot write '{s}': {s}", .{ path, @errorName(e) });
    }
    const out_dir = try std.fmt.allocPrint(c.a, "{s}/out", .{tmp_rel});
    const depfile = try std.fmt.allocPrint(c.a, "{s}/deps.txt", .{tmp_rel});
    const ui_dir = try std.fs.path.join(c.a, &.{ c.root_path, s.ui });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ exe, "--uib", uib, "--fonts", catalog, "-o", out_dir, "--depfile", depfile });
    try argv.appendSlice(c.a, &.{ "--font-root", try std.fs.path.join(c.a, &.{ ui_dir, s.font_root }) });
    try argv.appendSlice(c.a, &.{ "--locale-blob", try std.fmt.allocPrint(c.a, "{s}={s}", .{ s.locale, gkloc }) });
    try argv.appendSlice(c.a, &.{ "--page-size", try std.fmt.allocPrint(c.a, "{d}", .{s.page_size}) });
    try argv.appendSlice(c.a, &.{ "--max-pages", try std.fmt.allocPrint(c.a, "{d}", .{s.max_pages}) });
    if (s.rich_names.len != 0) try argv.appendSlice(c.a, &.{ "--rich-names", try std.fs.path.join(c.a, &.{ ui_dir, s.rich_names }) });
    if (s.config.len != 0) try argv.appendSlice(c.a, &.{ "--config", try std.fs.path.join(c.a, &.{ ui_dir, s.config }) });
    if (s.strict) try argv.append(c.a, "--strict");

    const result = std.process.run(c.gpa, c.io, .{ .argv = argv.items }) catch |e| return c.fail("cannot run '{s}': {s}", .{ exe, @errorName(e) });
    defer c.gpa.free(result.stdout);
    defer c.gpa.free(result.stderr);
    // The tool prefixes its lines with the locale code; they belong to this asset.
    const messages = try relabel(c, result.stderr, s.locale);
    if (!(result.term == .exited and result.term.exited == 0)) {
        const before = c.diags.errors;
        c.diags.addTextLines(c.asset.path, .err, messages);
        if (c.diags.errors == before) c.diags.err(c.asset.path, "ui-glyph-bake failed", .{});
        return error.BakeFailed;
    }
    c.diags.addTextLines(c.asset.path, .warn, messages);
    const atlas_path = try std.fmt.allocPrint(c.a, "{s}/{s}.gkga", .{ out_dir, s.locale });
    const atlas = cwd.readFileAlloc(c.io, atlas_path, c.a, .limited(1 << 31)) catch |e| return c.fail("ui-glyph-bake wrote no atlas: {s}", .{@errorName(e)});
    const deps_text = cwd.readFileAlloc(c.io, depfile, c.a, .limited(16 << 20)) catch |e| return c.fail("ui-glyph-bake wrote no dependency list: {s}", .{@errorName(e)});
    // The scratch copies of the bundle, catalog and locale blob are keyed by their bytes already; record the real files.
    const tmp_real = cwd.realPathFileAlloc(c.io, tmp_rel, c.a) catch |e| return c.fail("cannot resolve '{s}': {s}", .{ tmp_rel, @errorName(e) });
    const listed = try cache.parseDepfile(c.a, deps_text);
    var real_deps: std.ArrayList([]const u8) = .empty;
    for (listed.files) |file| {
        const inside = file.len > tmp_real.len and std.mem.startsWith(u8, file, tmp_real) and file[tmp_real.len] == std.fs.path.sep;
        if (!inside) try real_deps.append(c.a, file);
    }
    const entries = try c.a.alloc(cache.ObjEntry, 1);
    entries[0] = .{ .id = c.asset.id, .kind = .glyph_atlas, .flags = 0, .payload = atlas };
    return .{ .entries = entries, .notes = messages, .deps = try rootRelativeDeps(c, real_deps.items), .missing = try rootRelativeDeps(c, listed.missing) };
}

/// `ui-glyph-bake`'s stderr with each `<code>: ` prefix replaced by the asset path; located lines stay; the rest get the
/// path and `warning:`.
fn relabel(c: *Context, text: []const u8, code: []const u8) Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(c.a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0) continue;
        const own = line.len > code.len + 2 and std.mem.startsWith(u8, line, code) and std.mem.startsWith(u8, line[code.len..], ": ");
        if (!own and (std.mem.find(u8, line, ": error: ") != null or std.mem.find(u8, line, ": warning: ") != null)) {
            // Already located (a ZON parse error names its file).
            w.writer.print("{s}\n", .{line}) catch return error.OutOfMemory;
            continue;
        }
        const rest = if (own) line[code.len + 2 ..] else line;
        const tagged = std.mem.startsWith(u8, rest, "warning: ") or std.mem.startsWith(u8, rest, "error: ") or std.mem.startsWith(u8, rest, "note: ");
        w.writer.print("{s}: {s}{s}\n", .{ c.asset.path, if (tagged) "" else "warning: ", rest }) catch return error.OutOfMemory;
    }
    return w.written();
}
