const std = @import("std");
const text = @import("gk_ui_text");
const rich = text.rich;
const validate = text.rich_validate;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Table = std.StringArrayHashMapUnmanaged([]const u8);

const Catalog = struct {
    font_root: []const u8 = "",
    base_style: []const u8 = "body",
    source_lang: []const u8 = "",
    translation_lang: []const u8 = "",
    styles: []const text.Style = &.{},
    palette: []const rich.Named(text.api.Tint) = &.{},
    icons: []const rich.Named(text.api.Icon) = &.{},
    fx: []const rich.Named(u16) = &.{},
};

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-rich-check", run);
}

fn run(init: std.process.Init, args: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 2 or args.len > 3) {
        try err.writeAll("Usage: ui-rich-check SOURCE.{zon,json} TRANSLATION.{zon,json} [NAMES.{zon,json}]\n");
        return 2;
    }
    const a = init.arena.allocator();
    const source = try readTable(a, init.io, args[0]);
    const translation = try readTable(a, init.io, args[1]);
    const catalog = if (args.len == 3) try readCatalog(a, init.io, args[2], err) else Catalog{};
    var engine = try text.Engine.init(init.gpa, init.io, .{ .font_root = catalog.font_root });
    defer engine.deinit();
    try engine.loadCatalog(text.bundled_catalog);
    var styles: std.ArrayList(rich.Named(text.api.StyleId)) = .empty;
    try styles.ensureTotalCapacity(a, engine.fonts.styles.items.len + catalog.styles.len);
    for (engine.fonts.styles.items, 0..) |style, i|
        styles.appendAssumeCapacity(.{ .name = style.style.name, .value = @intCast(i) });
    for (catalog.styles) |style|
        styles.appendAssumeCapacity(.{ .name = style.name, .value = try engine.addStyle(style) });
    const base = try engine.apiEngine().style(catalog.base_style);
    const names: rich.Names = .{ .styles = styles.items, .palette = catalog.palette, .icons = catalog.icons, .fx = catalog.fx };

    var errors: usize = 0;
    var warnings: usize = 0;
    var per_string = std.heap.ArenaAllocator.init(init.gpa);
    defer per_string.deinit();
    for (source.keys(), source.values()) |key, original| {
        const translated = translation.get(key) orelse {
            try err.print("{s}: {s}: missing key\n", .{ args[1], key });
            errors += 1;
            continue;
        };
        const issues = try validate.validate(per_string.allocator(), original, translated, names, .{
            .engine = &engine,
            .style = base,
            .source_lang = catalog.source_lang,
            .translation_lang = catalog.translation_lang,
        });
        for (issues) |issue| {
            const file = args[@backingInt(issue.side)];
            try err.print("{s}: {s}: byte {d}: {s}: ", .{ file, key, issue.offset, if (issue.isWarning()) "warning" else "error" });
            switch (issue.problem) {
                .markup => |reason| try err.print("{s}\n", .{@tagName(reason)}),
                .missing_token => |token| try err.print("missing {s} '{s}' in translation\n", .{ @tagName(token.kind), token.name }),
                .extra_token => |token| try err.print("extra {s} '{s}'\n", .{ @tagName(token.kind), token.name }),
                .font_unavailable => try err.writeAll("font unavailable for style\n"),
                .unrepresentable_size => try err.writeAll("size outside the text engine range\n"),
                .shaping_failed => try err.writeAll("could not shape string with the supplied catalog\n"),
                .grapheme_boundary, .ligature_boundary => try err.print("paint change inside {s}\n", .{
                    if (issue.problem == .grapheme_boundary) "a grapheme" else "a shaped cluster",
                }),
            }
            if (issue.isWarning()) warnings += 1 else errors += 1;
        }
        _ = per_string.reset(.retain_capacity);
    }
    for (translation.keys()) |key| {
        if (!source.contains(key)) {
            try err.print("{s}: {s}: extra key\n", .{ args[1], key });
            errors += 1;
        }
    }
    try out.print("{d} source strings, {d} translation strings, {d} errors, {d} warnings\n", .{
        source.count(), translation.count(), errors, warnings,
    });
    return @intFromBool(errors != 0);
}

fn readTable(a: Allocator, io: Io, path: []const u8) !Table {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 << 20));
    var table: Table = .empty;
    if (std.mem.endsWith(u8, path, ".json")) {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
        if (value != .object) return error.ExpectedStringTable;
        for (value.object.keys(), value.object.values()) |key, str| {
            if (str != .string) return error.ExpectedStringTable;
            try table.putNoClobber(a, key, str.string);
        }
    } else if (std.mem.endsWith(u8, path, ".zon")) {
        const ast = try std.zig.Ast.parse(a, try a.dupeSentinel(u8, bytes, 0), .{ .mode = .zon });
        const zoir = try std.zig.ZonGen.generate(a, ast, .{ .parse_str_lits = true });
        if (zoir.hasCompileErrors()) return error.InvalidZon;
        const node = std.zig.Zoir.Node.Index.root.get(&zoir);
        if (node == .empty_literal) return table;
        if (node != .struct_literal) return error.ExpectedStringTable;
        for (node.struct_literal.names, 0..) |name, i| {
            const field = node.struct_literal.vals.at(@intCast(i)).get(&zoir);
            if (field != .string_literal) return error.ExpectedStringTable;
            const entry = try table.getOrPut(a, name.get(&zoir));
            if (entry.found_existing) return error.DuplicateKey;
            entry.value_ptr.* = field.string_literal;
        }
    } else return error.ExpectedZonOrJson;
    return table;
}

fn readCatalog(a: Allocator, io: Io, path: []const u8, err: *Io.Writer) !Catalog {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 << 20));
    if (std.mem.endsWith(u8, path, ".json"))
        return std.json.parseFromSliceLeaky(Catalog, a, bytes, .{});
    if (!std.mem.endsWith(u8, path, ".zon")) return error.ExpectedZonOrJson;
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Catalog, .{ .gpa = a, .arena = a, .source = try a.dupeSentinel(u8, bytes, 0), .diagnostics = &diag }) catch |e| {
        if (e == error.ParseZon) try err.print("{f}", .{diag.fmt(path)});
        return e;
    };
}
