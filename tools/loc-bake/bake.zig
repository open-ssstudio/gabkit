//! The localization baker: Lokate's GabKit-mode output in, one blob per locale, a generated Zig module and a
//! missing-cell report out. Pure over in-memory files so tests need no disk; `main.zig` does the I/O.
//!
//! Errors never abort at the first problem: every one is collected as a `Diag` naming the file, table, key,
//! locale and column, so one run lists all of them. Only out-of-memory is a Zig error.

const std = @import("std");
const loc = @import("gk_loc");
const api = @import("gk_ui_text_api");
const rich = api.rich;
const compare = api.rich_compare;
const csv = @import("csv.zig");
const pseudo = @import("pseudo.zig");
const gen = @import("gen.zig");
const plurals = @import("plurals.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Severity = enum { err, warn };

pub const Diag = struct {
    severity: Severity = .err,
    file: []const u8 = "",
    table: []const u8 = "",
    key: []const u8 = "",
    locale: []const u8 = "",
    /// One-based CSV column, 0 when the problem is not about a cell.
    column: u32 = 0,
    /// One-based line in `file`, 0 when unknown.
    line: u32 = 0,
    message: []const u8 = "",

    pub fn write(d: Diag, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(if (d.severity == .err) "error" else "warning");
        var sep: []const u8 = ": ";
        if (d.file.len != 0) {
            try w.print("{s}{s}", .{ sep, d.file });
            if (d.line != 0) try w.print(":{d}", .{d.line});
            sep = ", ";
        }
        if (d.table.len != 0) {
            try w.print("{s}table {s}", .{ sep, d.table });
            sep = ", ";
        }
        if (d.key.len != 0) {
            try w.print("{s}key {s}", .{ sep, d.key });
            sep = ", ";
        }
        if (d.locale.len != 0) {
            try w.print("{s}locale {s}", .{ sep, d.locale });
            sep = ", ";
        }
        if (d.column != 0) {
            try w.print("{s}column {d}", .{ sep, d.column });
            sep = ", ";
        }
        try w.print(": {s}\n", .{d.message});
    }
};

pub const MissingPolicy = enum { warn, err };

pub const Options = struct {
    fallback: loc.Fallback = .source_language,
    missing: MissingPolicy = .warn,
    pseudo: bool = false,
    /// Also bake a `length` locale: the source text padded by 35%, nothing else changed (editor language preview).
    length: bool = false,
};

pub const TableSource = struct {
    /// The table name: the CSV file stem.
    name: []const u8,
    csv: []const u8,
    links_json: ?[]const u8 = null,

    pub fn less(_: void, a: TableSource, b: TableSource) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

pub const Source = struct {
    languages_json: []const u8,
    styles_json: ?[]const u8 = null,
    dynamic_json: ?[]const u8 = null,
    tables: []const TableSource,
    /// Names of `<Table>.links.json` files whose table has no CSV.
    orphan_links: []const []const u8 = &.{},
};

pub const Locale = struct {
    code: []const u8,
    name: []const u8,
    pseudo: bool = false,
    length: bool = false,
    numbers: loc.numfmt.Symbols = .{},
    /// The CLDR plural rules of the language, or null when CLDR has none for the code (a plural key then needs a
    /// `"plural"` field in languages.json). `--pseudo` and `--length` take the source language's.
    rules: ?loc.plural.Rules = null,
};

pub const LocaleBlob = struct {
    locale: Locale,
    /// File name for the blob, `<code>.gkloc`.
    file: []const u8,
    bytes: []const u8,
};

pub const Result = struct {
    diags: []const Diag,
    errors: u32,
    warnings: u32,
    /// Empty when there are errors.
    blobs: []const LocaleBlob,
    zig_source: []const u8,
    /// Every missing cell, one per line, always produced.
    report: []const u8,
    missing_cells: u32,
};

const Ctx = struct {
    a: Allocator,
    diags: std.ArrayList(Diag) = .empty,
    errors: u32 = 0,
    warnings: u32 = 0,
    /// Some table has a plural key, so every language needs plural rules.
    plural_used: bool = false,

    fn add(c: *Ctx, severity: Severity, d: Diag, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        var full = d;
        full.severity = severity;
        full.message = try std.fmt.allocPrint(c.a, fmt, args);
        try c.diags.append(c.a, full);
        if (severity == .err) c.errors += 1 else c.warnings += 1;
    }

    fn err(c: *Ctx, d: Diag, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.add(.err, d, fmt, args);
    }
};

const Cell = struct {
    kind: enum { missing, empty, text },
    markup: []const u8 = "",
};

const Row = struct {
    key: []const u8,
    line: u32,
    /// One cell per locale. For a plural key these are the `other` form's.
    cells: []const Cell,
    plural: ?PluralRow = null,
};

/// The other forms of a plural key, by category (zero, one, two, few, many); null where the sheet has no such row.
const PluralRow = struct {
    count_arg: u8,
    forms: [loc.plural.category_count - 1]?[]const Cell = @splat(null),
};

const DataType = enum { int, float, bool, string };
const Param = struct { index: u8, source_token: []const u8, data_type: DataType, plural: bool = false };

const Table = struct {
    name: []const u8,
    rows: []const Row,
    /// Parallel to rows.
    dynamic: []const ?[]const Param,
    links: []const loc.Builder.LinkSpec,
};

pub fn bake(a: Allocator, source: Source, options: Options) Allocator.Error!Result {
    var ctx: Ctx = .{ .a = a };

    const languages = try parseLanguages(&ctx, source.languages_json, options);
    const styles = try parseStyles(&ctx, source.styles_json);
    const names: rich.Names = .{ .styles = styles };

    var chosen: std.ArrayList(TableSource) = .empty;
    if (languages) |langs| if (langs.tables) |listed| {
        // The list is the truth: other CSVs in the directory are not baked.
        for (listed) |name| {
            const found = for (source.tables) |ts| {
                if (std.mem.eql(u8, ts.name, name)) break ts;
            } else null;
            if (found) |ts| try chosen.append(a, ts) else try ctx.err(.{ .file = "languages.json", .table = name }, "table '{s}' is listed but {s}.csv is missing", .{ name, name });
        }
    } else try chosen.appendSlice(a, source.tables);
    if (languages == null) try chosen.appendSlice(a, source.tables);
    const sorted = chosen.items;
    std.mem.sort(TableSource, sorted, {}, TableSource.less);
    var dyn_input = try parseDynamic(&ctx, source.dynamic_json, sorted, if (languages) |l| l.locales[0].code else "");

    for (source.orphan_links) |name| {
        const table = name[0 .. name.len - ".links.json".len];
        const listed_elsewhere = if (languages) |langs| if (langs.tables) |listed| blk: {
            for (listed) |t| if (std.mem.eql(u8, t, table)) break :blk false;
            break :blk true;
        } else false else false;
        if (!listed_elsewhere) try ctx.err(.{ .file = name }, "{s} has no matching table CSV", .{name});
    }

    var tables: std.ArrayList(Table) = .empty;
    var missing: std.ArrayList(MissingCell) = .empty;
    if (languages) |langs| {
        for (sorted, 0..) |ts, i| {
            if (i > 0 and std.mem.eql(u8, sorted[i - 1].name, ts.name)) {
                try ctx.err(.{ .table = ts.name }, "two tables are named '{s}'", .{ts.name});
                continue;
            }
            if (try bakeTable(&ctx, ts, langs, names, &dyn_input, &missing)) |t| {
                try tables.append(a, t);
            } else try dyn_input.skip.put(a, ts.name, {});
        }
    }
    try dyn_input.finish(&ctx);
    if (ctx.plural_used) if (languages) |langs| for (langs.locales) |l| if (l.rules == null) {
        try ctx.err(.{ .file = "languages.json", .locale = l.code }, "CLDR has no plural rules for '{s}'; add \"plural\": \"<CLDR locale code>\" to its entry to use another language's", .{l.code});
    };

    const policy_severity: Severity = if (options.missing == .err) .err else .warn;
    if (languages) |langs| {
        for (langs.locales[1..], 1..) |l, li| {
            var n: u32 = 0;
            for (missing.items) |m| if (m.locale == li) {
                n += 1;
            };
            if (n != 0) try ctx.add(policy_severity, .{ .severity = policy_severity, .locale = l.code }, "{d} missing translation cell(s); see the missing-cell report", .{n});
        }
    }

    const report = try writeReport(a, languages, options, missing.items);
    var result: Result = .{
        .diags = ctx.diags.items,
        .errors = ctx.errors,
        .warnings = ctx.warnings,
        .blobs = &.{},
        .zig_source = "",
        .report = report,
        .missing_cells = @intCast(missing.items.len),
    };
    if (ctx.errors != 0 or languages == null) return result;
    const langs = languages.?;

    // Table specs per locale, from the validated cells.
    var blobs: std.ArrayList(LocaleBlob) = .empty;
    var all_locales: std.ArrayList(Locale) = .empty;
    try all_locales.appendSlice(a, langs.locales);
    // The preview locales show the source language's forms.
    const source_rules = langs.locales[0].rules;
    if (options.pseudo) try all_locales.append(a, .{ .code = pseudo.code, .name = pseudo.name, .pseudo = true, .numbers = pseudo.numbers, .rules = source_rules });
    if (options.length) try all_locales.append(a, .{ .code = pseudo.length_code, .name = pseudo.length_name, .length = true, .rules = source_rules });
    var schema_hash: u64 = 0;
    for (all_locales.items, 0..) |l, li| {
        const specs = try a.alloc(loc.Builder.TableSpec, tables.items.len);
        for (specs, tables.items) |*spec, t| {
            const entries = try a.alloc(loc.Builder.EntrySpec, t.rows.len);
            for (entries, t.rows) |*entry, row| entry.* = try entrySpec(a, row, langs, l, li, options, t.name);
            spec.* = .{ .name = t.name, .entries = entries };
        }
        // Links are the same in every locale.
        var links: std.ArrayList(loc.Builder.LinkSpec) = .empty;
        for (tables.items) |t| try links.appendSlice(a, t.links);
        const bytes = loc.Builder.build(a, .{
            .locale = l.code,
            .source_locale = langs.locales[0].code,
            .fallback_key = options.fallback == .key,
            .pseudo = l.pseudo,
            .numbers = l.numbers,
            .plural_rules = l.rules orelse .{},
            .tables = specs,
            .links = links.items,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadNumberSymbols => {
                try ctx.err(.{ .locale = l.code }, "the number symbols are not valid", .{});
                result.diags = ctx.diags.items;
                result.errors = ctx.errors;
                return result;
            },
            error.BadPlural => {
                try ctx.err(.{ .locale = l.code }, "the plural forms do not match the language's rules", .{});
                result.diags = ctx.diags.items;
                result.errors = ctx.errors;
                return result;
            },
            error.TooLarge, error.UnknownLinkTable => {
                try ctx.err(.{ .locale = l.code }, "the catalog is too large for the blob format", .{});
                result.diags = ctx.diags.items;
                result.errors = ctx.errors;
                return result;
            },
        };
        if (li == 0) schema_hash = loc.layout.schemaHash(specs);
        try blobs.append(a, .{ .locale = l, .file = try std.fmt.allocPrint(a, "{s}.gkloc", .{l.code}), .bytes = bytes });
    }
    result.blobs = blobs.items;

    const gen_tables = try a.alloc(gen.Table, tables.items.len);
    var first: u32 = 0;
    for (gen_tables, tables.items) |*g, t| {
        const keys = try a.alloc([]const u8, t.rows.len);
        const docs = try a.alloc([]const u8, t.rows.len);
        const dynamic = try a.alloc(?[]const gen.Param, t.rows.len);
        const plural = try a.alloc(?u8, t.rows.len);
        for (t.rows, 0..) |row, i| {
            keys[i] = row.key;
            plural[i] = if (row.plural) |p| p.count_arg else null;
            docs[i] = row.cells[0].markup;
            dynamic[i] = null;
            if (t.dynamic[i]) |params| {
                const out = try a.alloc(gen.Param, params.len);
                for (out, params) |*o, p| o.* = .{ .index = p.index, .source_token = p.source_token, .type = @tagName(p.data_type) };
                dynamic[i] = out;
            }
        }
        g.* = .{ .name = t.name, .first = first, .keys = keys, .docs = docs, .dynamic = dynamic, .plural = plural };
        first += @intCast(t.rows.len);
    }
    const gen_locales = try a.alloc(gen.Locale, all_locales.items.len);
    for (gen_locales, all_locales.items, blobs.items) |*g, l, b| g.* = .{ .code = l.code, .name = l.name, .file = b.file, .pseudo = l.pseudo or l.length };
    result.zig_source = try gen.generate(a, .{
        .schema_hash = schema_hash,
        .fallback_key = options.fallback == .key,
        .source = langs.locales[0].code,
        .locales = gen_locales,
        .tables = gen_tables,
    });
    return result;
}

/// One entry of one locale's blob, from the validated cells.
fn entrySpec(a: Allocator, row: Row, langs: Languages, l: Locale, li: usize, options: Options, table: []const u8) Allocator.Error!loc.Builder.EntrySpec {
    const src = row.cells[0];
    var entry: loc.Builder.EntrySpec = .{ .key = row.key, .markup = "", .source_arg_mask = loc.markup.argMask(src.markup) };
    if (row.plural) |p| for (p.forms, 0..) |maybe, c| {
        const form = maybe orelse continue;
        if (sourceHasForm(langs, c)) entry.source_arg_mask.? |= loc.markup.argMask(form[0].markup);
    };
    const preview = l.pseudo or l.length;
    if (preview) {
        entry.markup = try pseudo.transformMode(a, src.markup, if (l.pseudo) .pseudo else .length);
    } else switch (row.cells[li].kind) {
        .text => entry.markup = row.cells[li].markup,
        .empty => entry.markup = "",
        .missing => {
            entry.missing = true;
            entry.markup = switch (options.fallback) {
                .source_language => src.markup,
                .key => try keyMarkup(a, table, row.key),
            };
        },
    }
    const p = row.plural orelse return entry;

    // The forms the language has, `other` last. A form with no translation shows the language's own `other` when that
    // is translated, else the source language's form, else `other` of the source.
    const mask = (l.rules orelse loc.plural.Rules{}).mask();
    // `other` is flagged by its own cell: a missing `few` before it must not mark it.
    const other_missing = entry.missing;
    var forms: std.ArrayList(loc.Builder.FormSpec) = .empty;
    for (0..loc.plural.category_count) |c| {
        if (mask & (@as(u8, 1) << @intCast(c)) == 0) continue;
        const category: loc.Category = @enumFromInt(c);
        if (category == .other) {
            try forms.append(a, .{ .category = .other, .markup = entry.markup, .missing = other_missing });
            continue;
        }
        const cells = p.forms[c].?;
        const source_form = sourceHasForm(langs, c);
        if (preview) {
            try forms.append(a, .{ .category = category, .markup = try pseudo.transformMode(a, cells[0].markup, if (l.pseudo) .pseudo else .length) });
            continue;
        }
        switch (cells[li].kind) {
            .text => try forms.append(a, .{ .category = category, .markup = cells[li].markup }),
            .empty => try forms.append(a, .{ .category = category, .markup = "" }),
            .missing => {
                entry.missing = true;
                const markup = if (!(row.cells[li].kind == .missing)) entry.markup else switch (options.fallback) {
                    .source_language => if (source_form) cells[0].markup else src.markup,
                    .key => try keyMarkup(a, table, try std.fmt.allocPrint(a, "{s}#{s}", .{ row.key, @tagName(category) })),
                };
                try forms.append(a, .{ .category = category, .markup = markup, .missing = true });
            },
        }
    }
    entry.plural = .{ .count_arg = p.count_arg, .forms = forms.items };
    return entry;
}

/// Names the generated module defines at its top level; a table of that name would collide with them.
const generated_names = [_][]const u8{ "load", "fmt", "text_args", "locales", "Locale", "localeIndex", "schema_hash", "fallback", "source_locale", "entry_count" };

fn reservedName(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, "gk_")) return "starts with 'gk_', which is reserved for generated names";
    for (generated_names) |g| if (std.mem.eql(u8, name, g)) return "is a top-level name of the generated module";
    return null;
}

fn reservedKey(key: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, key, "gk_")) return "starts with 'gk_', which is reserved for generated names";
    return null;
}

fn keyMarkup(a: Allocator, table: []const u8, key: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '#');
    for ([_][]const u8{ table, ".", key }) |part| for (part) |c| {
        if (c == '<' or c == '{' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    };
    return out.items;
}

const MissingCell = struct { table: []const u8, key: []const u8, locale: u32 };

fn writeReport(a: Allocator, languages: ?Languages, options: Options, missing: []const MissingCell) Allocator.Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    const langs = languages orelse return w.toOwnedSlice();
    w.writer.print("# gabkit loc missing cells: {d}\n# source locale: {s}; fallback: {s}; policy: {s}\n# table\tkey\tlocale\n", .{
        missing.len,
        langs.locales[0].code,
        if (options.fallback == .key) "key" else "source-language",
        if (options.missing == .err) "error" else "warn",
    }) catch return error.OutOfMemory;
    for (missing) |m| w.writer.print("{s}\t{s}\t{s}\n", .{ m.table, m.key, langs.locales[m.locale].code }) catch return error.OutOfMemory;
    return w.toOwnedSlice();
}

// ---- languages.json ----------------------------------------------------------------------------------------

/// `tables`, when languages.json lists them, is the exact set to bake; otherwise every `<Table>.csv` is baked.
const Languages = struct { locales: []const Locale, tables: ?[]const []const u8 = null };

fn validCode(code: []const u8) bool {
    if (code.len == 0) return false;
    for (code) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

fn parseJson(ctx: *Ctx, file: []const u8, bytes: []const u8) Allocator.Error!?Value {
    return std.json.parseFromSliceLeaky(Value, ctx.a, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err(.{ .file = file }, "invalid JSON: {s}", .{@errorName(e)});
            return null;
        },
    };
}

fn parseLanguages(ctx: *Ctx, bytes: []const u8, options: Options) Allocator.Error!?Languages {
    const file = "languages.json";
    const root = (try parseJson(ctx, file, bytes)) orelse return null;
    if (root != .object) {
        try ctx.err(.{ .file = file }, "expected an object", .{});
        return null;
    }
    const version = root.object.get("version");
    if (version == null or version.? != .integer or version.?.integer != 1) {
        try ctx.err(.{ .file = file }, "unsupported or missing version (expected 1)", .{});
        return null;
    }
    const src = root.object.get("source");
    const list = root.object.get("locales");
    if (src == null or src.? != .string or list == null or list.? != .array or list.?.array.items.len == 0) {
        try ctx.err(.{ .file = file }, "expected \"source\" and a non-empty \"locales\" array", .{});
        return null;
    }
    var locales: std.ArrayList(Locale) = .empty;
    var ok = true;
    for (list.?.array.items, 0..) |item, i| {
        const code = if (item == .object) item.object.get("code") else null;
        const name = if (item == .object) item.object.get("name") else null;
        if (code == null or code.? != .string or name == null or name.? != .string) {
            try ctx.err(.{ .file = file }, "locale {d} needs string \"code\" and \"name\"", .{i + 1});
            ok = false;
            continue;
        }
        if (!validCode(code.?.string)) {
            try ctx.err(.{ .file = file }, "locale code '{s}' may only use letters, digits, '-' and '_'", .{code.?.string});
            ok = false;
            continue;
        }
        if (options.pseudo and std.mem.eql(u8, code.?.string, pseudo.code)) {
            try ctx.err(.{ .file = file }, "locale code '{s}' is reserved for --pseudo", .{pseudo.code});
            ok = false;
            continue;
        }
        if (options.length and std.mem.eql(u8, code.?.string, pseudo.length_code)) {
            try ctx.err(.{ .file = file }, "locale code '{s}' is reserved for --length", .{pseudo.length_code});
            ok = false;
            continue;
        }
        for (locales.items) |other| if (std.mem.eql(u8, other.code, code.?.string)) {
            try ctx.err(.{ .file = file }, "locale code '{s}' appears twice", .{other.code});
            ok = false;
        };
        const numbers = (try parseNumbers(ctx, code.?.string, item.object.get("number"))) orelse {
            ok = false;
            continue;
        };
        var rules = plurals.rulesFor(code.?.string);
        if (item.object.get("plural")) |chosen| {
            rules = if (chosen == .string) plurals.rulesFor(chosen.string) else null;
            if (rules == null) {
                try ctx.err(.{ .file = file, .locale = code.?.string }, "\"plural\" must be a CLDR locale code that has plural rules, such as \"ru\"", .{});
                ok = false;
                continue;
            }
        }
        try locales.append(ctx.a, .{ .code = code.?.string, .name = name.?.string, .numbers = numbers, .rules = rules });
    }
    if (!ok) return null;
    if (!std.mem.eql(u8, locales.items[0].code, src.?.string)) {
        try ctx.err(.{ .file = file }, "\"source\" is '{s}' but the first locale is '{s}'", .{ src.?.string, locales.items[0].code });
        return null;
    }
    var listed: ?[]const []const u8 = null;
    if (root.object.get("tables")) |t| {
        var names: std.ArrayList([]const u8) = .empty;
        if (t != .array) {
            try ctx.err(.{ .file = file }, "\"tables\" must be an array of table names", .{});
            return null;
        }
        for (t.array.items) |item| {
            if (item != .string or item.string.len == 0) {
                try ctx.err(.{ .file = file }, "\"tables\" must hold non-empty strings", .{});
                return null;
            }
            for (names.items) |other| if (std.mem.eql(u8, other, item.string)) {
                try ctx.err(.{ .file = file }, "table '{s}' is listed twice", .{item.string});
                return null;
            };
            try names.append(ctx.a, item.string);
        }
        listed = names.items;
    }
    return .{ .locales = locales.items, .tables = listed };
}

/// The optional `"number": { "decimal", "group", "percent" }` of a locale; missing fields keep the defaults.
fn parseNumbers(ctx: *Ctx, code: []const u8, value: ?Value) Allocator.Error!?loc.numfmt.Symbols {
    const v = value orelse return .{};
    const d: Diag = .{ .file = "languages.json", .locale = code };
    if (v != .object) {
        try ctx.err(d, "\"number\" must be an object with decimal, group and percent", .{});
        return null;
    }
    var out: loc.numfmt.Symbols = .{};
    var ok = true;
    for (v.object.keys(), v.object.values()) |field, item| {
        const target: *[]const u8 = if (std.mem.eql(u8, field, "decimal")) &out.decimal else if (std.mem.eql(u8, field, "group")) &out.group else if (std.mem.eql(u8, field, "percent")) &out.percent else {
            try ctx.err(d, "number: unknown field '{s}' (use decimal, group and percent)", .{field});
            ok = false;
            continue;
        };
        if (item != .string) {
            try ctx.err(d, "number.{s} must be a string", .{field});
            ok = false;
            continue;
        }
        target.* = item.string;
    }
    if (!ok) return null;
    if (out.problem()) |why| {
        try ctx.err(d, "number symbols: {s}", .{why});
        return null;
    }
    return out;
}

// ---- styles.json -------------------------------------------------------------------------------------------

fn parseStyles(ctx: *Ctx, bytes: ?[]const u8) Allocator.Error![]const rich.Named(api.StyleId) {
    const file = "styles.json";
    const text = bytes orelse return &.{};
    const root = (try parseJson(ctx, file, text)) orelse return &.{};
    const styles = if (root == .object) root.object.get("styles") else null;
    const version = if (root == .object) root.object.get("version") else null;
    if (version == null or version.? != .integer or version.?.integer != 1 or styles == null or styles.? != .object) {
        try ctx.err(.{ .file = file }, "expected {{ \"version\": 1, \"styles\": {{ ... }} }}", .{});
        return &.{};
    }
    var out: std.ArrayList(rich.Named(api.StyleId)) = .empty;
    for (styles.?.object.keys(), styles.?.object.values()) |name, def| {
        if (!rich.validName(name)) {
            try ctx.err(.{ .file = file }, "style name '{s}' is not a valid GKRT name", .{name});
            continue;
        }
        if (def != .object) {
            try ctx.err(.{ .file = file }, "style '{s}' must be an object", .{name});
            continue;
        }
        for (def.object.keys(), def.object.values()) |field, v| {
            const good = if (std.mem.eql(u8, field, "color"))
                v == .string and validHex(v.string)
            else if (std.mem.eql(u8, field, "bold") or std.mem.eql(u8, field, "italic"))
                v == .bool
            else if (std.mem.eql(u8, field, "size"))
                v == .string and validSize(v.string)
            else {
                try ctx.err(.{ .file = file }, "style '{s}': unknown field '{s}'", .{ name, field });
                continue;
            };
            if (!good) try ctx.err(.{ .file = file }, "style '{s}': bad value for '{s}'", .{ name, field });
        }
        try out.append(ctx.a, .{ .name = name, .value = @intCast(out.items.len) });
    }
    return out.items;
}

/// `#RRGGBB` or `#RRGGBBAA`.
fn validHex(s: []const u8) bool {
    if ((s.len != 7 and s.len != 9) or s[0] != '#') return false;
    for (s[1..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// A positive number followed by `%` or `em`, as in `90%` or `1.5em`.
fn validSize(s: []const u8) bool {
    const unit: usize = if (std.mem.endsWith(u8, s, "%")) 1 else if (std.mem.endsWith(u8, s, "em")) 2 else return false;
    const number = s[0 .. s.len - unit];
    if (number.len == 0) return false;
    var dots: u32 = 0;
    var digits: u32 = 0;
    for (number) |c| {
        if (c == '.') dots += 1 else if (std.ascii.isDigit(c)) digits += 1 else return false;
    }
    return dots <= 1 and digits != 0 and (std.fmt.parseFloat(f32, number) catch return false) > 0;
}

// ---- dynamic.json ------------------------------------------------------------------------------------------

const DynEntry = struct { table: []const u8, key: []const u8, params: []const Param, used: bool = false };

const Dynamic = struct {
    entries: std.StringHashMapUnmanaged(*DynEntry) = .empty,
    /// Tables that failed to bake: their entries are not reported as unmatched.
    skip: std.StringHashMapUnmanaged(void) = .empty,

    fn find(d: *Dynamic, a: Allocator, table: []const u8, key: []const u8) Allocator.Error!?*DynEntry {
        const id = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ table, key });
        return d.entries.get(id);
    }

    fn finish(d: *Dynamic, ctx: *Ctx) Allocator.Error!void {
        var it = d.entries.valueIterator();
        var unused: std.ArrayList(*DynEntry) = .empty;
        while (it.next()) |e| if (!e.*.used and !d.skip.contains(e.*.table)) try unused.append(ctx.a, e.*);
        std.mem.sort(*DynEntry, unused.items, {}, struct {
            fn less(_: void, x: *DynEntry, y: *DynEntry) bool {
                if (!std.mem.eql(u8, x.table, y.table)) return std.mem.lessThan(u8, x.table, y.table);
                return std.mem.lessThan(u8, x.key, y.key);
            }
        }.less);
        for (unused.items) |e| try ctx.err(.{ .file = "dynamic.json", .table = e.table, .key = e.key }, "dynamic entry has no matching row in the table", .{});
    }
};

fn parseDynamic(ctx: *Ctx, bytes: ?[]const u8, tables: []const TableSource, source_code: []const u8) Allocator.Error!Dynamic {
    const file = "dynamic.json";
    var out: Dynamic = .{};
    const text = bytes orelse return out;
    const root = (try parseJson(ctx, file, text)) orelse return out;
    const list = if (root == .object) root.object.get("tables") else null;
    const version = if (root == .object) root.object.get("schemaVersion") else null;
    if (root == .object and source_code.len != 0) {
        // The language the templates are written in: `sourceCode` ("en"), or `sourceLanguage` as either "en" or "English(en)".
        const code: ?[]const u8 = if (root.object.get("sourceCode")) |c| (if (c == .string) c.string else "") else if (root.object.get("sourceLanguage")) |l|
            (if (l == .string) languageCode(l.string) else "")
        else
            null;
        if (code) |c| if (!std.mem.eql(u8, c, source_code)) {
            try ctx.err(.{ .file = file }, "templates are in language '{s}' but languages.json says the source is '{s}'", .{ c, source_code });
        };
    }
    if (version == null or version.? != .integer or version.?.integer != 1 or list == null or list.? != .array) {
        try ctx.err(.{ .file = file }, "expected schemaVersion 1 and a \"tables\" array", .{});
        return out;
    }
    for (list.?.array.items) |t| {
        const output = if (t == .object) t.object.get("output") else null;
        const entries = if (t == .object) t.object.get("entries") else null;
        if (output == null or output.? != .string or entries == null or entries.? != .array) {
            try ctx.err(.{ .file = file }, "a table needs a string \"output\" and an \"entries\" array", .{});
            continue;
        }
        const table = tableOfOutput(output.?.string, tables) orelse {
            try ctx.err(.{ .file = file }, "output '{s}' matches no table CSV", .{output.?.string});
            continue;
        };
        for (entries.?.array.items) |e| try parseDynamicEntry(ctx, &out, table, e);
    }
    return out;
}

/// `en` or `English(en)` to `en`.
fn languageCode(text: []const u8) []const u8 {
    const open = std.mem.lastIndexOfScalar(u8, text, '(') orelse return text;
    const close = std.mem.indexOfScalarPos(u8, text, open, ')') orelse return text;
    return text[open + 1 .. close];
}

fn tableOfOutput(output: []const u8, tables: []const TableSource) ?[]const u8 {
    const base = std.fs.path.basename(output);
    const stem = if (std.mem.endsWith(u8, base, ".csv")) base[0 .. base.len - 4] else base;
    for (tables) |t| if (std.mem.eql(u8, t.name, stem)) return t.name;
    const suffix = "Localize";
    if (std.mem.endsWith(u8, stem, suffix)) {
        const short = stem[0 .. stem.len - suffix.len];
        for (tables) |t| if (std.mem.eql(u8, t.name, short)) return t.name;
    }
    return null;
}

fn parseDynamicEntry(ctx: *Ctx, out: *Dynamic, table: []const u8, e: Value) Allocator.Error!void {
    const file = "dynamic.json";
    const key = if (e == .object) e.object.get("key") else null;
    const params = if (e == .object) e.object.get("params") else null;
    if (key == null or key.? != .string or params == null or params.? != .array) {
        try ctx.err(.{ .file = file, .table = table }, "an entry needs a string \"key\" and a \"params\" array", .{});
        return;
    }
    const diag: Diag = .{ .file = file, .table = table, .key = key.?.string };
    var list: std.ArrayList(Param) = .empty;
    var ok = true;
    for (params.?.array.items) |p| {
        const index = if (p == .object) p.object.get("index") else null;
        const token = if (p == .object) p.object.get("sourceToken") else null;
        const ty = if (p == .object) p.object.get("dataType") else null;
        if (index == null or index.? != .integer or index.?.integer < 0 or index.?.integer > 9 or ty == null or ty.? != .string) {
            try ctx.err(diag, "a param needs \"index\" 0-9 and a string \"dataType\"", .{});
            ok = false;
            continue;
        }
        const data_type = std.meta.stringToEnum(DataType, ty.?.string) orelse {
            try ctx.err(diag, "param {d}: dataType '{s}' has no Zig type (use int, float, bool or string)", .{ index.?.integer, ty.?.string });
            ok = false;
            continue;
        };
        const selects = p.object.get("plural");
        if (selects != null and selects.? != .bool) {
            try ctx.err(diag, "param {d}: \"plural\" must be true or false", .{index.?.integer});
            ok = false;
            continue;
        }
        try list.append(ctx.a, .{
            .index = @intCast(index.?.integer),
            .source_token = if (token != null and token.? == .string) token.?.string else "",
            .data_type = data_type,
            .plural = selects != null and selects.?.bool,
        });
    }
    if (!ok) return;
    var selecting: usize = 0;
    for (list.items) |p| selecting += @intFromBool(p.plural);
    if (selecting > 1) {
        try ctx.err(diag, "only one param can have \"plural\": true (the count that picks the form)", .{});
        return;
    }
    std.mem.sort(Param, list.items, {}, struct {
        fn less(_: void, x: Param, y: Param) bool {
            return x.index < y.index;
        }
    }.less);
    for (list.items, 0..) |p, i| if (p.index != i) {
        try ctx.err(diag, "param indices must be 0..{d} with no gap or repeat", .{list.items.len - 1});
        return;
    };
    const entry = try ctx.a.create(DynEntry);
    entry.* = .{ .table = table, .key = key.?.string, .params = list.items };
    const id = try std.fmt.allocPrint(ctx.a, "{s}\x00{s}", .{ table, key.?.string });
    const slot = try out.entries.getOrPut(ctx.a, id);
    if (slot.found_existing) {
        try ctx.err(diag, "duplicate dynamic entry", .{});
        return;
    }
    slot.value_ptr.* = entry;
}

// ---- tables ------------------------------------------------------------------------------------------------

fn validKey(key: []const u8) bool {
    if (key.len == 0 or !std.unicode.utf8ValidateSlice(key)) return false;
    for (key) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn bakeTable(ctx: *Ctx, ts: TableSource, langs: Languages, names: rich.Names, dyn: *Dynamic, missing: *std.ArrayList(MissingCell)) Allocator.Error!?Table {
    const a = ctx.a;
    const file = try std.fmt.allocPrint(a, "{s}.csv", .{ts.name});
    const base: Diag = .{ .file = file, .table = ts.name };
    if (ts.name.len == 0 or std.mem.indexOfScalar(u8, ts.name, '.') != null or !validKey(ts.name)) {
        try ctx.err(base, "table names must be non-empty and contain no '.'", .{});
        return null;
    }
    if (reservedName(ts.name)) |why| {
        try ctx.err(base, "the table name '{s}' {s}", .{ ts.name, why });
        return null;
    }
    var failure: csv.Failure = .{};
    const rows = csv.parse(a, ts.csv, &failure) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var d = base;
            d.line = failure.line;
            try ctx.err(d, "malformed CSV: {s}", .{if (e == error.UnterminatedQuote) "a quoted cell is never closed" else "a quote inside an unquoted cell"});
            return null;
        },
    };
    if (rows.len == 0) {
        try ctx.err(base, "the file is empty (expected a header row)", .{});
        return null;
    }
    const header = rows[0];
    var header_ok = header.cells.len == langs.locales.len + 1 and std.mem.eql(u8, header.cells[0], "Key");
    if (header_ok) for (langs.locales, header.cells[1..]) |l, h| {
        if (!std.mem.eql(u8, l.code, h)) header_ok = false;
    };
    if (!header_ok) {
        var d = base;
        d.line = header.line;
        try ctx.err(d, "the header must be Key followed by the languages.json codes in order ({s}", .{try joinCodes(a, langs)});
        return null;
    }

    var out: std.ArrayList(Row) = .empty;
    var dynamic: std.ArrayList(?[]const Param) = .empty;
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    const before = ctx.errors;

    // Plural keys are several rows, `<key>#one`, `<key>#other` and so on. Gather them first so that the order of the
    // rows does not matter: the key takes the place of its `other` row.
    var groups: std.StringHashMapUnmanaged(*PluralGroup) = .empty;
    for (rows[1..]) |row| {
        const split = splitPluralKey(row.cells[0]) orelse continue;
        const slot = try groups.getOrPut(a, split.base);
        if (!slot.found_existing) {
            slot.value_ptr.* = try a.create(PluralGroup);
            slot.value_ptr.*.* = .{};
        }
        const g = slot.value_ptr.*;
        const index = @intFromEnum(split.category);
        if (g.rows[index]) |first| {
            var d = base;
            d.line = row.line;
            d.key = row.cells[0];
            try ctx.err(d, "duplicate key (first on line {d})", .{first.line});
        } else g.rows[index] = row;
    }

    for (rows[1..]) |row| {
        var d = base;
        d.line = row.line;
        var key = row.cells[0];
        var group: ?*PluralGroup = null;
        if (splitPluralKey(key)) |split| {
            const g = groups.get(split.base).?;
            if (split.category != .other) {
                if (g.rows[@intFromEnum(loc.Category.other)] == null and !g.reported) {
                    g.reported = true;
                    d.key = key;
                    try ctx.err(d, "the plural key '{s}' has no '{s}#other' row (every language has an `other` form)", .{ split.base, split.base });
                }
                continue;
            }
            key = split.base;
            group = g;
            ctx.plural_used = true;
        }
        d.key = key;
        if (!validKey(key)) {
            d.key = "";
            try ctx.err(d, "empty or invalid key (no control characters)", .{});
            continue;
        }
        if (reservedKey(key)) |why| {
            try ctx.err(d, "the key '{s}' {s}", .{ key, why });
            continue;
        }
        if (row.cells.len != header.cells.len) {
            try ctx.err(d, "the row has {d} cells, the header has {d}", .{ row.cells.len, header.cells.len });
            continue;
        }
        const slot = try seen.getOrPut(a, key);
        if (slot.found_existing) {
            try ctx.err(d, "duplicate key (first on line {d})", .{slot.value_ptr.*});
            continue;
        }
        slot.value_ptr.* = row.line;

        const cells = try parseCells(a, row.cells[1..]);

        // The source cell first: every locale falls back to it, so it must exist and parse.
        var source_ok = true;
        d.locale = langs.locales[0].code;
        d.column = 2;
        switch (cells[0].kind) {
            .missing => {
                try ctx.err(d, "the source-language cell is empty (write \\e for an intentionally empty string)", .{});
                source_ok = false;
            },
            .empty => {},
            .text => source_ok = try checkCell(ctx, d, cells[0].markup, null, names, null),
        }
        for (cells[1..], 1..) |cell, li| {
            d.locale = langs.locales[li].code;
            d.column = @intCast(li + 2);
            switch (cell.kind) {
                .missing => try missing.append(a, .{ .table = ts.name, .key = key, .locale = @intCast(li) }),
                .empty => if (source_ok and cells[0].kind == .text) {
                    try ctx.err(d, "the translation is \\e (an intentionally empty string) but the source is not; leave the cell empty to mark it missing", .{});
                },
                .text => {
                    const src_markup: ?[]const u8 = if (source_ok and cells[0].kind == .text) cells[0].markup else null;
                    _ = try checkCell(ctx, d, cell.markup, src_markup, names, null);
                },
            }
        }
        // An empty source string cannot take arguments or tags that a translation then adds.
        if (source_ok and cells[0].kind == .empty) for (cells[1..], 1..) |cell, li| {
            if (cell.kind == .text) {
                d.locale = langs.locales[li].code;
                d.column = @intCast(li + 2);
                try ctx.err(d, "the source string is empty but the translation is not", .{});
            }
        };

        var params: ?[]const Param = null;
        const found = try dyn.find(a, ts.name, key);
        var count_arg: u8 = 0;
        if (found) |entry| {
            entry.used = true;
            params = entry.params;
            for (entry.params) |p| if (p.plural) {
                count_arg = p.index;
            };
        }
        var plural_row: ?PluralRow = null;
        if (group) |g| {
            if (found) |entry| try checkCountParam(ctx, d, entry, count_arg);
            plural_row = try bakeForms(ctx, d, g, count_arg, langs, names, missing, cells, source_ok, header.cells.len);
        } else if (found) |entry| for (entry.params) |p| if (p.plural) {
            var diag = d;
            diag.locale = "";
            diag.column = 0;
            try ctx.err(diag, "param {d} is marked \"plural\" but the key has no plural rows ('{s}#other' and so on)", .{ p.index, key });
        };
        if (found) |entry| if (source_ok) {
            var texts: std.ArrayList([]const u8) = .empty;
            try texts.append(a, cells[0].markup);
            if (plural_row) |p| for (p.forms, 0..) |maybe, c| {
                const form = maybe orelse continue;
                if (sourceHasForm(langs, c) and form[0].kind == .text) try texts.append(a, form[0].markup);
            };
            try checkDynamic(ctx, d, entry, texts.items, langs.locales[0].code);
        };
        try out.append(a, .{ .key = key, .line = row.line, .cells = cells, .plural = plural_row });
        try dynamic.append(a, params);
    }
    if (ctx.errors != before) return null;

    var links: std.ArrayList(loc.Builder.LinkSpec) = .empty;
    if (ts.links_json) |text| try parseLinks(ctx, ts.name, text, &links);
    return .{ .name = ts.name, .rows = out.items, .dynamic = dynamic.items, .links = links.items };
}

fn parseCells(a: Allocator, raw_cells: []const []const u8) Allocator.Error![]Cell {
    const cells = try a.alloc(Cell, raw_cells.len);
    for (cells, raw_cells) |*cell, raw| {
        cell.* = if (raw.len == 0)
            .{ .kind = .missing }
        else if (std.mem.eql(u8, raw, "\\e"))
            .{ .kind = .empty }
        else
            .{ .kind = .text, .markup = raw };
    }
    return cells;
}

// ---- plural keys -------------------------------------------------------------------------------------------

/// The rows of one plural key by category; `reported` is set once its missing `other` row has been reported.
const PluralGroup = struct {
    rows: [loc.plural.category_count]?csv.Row = @splat(null),
    reported: bool = false,
};

const SplitKey = struct { base: []const u8, category: loc.Category };

/// `items#few` is the `few` form of the key `items`. Any other key, `#` included, is a plain key.
fn splitPluralKey(key: []const u8) ?SplitKey {
    const hash = std.mem.lastIndexOfScalar(u8, key, '#') orelse return null;
    const category = std.meta.stringToEnum(loc.Category, key[hash + 1 ..]) orelse return null;
    return .{ .base = key[0..hash], .category = category };
}

/// Whether the source language has the form of category index `c` (0..4, `other` excluded).
fn sourceHasForm(langs: Languages, c: usize) bool {
    const rules = langs.locales[0].rules orelse return false;
    return rules.mask() & (@as(u8, 1) << @intCast(c)) != 0;
}

/// The count param must be a number.
fn checkCountParam(ctx: *Ctx, d: Diag, entry: *DynEntry, count_arg: u8) Allocator.Error!void {
    var diag = d;
    diag.file = "dynamic.json";
    diag.line = 0;
    diag.locale = "";
    diag.column = 0;
    const param = for (entry.params) |p| {
        if (p.index == count_arg) break p;
    } else {
        try ctx.err(diag, "the plural count is param {d}, which is not declared (mark the count param with \"plural\": true)", .{count_arg});
        return;
    };
    if (param.data_type == .bool or param.data_type == .string) {
        try ctx.err(diag, "the plural count is param {d}, which must be an int or a float, not a {s}", .{ count_arg, @tagName(param.data_type) });
    }
}

/// Checks the forms of one plural key against what each language needs and returns the cells of every form row.
/// A language reads the rows of its own categories: a `few` row is used by Russian and ignored by English.
fn bakeForms(ctx: *Ctx, base: Diag, g: *PluralGroup, count_arg: u8, langs: Languages, names: rich.Names, missing: *std.ArrayList(MissingCell), other: []const Cell, source_ok: bool, width: usize) Allocator.Error!PluralRow {
    const a = ctx.a;
    var out: PluralRow = .{ .count_arg = count_arg };
    const other_row = g.rows[@intFromEnum(loc.Category.other)].?;
    const key = base.key;
    const src_other: ?[]const u8 = if (source_ok and other[0].kind == .text) other[0].markup else null;
    for (0..loc.plural.category_count - 1) |c| {
        const bit = @as(u8, 1) << @intCast(c);
        const name = @tagName(@as(loc.Category, @enumFromInt(c)));
        const form_row = g.rows[c] orelse {
            for (langs.locales) |l| {
                const rules = l.rules orelse continue;
                if (rules.mask() & bit == 0) continue;
                var d = base;
                d.line = other_row.line;
                d.locale = "";
                d.column = 0;
                try ctx.err(d, "the plural key '{s}' needs a row '{s}#{s}': {s} has that form", .{ key, key, name, l.code });
                break;
            }
            continue;
        };
        var d = base;
        d.line = form_row.line;
        d.key = form_row.cells[0];
        if (form_row.cells.len != width) {
            try ctx.err(d, "the row has {d} cells, the header has {d}", .{ form_row.cells.len, width });
            continue;
        }
        const cells = try parseCells(a, form_row.cells[1..]);
        out.forms[c] = cells;
        for (langs.locales, cells, 0..) |l, cell, li| {
            if ((l.rules orelse continue).mask() & bit == 0) continue;
            d.locale = l.code;
            d.column = @intCast(li + 2);
            switch (cell.kind) {
                .missing => if (li == 0) {
                    try ctx.err(d, "the source-language cell is empty (write \\e for an intentionally empty string)", .{});
                } else try missing.append(a, .{ .table = base.table, .key = try std.fmt.allocPrint(a, "{s}#{s}", .{ key, name }), .locale = @intCast(li) }),
                .empty => if (li != 0 and src_other != null) {
                    try ctx.err(d, "the translation is \\e (an intentionally empty string) but the source is not; leave the cell empty to mark it missing", .{});
                },
                .text => _ = try checkCell(ctx, d, cell.markup, src_other, names, count_arg),
            }
        }
    }
    return out;
}

fn joinCodes(a: Allocator, langs: Languages) Allocator.Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (langs.locales, 0..) |l, i| w.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", l.code }) catch return error.OutOfMemory;
    w.writer.writeAll(")") catch return error.OutOfMemory;
    return w.toOwnedSlice();
}

/// `source_markups` is the source text, and for a plural key every source form: the params are the union of their arguments.
fn checkDynamic(ctx: *Ctx, d: Diag, entry: *DynEntry, source_markups: []const []const u8, source_locale: []const u8) Allocator.Error!void {
    var diag = d;
    diag.file = "dynamic.json";
    diag.line = 0;
    diag.locale = source_locale;
    diag.column = 2;
    var expect: u16 = 0;
    for (entry.params) |p| expect |= @as(u16, 1) << @intCast(p.index);
    var have: u16 = 0;
    for (source_markups) |markup| {
        try checkSpecifiers(ctx, diag, entry, markup);
        have |= loc.markup.argMask(markup);
    }
    if (have == expect) return;
    const missing_bits = expect & ~have;
    const extra_bits = have & ~expect;
    if (missing_bits != 0) try ctx.err(diag, "params {s} are declared but the source text has no matching {{n}}", .{try bitList(ctx.a, missing_bits)});
    if (extra_bits != 0) try ctx.err(diag, "the source text uses {{n}} for {s}, which dynamic.json does not declare", .{try bitList(ctx.a, extra_bits)});
}

/// A number specifier needs an int or float param, and `D` and `O` an int. Every translation has the source's
/// specifiers (the pair check), so the source text is enough.
fn checkSpecifiers(ctx: *Ctx, diag: Diag, entry: *DynEntry, markup: []const u8) Allocator.Error!void {
    var scan: loc.markup.Scanner = .{ .markup = markup };
    var reported: u16 = 0;
    while (scan.next()) |piece| switch (piece) {
        .text => {},
        .arg => |arg| {
            if (arg.spec.len == 0 or reported & (@as(u16, 1) << @intCast(arg.index)) != 0) continue;
            const param = for (entry.params) |p| {
                if (p.index == arg.index) break p;
            } else continue;
            const spec = loc.numfmt.Spec.parse(arg.spec) orelse continue;
            const why: ?[]const u8 = switch (param.data_type) {
                .int => null,
                .float => if (spec.integerOnly()) "needs an int param, but dynamic.json declares a float" else null,
                .bool => "needs an int or float param, but dynamic.json declares a bool",
                .string => "needs an int or float param, but dynamic.json declares a string",
            };
            if (why) |w| {
                reported |= @as(u16, 1) << @intCast(arg.index);
                try ctx.err(diag, "{{{d}:{s}}} {s}", .{ arg.index, arg.spec, w });
            }
        },
    };
}

fn bitList(a: Allocator, bits: u16) Allocator.Error![]u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    var first = true;
    for (0..10) |i| if (bits & (@as(u16, 1) << @intCast(i)) != 0) {
        w.writer.print("{s}{{{d}}}", .{ if (first) "" else ", ", i }) catch return error.OutOfMemory;
        first = false;
    };
    return w.toOwnedSlice();
}

fn tagAt(markup: []const u8, offset: usize) []const u8 {
    if (offset >= markup.len or markup[offset] != '<') return "";
    const end = std.mem.indexOfScalarPos(u8, markup, offset, '>') orelse return markup[offset..];
    return markup[offset .. end + 1];
}

fn reasonText(reason: rich.Reason) []const u8 {
    return switch (reason) {
        .invalid_utf8 => "invalid UTF-8",
        .bad_escape => "bad escape (only \\<, \\{ and \\\\ are allowed)",
        .bad_argument => "bad argument (arguments are {0} to {9}; write \\{ for a literal brace)",
        .bad_specifier => "bad number specifier (use F0-F6, P, P0-P6, N, N0-N6, D1-D9 or O<k>, for example {0:P1})",
        .conflicting_specifier => "an argument is used with two different specifiers",
        .unterminated_tag => "unterminated tag (no closing >; write \\< for a literal angle bracket)",
        .unknown_tag => "unknown tag (allowed: b, i, style, color, size, icon, link, fx, nobr)",
        .bad_tag => "malformed tag",
        .bad_value => "bad tag value",
        .mismatched_close => "closing tag does not match the open tag",
        .unclosed_tag => "unclosed tag",
        .unknown_style => "unknown style (not defined in styles.json)",
        .unknown_color => "unknown palette color",
        .unknown_icon => "unknown icon",
        .unknown_fx => "unknown effect",
    };
}

/// Validate a cell. Without `source` it is the source-language cell itself. Returns false when it has errors.
/// `exempt_arg` is a plural form's count argument, which a form may leave out or add: "One apple" has no `{0}`.
fn checkCell(ctx: *Ctx, d: Diag, markup: []const u8, source: ?[]const u8, names: rich.Names, exempt_arg: ?u8) Allocator.Error!bool {
    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var issues: std.ArrayList(compare.Issue) = .empty;
    if (source) |src| {
        const pair = compare.checkPair(arena, src, markup, names) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return reportInternal(ctx, d, e),
        };
        try issues.appendSlice(arena, pair.issues);
    } else {
        const checked = compare.checkMarkup(arena, markup, names, .source, &issues) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return reportInternal(ctx, d, e),
        };
        _ = checked;
        compare.sortIssues(issues.items);
    }
    var ok = true;
    for (issues.items) |issue| {
        // Names the baker cannot know (palette, icon and effect catalogs) are checked when the UI is built.
        const offset = issue.offset;
        const in_markup = if (issue.side == .translation or source == null) markup else source.?;
        switch (issue.problem) {
            .markup => |reason| {
                if (issue.side == .source and source != null) continue; // reported with the source cell
                switch (reason) {
                    .unknown_color, .unknown_icon, .unknown_fx => continue,
                    .unknown_style => {
                        const tag = tagAt(in_markup, offset);
                        try ctx.err(d, "unknown style in {s} at byte {d}: not defined in styles.json", .{ tag, offset });
                    },
                    else => try ctx.err(d, "{s} at byte {d}{s}{s}", .{
                        reasonText(reason),
                        offset,
                        if (tagAt(in_markup, offset).len != 0) " in " else "",
                        tagAt(in_markup, offset),
                    }),
                }
                ok = false;
            },
            .missing_token => |token| {
                if (isCountArg(token, exempt_arg)) continue;
                try ctx.err(d, "the translation is missing {s} '{s}' that the source has", .{ tokenKind(token.kind), try tokenName(arena, token) });
                ok = false;
            },
            .extra_token => |token| {
                if (isCountArg(token, exempt_arg)) continue;
                try ctx.err(d, "the translation has {s} '{s}' at byte {d} that the source does not have", .{ tokenKind(token.kind), try tokenName(arena, token), offset });
                ok = false;
            },
            else => {},
        }
    }
    return ok;
}

fn isCountArg(token: rich.Token, exempt_arg: ?u8) bool {
    return exempt_arg != null and token.kind == .argument and token.name[0] == '0' + exempt_arg.?;
}

fn reportInternal(ctx: *Ctx, d: Diag, e: anyerror) Allocator.Error!bool {
    try ctx.err(d, "cannot check the string: {s}", .{@errorName(e)});
    return false;
}

fn tokenKind(kind: anytype) []const u8 {
    return switch (kind) {
        .icon => "icon",
        .link => "link",
        .argument => "argument",
    };
}

/// An argument shows as it is written, `{0:P}`: a specifier that differs from the source's reads as a missing and an extra one.
fn tokenName(arena: Allocator, token: rich.Token) Allocator.Error![]const u8 {
    return if (token.kind == .argument) try std.fmt.allocPrint(arena, "{{{s}}}", .{token.name}) else token.name;
}

fn parseLinks(ctx: *Ctx, table: []const u8, text: []const u8, out: *std.ArrayList(loc.Builder.LinkSpec)) Allocator.Error!void {
    const file = try std.fmt.allocPrint(ctx.a, "{s}.links.json", .{table});
    const d: Diag = .{ .file = file, .table = table };
    const root = (try parseJson(ctx, file, text)) orelse return;
    const version = if (root == .object) root.object.get("version") else null;
    const entries = if (root == .object) root.object.get("entries") else null;
    if (version == null or version.? != .integer or version.?.integer != 1 or entries == null or entries.? != .array) {
        try ctx.err(d, "expected {{ \"version\": 1, \"entries\": [...] }}", .{});
        return;
    }
    for (entries.?.array.items, 0..) |item, i| {
        const src = if (item == .object) item.object.get("source") else null;
        const targets = if (item == .object) item.object.get("targets") else null;
        const src_type = if (src != null) try jsonId(ctx.a, if (src.? == .object) src.?.object.get("type") else null) else null;
        const src_id = if (src != null) try jsonId(ctx.a, if (src.? == .object) src.?.object.get("id") else null) else null;
        if (src_type == null or src_id == null or targets == null or targets.? != .array) {
            try ctx.err(d, "entry {d} needs source.type, source.id and a targets array", .{i + 1});
            continue;
        }
        var list: std.ArrayList(loc.Builder.LinkSpec.Target) = .empty;
        var ok = true;
        for (targets.?.array.items) |t| {
            const ty = if (t == .object) try jsonId(ctx.a, t.object.get("type")) else null;
            const id = if (t == .object) try jsonId(ctx.a, t.object.get("id")) else null;
            if (ty == null or id == null) {
                try ctx.err(d, "entry {d}: a target needs type and id", .{i + 1});
                ok = false;
                continue;
            }
            try list.append(ctx.a, .{ .type = ty.?, .id = id.? });
        }
        if (ok) for (out.items) |prev| {
            if (std.mem.eql(u8, prev.table, table) and std.mem.eql(u8, prev.source_type, src_type.?) and std.mem.eql(u8, prev.source_id, src_id.?)) {
                try ctx.err(d, "entry {d}: the link source {s}/{s} is listed twice", .{ i + 1, src_type.?, src_id.? });
                ok = false;
                break;
            }
        };
        if (ok) try out.append(ctx.a, .{ .table = table, .source_type = src_type.?, .source_id = src_id.?, .targets = list.items });
    }
}

/// A link type or id: a non-empty string, or an integer written in decimal.
fn jsonId(a: Allocator, v: ?Value) Allocator.Error!?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| if (s.len == 0) null else s,
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .number_string => |s| s,
        else => null,
    };
}
