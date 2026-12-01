//! ui-glyph-bake: bakes one glyph atlas (`GKGA`, docs/formats/glyph-atlas.md) per locale from a baked UI bundle, its
//! font catalog and the locale catalogs (`GKLC`). Every loc string, every literal string of the bundle and the
//! placeholder characters of strings with arguments are laid out with every SDF shaping identity of the catalog on a
//! harvest engine (the real engine, made by `Catalog.createEngine`, whose atlas never evicts); the keys it rasterized
//! are what the runtime builds for the same text, by construction.
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const loc = @import("gk_loc");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const bake = shaped.glyph_bake;
const rich = ui.rich;

const usage =
    \\usage: ui-glyph-bake --uib F.uib --font-root DIR (--loc DIR | --locale-blob CODE=FILE...) -o OUT_DIR
    \\         [--fonts F.uib.fonts.zon] [--rich-names N.zon] [--config glyphs.zon] [--page-size 1024]
    \\         [--max-pages 16] [--report FILE] [--depfile FILE] [--strict]
    \\
    \\--strict: a character no font covers is an error (exit 1, same text as the warning, no atlas) instead of a warning.
    \\
;

/// `glyphs.zon`.
const Config = struct {
    /// Characters added to the placeholder set of every string with arguments (idle suffixes such as "KMBT").
    extra: []const u8 = "",
    /// Narrowing: the strings of these tables are laid out with only these styles' identities.
    tables: []const struct { table: []const u8, styles: []const []const u8 } = &.{},
};

const Locale = struct { code: []const u8, path: []const u8 };

/// A shaping identity: styles with the same fonts, weight, italic and mode shape and raster the same glyphs.
const Identity = struct {
    /// Representative style (the first in catalog order).
    style: shaped.api.StyleId,
    name: []const u8,
    hashes: []const u64,
    weight: f32,
    italic: bool,
    /// Faces of the font chain, for the coverage check.
    chain: []const shaped.FaceId = &.{},
    strings: usize = 0,

    fn same(a: Identity, b: Identity) bool {
        return a.weight == b.weight and a.italic == b.italic and std.mem.eql(u64, a.hashes, b.hashes);
    }
};

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-glyph-bake", run);
}

fn run(init: std.process.Init, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const a = init.arena.allocator();
    const cwd = Io.Dir.cwd();
    var uib_path: ?[]const u8 = null;
    var fonts_path: ?[]const u8 = null;
    var font_root: ?[]const u8 = null;
    var rich_names_path: ?[]const u8 = null;
    var loc_dir: ?[]const u8 = null;
    var config_path: ?[]const u8 = null;
    var report_path: ?[]const u8 = null;
    var depfile_path: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var page_size: u16 = 1024;
    var max_pages: u16 = 16;
    var strict = false;
    var locales: std.ArrayList(Locale) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--strict")) {
            strict = true;
            continue;
        }
        if (i + 1 >= args.len) {
            try err.print("{s}: missing value\n{s}", .{ arg, usage });
            return 2;
        }
        const value = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, arg, "--uib")) uib_path = value else if (std.mem.eql(u8, arg, "--fonts")) fonts_path = value else if (std.mem.eql(u8, arg, "--font-root")) font_root = value else if (std.mem.eql(u8, arg, "--rich-names")) rich_names_path = value else if (std.mem.eql(u8, arg, "--loc")) loc_dir = value else if (std.mem.eql(u8, arg, "--config")) config_path = value else if (std.mem.eql(u8, arg, "--report")) report_path = value else if (std.mem.eql(u8, arg, "--depfile")) depfile_path = value else if (std.mem.eql(u8, arg, "-o")) out_dir = value else if (std.mem.eql(u8, arg, "--page-size")) {
            page_size = std.fmt.parseInt(u16, value, 10) catch 0;
            if (page_size < 8 or page_size > 4096 or page_size % 8 != 0) {
                try err.print("--page-size: a multiple of 8 from 8 to 4096, not '{s}'\n", .{value});
                return 2;
            }
        } else if (std.mem.eql(u8, arg, "--max-pages")) {
            max_pages = std.fmt.parseInt(u16, value, 10) catch 0;
            if (max_pages == 0) {
                try err.print("--max-pages: a positive number, not '{s}'\n", .{value});
                return 2;
            }
        } else if (std.mem.eql(u8, arg, "--locale-blob")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse {
                try err.print("--locale-blob: CODE=FILE, not '{s}'\n", .{value});
                return 2;
            };
            try locales.append(a, .{ .code = value[0..eq], .path = value[eq + 1 ..] });
        } else {
            try err.print("unknown argument '{s}'\n{s}", .{ arg, usage });
            return 2;
        }
    }
    if (uib_path == null or font_root == null or out_dir == null or (loc_dir == null and locales.items.len == 0)) {
        try err.writeAll(usage);
        return 2;
    }
    if (loc_dir) |dir_path| {
        try listLocales(a, init.io, dir_path, &locales);
        if (locales.items.len == 0) {
            try err.print("error: '{s}' has no .gkloc catalogs\n", .{dir_path});
            return 2;
        }
    }
    std.mem.sort(Locale, locales.items, {}, struct {
        fn less(_: void, x: Locale, y: Locale) bool {
            return std.mem.lessThan(u8, x.code, y.code);
        }
    }.less);
    for (locales.items[1..], 1..) |locale, n| if (std.mem.eql(u8, locale.code, locales.items[n - 1].code)) {
        try err.print("locale '{s}' is given twice\n", .{locale.code});
        return 2;
    };

    var deps: std.ArrayList([]const u8) = .empty;
    // Inputs probed but absent: recorded in the depfile by absolute path, marked `?`.
    var missing: std.ArrayList([]const u8) = .empty;
    const uib_bytes = try readInput(a, init.io, uib_path.?, &deps);
    const catalog_path = fonts_path orelse try std.fmt.allocPrint(a, "{s}.fonts.zon", .{uib_path.?});
    const catalog_source = try a.dupeSentinel(u8, try readInput(a, init.io, catalog_path, &deps), 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const catalog = ui.fonts.Catalog.parse(.{ .gpa = init.gpa, .arena = a, .source = catalog_source, .diagnostics = &diag }) catch |e| {
        if (e == error.ParseZon) try err.print("{f}\n", .{diag.fmt(catalog_path)});
        return e;
    };
    const rich_names: ui.bake.RichNames = if (rich_names_path) |path| try parseZon(ui.bake.RichNames, init, try readInput(a, init.io, path, &deps), path, err) else .{};
    const config: Config = if (config_path) |path| try parseZon(Config, init, try readInput(a, init.io, path, &deps), path, err) else .{};
    var project = try ui.Project.loadWithCatalog(init.gpa, uib_bytes, catalog);
    defer project.deinit();

    // Font files, once each.
    var files: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (catalog.styles) |style| for (style.files) |file| {
        if (!ui.schema.assetPath(file)) {
            try err.print("{s}: invalid font path '{s}'\n", .{ catalog_path, file });
            return 1;
        }
        const entry = try files.getOrPut(a, file);
        if (entry.found_existing) continue;
        const path = try std.fs.path.join(a, &.{ font_root.?, file });
        entry.value_ptr.* = readInput(a, init.io, path, &deps) catch |e| bundled: {
            // A name the font root lacks may be one of GabKit's bundled fonts (as `bundled_assets` serves it at runtime).
            // The probed path joins the depfile, so adding the font there later rebakes.
            if (e == error.FileNotFound) for (shaped.bundled_assets) |asset| {
                if (!std.mem.eql(u8, asset.path, file)) continue;
                try missing.append(a, path);
                try err.print("{s}: warning: not found; using GabKit's bundled '{s}'\n", .{ path, file });
                break :bundled asset.bytes;
            };
            try err.print("{s}: {s}\n", .{ path, @errorName(e) });
            return 1;
        };
    };
    const assets = try a.alloc(shaped.FontAsset, files.count());
    for (assets, files.keys(), files.values()) |*asset, file, data| asset.* = .{ .path = file, .bytes = data };

    // Rich names as the runtime parses them; icons only need distinct ids (they are inline objects, not glyphs).
    const icons = try a.alloc(rich.Named(shaped.api.Icon), rich_names.icons.len);
    for (icons, rich_names.icons, 0..) |*icon, named, n| icon.* = .{ .name = named.name, .value = .{ .id = @intCast(n), .inherit_tint = named.inherit_tint } };
    const names: rich.Names = .{ .styles = rich_names.styles, .icons = icons, .fx = rich_names.fx };

    // Literal and baked rich strings of the bundle: laid out in every locale.
    var literals: std.ArrayList(Text) = .empty;
    for (project.model.nodes) |node| {
        if (node.local.text) |t| try addString(a, &literals, t.str);
        try addPatches(a, &literals, node.local.overrides);
    }
    for (project.model.documents) |doc| for (doc.states) |group| for (group.states) |state| {
        try addPatches(a, &literals, state.set);
    };

    var report: Io.Writer.Allocating = .init(a);
    var failed = false;
    for (locales.items) |locale| {
        const blob = try readInput(a, init.io, locale.path, &deps);
        var gklc = loc.Catalog.load(blob) catch |e| {
            try err.print("{s}: not a locale catalog ({s})\n", .{ locale.path, @errorName(e) });
            failed = true;
            continue;
        };
        const status = try bakeLocale(init, .{
            .catalog = catalog,
            .project = project,
            .assets = assets,
            .names = names,
            .config = config,
            .literals = literals.items,
            .locale = locale,
            .gklc = &gklc,
            .blob = blob,
            .page_size = page_size,
            .max_pages = max_pages,
            .out_dir = out_dir.?,
            .strict = strict,
        }, &report.writer, err);
        failed = failed or !status;
    }
    try out.writeAll(report.written());
    if (report_path) |path| try cwd.writeFile(init.io, .{ .sub_path = path, .data = report.written() });
    if (depfile_path) |path| {
        var list: Io.Writer.Allocating = .init(a);
        for (deps.items) |file| try list.writer.print("{s}\n", .{try cwd.realPathFileAlloc(init.io, file, a)});
        for (missing.items) |file| {
            // The folder resolves like the inputs above when it exists; the file itself does not.
            const dir = std.fs.path.dirname(file) orelse ".";
            const absolute = if (cwd.realPathFileAlloc(init.io, dir, a)) |real|
                try std.fs.path.join(a, &.{ real, std.fs.path.basename(file) })
            else |_|
                try std.fs.path.resolveAlloc(a, &.{ try cwd.realPathFileAlloc(init.io, ".", a), file });
            try list.writer.print("?{s}\n", .{absolute});
        }
        try cwd.writeFile(init.io, .{ .sub_path = path, .data = list.written() });
    }
    return if (failed) 1 else 0;
}

fn readInput(a: Allocator, io: Io, path: []const u8, deps: *std.ArrayList([]const u8)) ![]const u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
    try deps.append(a, path);
    return bytes;
}

fn parseZon(comptime T: type, init: std.process.Init, bytes: []const u8, path: []const u8, err: *Io.Writer) !T {
    const a = init.arena.allocator();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = init.gpa, .arena = a, .source = try a.dupeSentinel(u8, bytes, 0), .diagnostics = &diagnostics }) catch |e| {
        if (e == error.ParseZon) try err.print("{f}\n", .{diagnostics.fmt(path)});
        return e;
    };
}

fn listLocales(a: Allocator, io: Io, dir_path: []const u8, locales: *std.ArrayList(Locale)) !void {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".gkloc")) continue;
        const code = try a.dupe(u8, entry.name[0 .. entry.name.len - ".gkloc".len]);
        try locales.append(a, .{ .code = code, .path = try std.fs.path.join(a, &.{ dir_path, entry.name }) });
    }
}

/// A bundle string: plain text, rich markup, or a baked rich wire.
const Text = union(enum) { plain: []const u8, markup: []const u8, wire: []const u8 };

fn addString(a: Allocator, list: *std.ArrayList(Text), str: ui.schema.String) !void {
    switch (str) {
        .literal => |bytes| try list.append(a, .{ .plain = bytes }),
        .key => {},
        .rich => |markup| try list.append(a, .{ .markup = markup }),
        .rich_key => |r| try list.append(a, .{ .markup = r.source }),
        .baked_rich => |b| try list.append(a, .{ .wire = b.wire }),
    }
}

fn addPatches(a: Allocator, list: *std.ArrayList(Text), patches: []const ui.schema.Patch) !void {
    for (patches) |patch| if (patch.prop == .text and patch.value == .text) try addString(a, list, patch.value.text);
}

const Job = struct {
    catalog: ui.fonts.Catalog,
    project: ui.Project,
    assets: []const shaped.FontAsset,
    names: rich.Names,
    config: Config,
    literals: []const Text,
    locale: Locale,
    gklc: *loc.Catalog,
    blob: []const u8,
    page_size: u16,
    max_pages: u16,
    out_dir: []const u8,
    /// `--strict`: a character no font covers fails the locale.
    strict: bool,
};

const Uncovered = struct { cp: u32, example: []const u8 };

/// Harvests and bakes one locale. Returns false after reporting an error.
fn bakeLocale(init: std.process.Init, job: Job, report: *Io.Writer, err: *Io.Writer) !bool {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const code = job.locale.code;
    var engine = try job.catalog.createEngine(shaped, init.gpa, job.project, job.assets, .{ .atlas = bake.harvest_atlas });
    defer engine.deinit();
    const api = engine.apiEngine();

    // Identities of the SDF styles; bitmap styles are not baked in v1.
    var identities: std.ArrayList(Identity) = .empty;
    const style_identity = try a.alloc(?usize, job.catalog.styles.len);
    var bitmap_styles: usize = 0;
    for (job.catalog.styles, style_identity) |style, *slot| {
        slot.* = null;
        if (style.mode == .bitmap) {
            bitmap_styles += 1;
            continue;
        }
        const id = try api.style(style.name);
        const spec = engine.styleSpec(id).?;
        const hashes = try a.alloc(u64, spec.fonts.len);
        const chain = try a.alloc(shaped.FaceId, spec.fonts.len);
        for (spec.fonts, hashes, chain) |file, *hash, *face| {
            const data = try engine.fonts.fileData(file.path);
            hash.* = engine.fonts.contentHash(data) orelse return error.FontLoad;
            face.* = try engine.fonts.openKey(.{ .data = data, .index = file.index, .weight = spec.weight, .width = spec.width, .italic = spec.italic, .paint_synthesis = false });
        }
        const identity: Identity = .{ .style = id, .name = style.name, .hashes = hashes, .weight = spec.weight, .italic = spec.italic, .chain = chain };
        slot.* = for (identities.items, 0..) |known, n| {
            if (known.same(identity)) break n;
        } else blk: {
            try identities.append(a, identity);
            break :blk identities.items.len - 1;
        };
    }
    if (bitmap_styles != 0) try report.print("{s}: note: {d} bitmap styles are not baked (v1); their glyphs rasterize at runtime\n", .{ code, bitmap_styles });
    if (identities.items.len == 0) {
        try report.print("{s}: note: no SDF style, nothing to bake\n", .{code});
    }
    var style_set: std.hash.XxHash3 = .init(0);
    for (identities.items) |identity| {
        style_set.update(std.mem.sliceAsBytes(identity.hashes));
        style_set.update(std.mem.asBytes(&identity.weight));
        style_set.update(&[_]u8{@intFromBool(identity.italic)});
    }

    // Table narrowing: identities per table index; null = every identity.
    const table_identities = try a.alloc(?[]const usize, job.gklc.tableCount());
    @memset(table_identities, null);
    for (job.config.tables) |narrow| {
        const table = for (0..job.gklc.tableCount()) |n| {
            if (std.mem.eql(u8, job.gklc.tableName(@intCast(n)), narrow.table)) break n;
        } else {
            try err.print("{s}: warning: glyphs.zon names table '{s}', which the catalog does not have\n", .{ code, narrow.table });
            continue;
        };
        var list: std.ArrayList(usize) = .empty;
        for (narrow.styles) |name| {
            const index = for (job.catalog.styles, 0..) |style, n| {
                if (std.mem.eql(u8, style.name, name)) break n;
            } else {
                try err.print("{s}: error: glyphs.zon table '{s}' names style '{s}', which the font catalog does not have\n", .{ code, narrow.table, name });
                return false;
            };
            const identity = style_identity[index] orelse continue;
            if (std.mem.indexOfScalar(usize, list.items, identity) == null) try list.append(a, identity);
        }
        table_identities[table] = list.items;
    }
    const all = try a.alloc(usize, identities.items.len);
    for (all, 0..) |*slot, n| slot.* = n;

    // The placeholder characters of argument slots.
    const symbols = job.gklc.numberSymbols();
    var placeholder: std.ArrayList(u8) = .empty;
    try placeholder.appendSlice(a, "0123456789+-\u{2212}.,%\u{00d7}");
    try placeholder.appendSlice(a, symbols.decimal);
    try placeholder.appendSlice(a, symbols.group);
    var percent = std.mem.splitSequence(u8, symbols.percent, "{}");
    while (percent.next()) |part| try placeholder.appendSlice(a, part);
    try placeholder.appendSlice(a, job.config.extra);
    const args: rich.Arguments = @splat(placeholder.items);

    var harvest: Harvest = .{ .a = a, .engine = &engine, .lang = code, .identities = identities.items, .uncovered = try a.alloc(std.AutoArrayHashMapUnmanaged(u32, []const u8), identities.items.len), .err = err };
    for (harvest.uncovered) |*map| map.* = .empty;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    var invalid: usize = 0;
    for (0..job.gklc.tableCount()) |table| {
        const range = job.gklc.tableRange(@intCast(table));
        const targets = table_identities[table] orelse all;
        for (range.first..range.first + range.count) |entry| {
            _ = scratch.reset(.retain_capacity);
            const id: loc.Id = @intCast(entry);
            const markup = job.gklc.markupOf(id);
            const template = try parseMarkup(scratch.allocator(), markup, job.names) orelse {
                invalid += 1;
                continue;
            };
            // Coverage is checked on the authored text; the placeholder set in the slots is speculative.
            try harvest.check(targets, template.text, job.gklc.name(id));
            const filled = if (job.gklc.argMask(id) != 0) try fill(scratch.allocator(), template, markup, args) else template;
            if (filled) |value| try harvest.layout(targets, value);
            if (job.gklc.argMask(id) != 0) try harvest.placeholders(targets, placeholder.items);
        }
    }
    if (invalid != 0) try err.print("{s}: warning: {d} entries have markup the rich-text parser rejects; the runtime shows their baked source\n", .{ code, invalid });
    for (job.literals) |item| {
        _ = scratch.reset(.retain_capacity);
        const parsed: ?rich.Attributed = switch (item) {
            .plain => |bytes| .{ .text = bytes, .attrs = .{}, .links = &.{}, .slots = &.{} },
            .markup => |markup| try parseMarkup(scratch.allocator(), markup, job.names),
            .wire => |wire| blk: {
                const capacity = ui.rich_wire.capacity(wire) catch break :blk null;
                break :blk ui.rich_wire.decode(wire, try capacity.alloc(scratch.allocator())) catch null;
            },
        };
        if (parsed) |value| {
            try harvest.check(all, value.text, "(UI literal)");
            try harvest.layout(all, value);
        }
    }
    // The ellipsis `max_lines` truncation adds.
    for (identities.items) |identity| try harvest.request(identity.style, "\u{2026}", null);
    _ = api.takeUploads();

    var uncovered_failed = false;
    for (identities.items, harvest.uncovered) |identity, map| {
        if (map.count() == 0) continue;
        var chars: Io.Writer.Allocating = .init(a);
        for (map.keys()[0..@min(8, map.count())]) |cp| try chars.writer.print("{s}U+{X:0>4}", .{ if (chars.written().len == 0) "" else " ", cp });
        try err.print("{s}: {s}: {d} characters no font of style '{s}' covers ({s}; first in '{s}'){s}\n", .{
            code,
            if (job.strict) "error" else "warning",
            map.count(),
            identity.name,
            chars.written(),
            map.values()[0],
            if (job.strict) "" else "; they rasterize at runtime with the OS fallback font",
        });
        uncovered_failed = job.strict;
    }
    if (uncovered_failed) {
        // An atlas left by an earlier lenient bake must not outlive the failure.
        const stale = try std.fmt.allocPrint(a, "{s}/{s}.gkga", .{ job.out_dir, code });
        Io.Dir.cwd().deleteFile(init.io, stale) catch |failure| switch (failure) {
            error.FileNotFound => {},
            else => return failure,
        };
        return false;
    }

    const locale_hash = loc.layout.rd64(job.blob, loc.layout.h.content_hash);
    var result = try bake.bake(init.gpa, &engine, .{
        .page_size = job.page_size,
        .max_pages = job.max_pages,
        .locale = code,
        .locale_hash = locale_hash,
        .style_set_hash = style_set.final(),
        .pseudo = job.gklc.isPseudo(),
    });
    defer result.deinit(init.gpa);
    const r = result.report;
    try report.print("{s}: {d} glyphs ({d} empty), {d} pages of {d}, fill {d:.1}%, {d} bytes, {d} identities\n", .{ code, r.glyphs, r.empty, r.pages, job.page_size, r.fill * 100, r.bytes, identities.items.len });
    for (r.faces) |face| {
        try report.print("  {s} (weight {d}, italic {any}, synthesis {any}): {d} glyphs, {d} empty, {d} tiles\n", .{ face.face.path, face.face.weight, face.face.italic, face.face.paint_synthesis, face.glyphs, face.empty, face.tiles });
        if (face.notdef != 0) try err.print("{s}: warning: {s} drew .notdef for {d} glyph keys\n", .{ code, face.face.path, face.notdef });
    }
    if (r.empties_dropped) try err.print("{s}: warning: the harvest dropped some blank glyphs; they rasterize at runtime\n", .{code});
    switch (result.problem) {
        .none => {},
        .overflow => {
            try err.print("{s}: error: the glyphs need {d} pages of {d}, more than --max-pages {d}; narrow the styles in glyphs.zon or raise the limit\n", .{ code, r.pages, job.page_size, job.max_pages });
            return false;
        },
        .oversized => {
            try err.print("{s}: error: {d} glyphs are larger than a {d} page\n", .{ code, r.oversized, job.page_size });
            return false;
        },
        .too_many_faces => {
            try err.print("{s}: error: the styles use more than 65535 font faces\n", .{code});
            return false;
        },
        .bearing_range => {
            try err.print("{s}: error: a glyph's bearing is outside the format's 16-bit range\n", .{code});
            return false;
        },
        .too_large => {
            try err.print("{s}: error: the atlas is past the format's size limits (65535 pages, 65535-byte strings)\n", .{code});
            return false;
        },
    }
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(init.io, job.out_dir);
    const path = try std.fmt.allocPrint(a, "{s}/{s}.gkga", .{ job.out_dir, code });
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = result.bytes.? });
    return true;
}

/// Parse loc markup as the loc bridge does. Unknown names are kept as the parser's fallback (a superset is harmless).
/// Null when the markup is invalid.
fn parseMarkup(a: Allocator, markup: []const u8, names: rich.Names) !?rich.Attributed {
    const compare = ui.text_api.rich_compare;
    var issues: std.ArrayList(compare.Issue) = .empty;
    const checked = compare.checkMarkup(a, markup, names, .source, &issues) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return checked.parsed;
}

/// Fill a template's argument slots with `values`, as the runtime does with formatted arguments.
fn fill(a: Allocator, parsed: rich.Attributed, markup: []const u8, values: rich.Arguments) !?rich.Attributed {
    if (parsed.slots.len == 0) return parsed;
    var capacity = try rich.Capacity.markup(markup, @splat(null));
    capacity.text = parsed.text.len;
    for (parsed.slots) |slot| capacity.text += if (values[slot.index]) |value| value.len else 0;
    return rich.substitute(parsed, values, try capacity.alloc(a)) catch null;
}

const Harvest = struct {
    a: Allocator,
    engine: *shaped.Engine,
    lang: []const u8,
    identities: []const Identity,
    /// Per identity: uncovered codepoints and the first entry that uses each.
    uncovered: []std.AutoArrayHashMapUnmanaged(u32, []const u8),
    err: *Io.Writer,

    fn check(h: *Harvest, targets: []const usize, value: []const u8, entry: []const u8) !void {
        for (targets) |n| try h.coverage(n, value, entry);
    }

    fn layout(h: *Harvest, targets: []const usize, parsed: rich.Attributed) !void {
        if (parsed.text.len == 0) return;
        for (targets) |n| {
            try h.request(h.identities[n].style, parsed.text, if (parsed.attrs.runs.len != 0 or parsed.attrs.objects.len != 0) parsed.attrs else null);
        }
    }

    /// The placeholder set is speculative (not every font has a U+2212), so it is not coverage-checked.
    fn placeholders(h: *Harvest, targets: []const usize, value: []const u8) !void {
        for (targets) |n| try h.request(h.identities[n].style, value, null);
    }

    fn request(h: *Harvest, style: shaped.api.StyleId, value: []const u8, attrs: ?shaped.api.Attributes) !void {
        const result = h.engine.layout(&.{ .style = style, .text = value, .lang = h.lang, .max_width = null, .rich = attrs }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try h.err.print("{s}: warning: a string does not lay out ({s}); its glyphs rasterize at runtime\n", .{ h.lang, @errorName(e) });
                return;
            },
        };
        h.engine.release(result.id);
    }

    fn coverage(h: *Harvest, n: usize, value: []const u8, entry: []const u8) !void {
        const view = std.unicode.Utf8View.init(value) catch return;
        var it = view.iterator();
        next: while (it.nextCodepoint()) |cp| {
            if (needsNoGlyph(cp)) continue;
            for (h.identities[n].chain) |face| if (h.engine.fonts.faces.items[face].covers(cp)) continue :next;
            const got = try h.uncovered[n].getOrPut(h.a, cp);
            if (!got.found_existing) got.value_ptr.* = try h.a.dupe(u8, entry);
        }
    }
};

/// Characters that draw no glyph of their own: controls, the object replacement character, format characters.
fn needsNoGlyph(cp: u32) bool {
    return cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0xfffc or cp == 0xfeff or
        (cp >= 0x200b and cp <= 0x200f) or (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2060 and cp <= 0x206f) or
        (cp >= 0xe0000 and cp <= 0xe007f);
}
