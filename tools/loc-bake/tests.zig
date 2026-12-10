const std = @import("std");
const loc = @import("gk_loc");
const bake = @import("bake.zig");
const t = std.testing;

test {
    _ = @import("csv.zig");
    _ = @import("pseudo.zig");
    _ = @import("gen.zig");
    _ = @import("outputs.zig");
    _ = @import("plurals.zig");
}

const fx = struct {
    const languages = @embedFile("fixture/languages.json");
    const styles = @embedFile("fixture/styles.json");
    const dynamic = @embedFile("fixture/dynamic.json");
    const ui = @embedFile("fixture/UI.csv");
    const combat = @embedFile("fixture/Combat.csv");
    const ui_links = @embedFile("fixture/UI.links.json");
};

fn fixtureSource() bake.Source {
    return .{
        .languages_json = fx.languages,
        .styles_json = fx.styles,
        .dynamic_json = fx.dynamic,
        // Deliberately unsorted: the baker orders tables by name.
        .tables = &.{
            .{ .name = "UI", .csv = fx.ui, .links_json = fx.ui_links },
            .{ .name = "Combat", .csv = fx.combat },
        },
    };
}

fn blobOf(result: bake.Result, code: []const u8) []const u8 {
    for (result.blobs) |b| if (std.mem.eql(u8, b.locale.code, code)) return b.bytes;
    std.debug.panic("no blob for {s}", .{code});
}

test "golden: blobs, generated module and report match the committed fixture bake" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{ .pseudo = true });
    try t.expectEqual(@as(u32, 0), result.errors);
    try t.expectEqual(@as(usize, 4), result.blobs.len);
    try t.expect(std.mem.eql(u8, @embedFile("golden/en.gkloc"), blobOf(result, "en")));
    try t.expect(std.mem.eql(u8, @embedFile("golden/vi-VN.gkloc"), blobOf(result, "vi-VN")));
    try t.expect(std.mem.eql(u8, @embedFile("golden/ja.gkloc"), blobOf(result, "ja")));
    try t.expect(std.mem.eql(u8, @embedFile("golden/pseudo.gkloc"), blobOf(result, "pseudo")));
    try t.expectEqualStrings(@embedFile("golden/loc.zig"), result.zig_source);
    try t.expectEqualStrings(@embedFile("golden/missing.txt"), result.report);
}

test "determinism: the same sources bake to the same bytes, and table order does not matter" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try bake.bake(a, fixtureSource(), .{ .pseudo = true });
    const second = try bake.bake(a, fixtureSource(), .{ .pseudo = true });
    var swapped = fixtureSource();
    swapped.tables = &.{
        .{ .name = "Combat", .csv = fx.combat },
        .{ .name = "UI", .csv = fx.ui, .links_json = fx.ui_links },
    };
    const third = try bake.bake(a, swapped, .{ .pseudo = true });
    for (first.blobs, second.blobs, third.blobs) |x, y, z| {
        try t.expectEqualSlices(u8, x.bytes, y.bytes);
        try t.expectEqualSlices(u8, x.bytes, z.bytes);
    }
    try t.expectEqualStrings(first.zig_source, third.zig_source);
}

test "blobs verify and carry the same schema" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{ .pseudo = true });
    var schema: ?u64 = null;
    for (result.blobs) |b| {
        const c = try loc.Catalog.load(b.bytes);
        try t.expect(c.verify());
        try t.expectEqual(@as(u32, 15), c.entryCount());
        if (schema) |s| try t.expectEqual(s, c.schemaHash()) else schema = c.schemaHash();
    }
}

test "fallback to the source language marks the cell missing and shows the source text" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{});
    var vi = try loc.Catalog.load(blobOf(result, "vi-VN"));
    const id = vi.find("UI.settings").?;
    try t.expect(vi.isMissing(id));
    try t.expectEqualStrings("Settings", vi.plain(id));
    try t.expectEqualStrings("Ch\u{1a1}i", vi.plain(vi.find("UI.play").?));
    try t.expectEqual(@as(u32, 1), vi.missingCount());
    var ja = try loc.Catalog.load(blobOf(result, "ja"));
    try t.expectEqualStrings("Shown after the fight", ja.plain(ja.find("Combat.note").?));
    // `\e` is a real empty string, not a missing cell.
    const quiet = vi.find("UI.quiet").?;
    try t.expect(!vi.isMissing(quiet));
    try t.expectEqualStrings("", vi.plain(quiet));
}

test "fallback to the key shows #Table.key" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{ .fallback = .key });
    var vi = try loc.Catalog.load(blobOf(result, "vi-VN"));
    try t.expectEqual(loc.Fallback.key, vi.fallback());
    try t.expectEqualStrings("#UI.settings", vi.plain(vi.find("UI.settings").?));
    // The source locale never falls back.
    var en = try loc.Catalog.load(blobOf(result, "en"));
    try t.expectEqualStrings("Settings", en.plain(en.find("UI.settings").?));
}

test "missing report lists table, key and locale; the error policy fails the bake" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const warn = try bake.bake(arena.allocator(), fixtureSource(), .{});
    try t.expectEqual(@as(u32, 0), warn.errors);
    try t.expectEqual(@as(u32, 2), warn.warnings);
    try t.expectEqual(@as(u32, 2), warn.missing_cells);
    try t.expect(std.mem.indexOf(u8, warn.report, "Combat\tnote\tja\n") != null);
    try t.expect(std.mem.indexOf(u8, warn.report, "UI\tsettings\tvi-VN\n") != null);

    const strict = try bake.bake(arena.allocator(), fixtureSource(), .{ .missing = .err });
    try t.expectEqual(@as(u32, 2), strict.errors);
    try t.expectEqual(@as(usize, 0), strict.blobs.len);
    // The report is still produced so the failure can be fixed.
    try t.expect(std.mem.indexOf(u8, strict.report, "UI\tsettings\tvi-VN\n") != null);
}

test "pseudo locale: longer text, tags, arguments and escapes intact" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{ .pseudo = true });
    var en = try loc.Catalog.load(blobOf(result, "en"));
    var ps = try loc.Catalog.load(blobOf(result, "pseudo"));
    try t.expect(ps.isPseudo());
    try t.expect(!en.isPseudo());
    for (0..en.entryCount()) |i| {
        const id: loc.Id = @intCast(i);
        try t.expectEqualStrings(en.name(id), ps.name(id));
        try t.expectEqual(en.argMask(id), ps.argMask(id));
        if (en.plain(id).len != 0) try t.expect(ps.plain(id).len > en.plain(id).len);
    }
    const title = ps.markupOf(ps.find("UI.title").?);
    try t.expect(std.mem.indexOf(u8, title, "<style=info>") != null);
    try t.expect(std.mem.indexOf(u8, title, "</style>") != null);
    try t.expect(std.mem.indexOf(u8, ps.markupOf(ps.find("UI.gold_label").?), "<icon=gold/>") != null);
    try t.expect(std.mem.indexOf(u8, ps.markupOf(ps.find("UI.directive").?), "[[prediction:slot]]") != null);
    try t.expect(std.mem.indexOf(u8, ps.markupOf(ps.find("UI.literal").?), "\\<") != null);
    var buf: [256]u8 = undefined;
    const damage = try ps.format(ps.find("Combat.damage").?, &.{ .{ .float = 10 }, .{ .int = 3 } }, &buf);
    try t.expect(std.mem.indexOf(u8, damage, "10") != null);
    try t.expect(std.mem.indexOf(u8, damage, "{") == null);
}

test "length locale: source text plus filler, not flagged pseudo, default bake unchanged" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try bake.bake(a, fixtureSource(), .{});
    const both = try bake.bake(a, fixtureSource(), .{ .pseudo = true, .length = true });
    try t.expectEqual(plain.blobs.len + 2, both.blobs.len);
    // Existing locales are byte for byte the same with or without the preview locales.
    try t.expectEqualStrings(blobOf(plain, "en"), blobOf(both, "en"));
    var en = try loc.Catalog.load(blobOf(both, "en"));
    var ln = try loc.Catalog.load(blobOf(both, "length"));
    try t.expect(!ln.isPseudo());
    for (0..en.entryCount()) |i| {
        const id: loc.Id = @intCast(i);
        try t.expectEqualStrings(en.name(id), ln.name(id));
        try t.expectEqual(en.argMask(id), ln.argMask(id));
        const src = en.markupOf(id);
        try t.expect(std.mem.startsWith(u8, ln.markupOf(id), src));
        if (src.len != 0) try t.expect(ln.markupOf(id).len > src.len);
    }
}

test "translations reorder arguments and links survive" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{});
    var ja = try loc.Catalog.load(blobOf(result, "ja"));
    var buf: [128]u8 = undefined;
    const text = try ja.format(ja.find("Combat.damage").?, &.{ .{ .float = 10 }, .{ .int = 3 } }, &buf);
    try t.expectEqualStrings("3\u{56de}\u{3067}10\u{306e}\u{30c0}\u{30e1}\u{30fc}\u{30b8}\u{3092}\u{4e0e}\u{3048}\u{308b}\u{3002}", text);
    const targets = ja.linkTargets("UI", "item", "1001").?;
    try t.expectEqual(@as(u32, 1), targets.len);
    try t.expectEqualStrings("keyword", targets.at(0).type);
    try t.expectEqualStrings("106", targets.at(0).id);
    try t.expectEqual(@as(u32, 0), ja.linkTargets("UI", "item", "1002").?.len);
    try t.expect(ja.linkTargets("UI", "item", "9") == null);
}

// ---- validation ---------------------------------------------------------------------------------------------

const header = "Key,en,vi-VN,ja\n";
/// The fixture's languages without the `tables` list, so single-table in-memory sources bake.
const plain_languages =
    \\{ "version": 1, "source": "en", "locales": [ { "code": "en", "name": "E" }, { "code": "vi-VN", "name": "V" }, { "code": "ja", "name": "J" } ] }
;

fn bakeUi(a: std.mem.Allocator, ui_rows: []const u8) !bake.Result {
    const csv = try std.fmt.allocPrint(a, "{s}{s}", .{ header, ui_rows });
    return bake.bake(a, .{
        .languages_json = plain_languages,
        .styles_json = fx.styles,
        .tables = &.{.{ .name = "UI", .csv = csv }},
    }, .{});
}

fn expectDiag(result: bake.Result, table: []const u8, key: []const u8, locale: []const u8, column: u32, needle: []const u8) !void {
    for (result.diags) |d| {
        if (d.severity != .err) continue;
        if (!std.mem.eql(u8, d.table, table) or !std.mem.eql(u8, d.key, key) or !std.mem.eql(u8, d.locale, locale)) continue;
        if (d.column != column) continue;
        if (std.mem.indexOf(u8, d.message, needle) != null) return;
    }
    var w: std.Io.Writer.Allocating = .init(t.allocator);
    defer w.deinit();
    for (result.diags) |d| try d.write(&w.writer);
    std.debug.print("no diagnostic [{s}.{s} {s} col {d}] containing '{s}'; got:\n{s}", .{ table, key, locale, column, needle, w.written() });
    return error.TestExpectedDiagnostic;
}

test "GKRT parse errors name table, key, locale and column" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(),
        \\ok,Fine,Tốt,良い
        \\bad_tag,Hello,Chào <b>bạn,こんにちは
        \\bad_arg,Hi {0},Chào {x},こんにちは {0}
        \\bad_escape,A,B,\n
        \\
    );
    try t.expect(r.errors >= 3);
    try t.expectEqual(@as(usize, 0), r.blobs.len);
    try expectDiag(r, "UI", "bad_tag", "vi-VN", 3, "unclosed");
    try expectDiag(r, "UI", "bad_arg", "vi-VN", 3, "bad argument");
    try expectDiag(r, "UI", "bad_escape", "ja", 4, "bad escape");
}

test "translations must keep the source's arguments, icons and links" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(),
        \\arg_lost,Deal {0} and {1},Gây {0},Deal {0} and {1}
        \\arg_added,Deal {0},Gây {0} và {1},Deal {0}
        \\icon_lost,<icon=gold/> Gold,Vàng,<icon=gold/> Gold
        \\link_lost,<link=a>x</link>,x,<link=a>x</link>
        \\
    );
    try expectDiag(r, "UI", "arg_lost", "vi-VN", 3, "missing argument");
    try expectDiag(r, "UI", "arg_added", "vi-VN", 3, "argument");
    try expectDiag(r, "UI", "icon_lost", "vi-VN", 3, "icon");
    try expectDiag(r, "UI", "link_lost", "vi-VN", 3, "link");
}

test "styles must exist in styles.json" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(),
        \\ok,<style=info>A</style>,<style=info>B</style>,<style=info>C</style>
        \\nope,<style=info>A</style>,<style=ghost>B</style>,<style=info>C</style>
        \\nope_src,<style=ghost>A</style>,A,A
        \\
    );
    try expectDiag(r, "UI", "nope", "vi-VN", 3, "unknown style");
    try expectDiag(r, "UI", "nope_src", "en", 2, "unknown style");
}

test "duplicate keys, bad rows, a bad header and an empty source cell are errors" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try bakeUi(a,
        \\same,A,B,C
        \\same,D,E,F
        \\short,A,B
        \\nosrc,,B,C
        \\
    );
    try expectDiag(r, "UI", "same", "", 0, "duplicate key");
    try expectDiag(r, "UI", "short", "", 0, "cells");
    try expectDiag(r, "UI", "nosrc", "en", 2, "source-language cell is empty");

    const bad_header = try bake.bake(a, .{ .languages_json = plain_languages, .tables = &.{.{ .name = "UI", .csv = "Key,en,ja,vi-VN\nk,a,b,c\n" }} }, .{});
    try expectDiag(bad_header, "UI", "", "", 0, "header must be Key");
}

test "dynamic.json params must match the source template" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dyn =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "two", "params": [ { "index": 0, "dataType": "int" }, { "index": 1, "dataType": "float" } ] },
        \\  { "key": "one", "params": [ { "index": 0, "dataType": "string" } ] },
        \\  { "key": "odd", "params": [ { "index": 0, "dataType": "decimal" } ] }
        \\] } ] }
    ;
    const csv = header ++ "two,Deal {0},Gây {0},{0}\none,Hi {0} {1},Chào {0} {1},{0} {1}\nodd,{0},{0},{0}\n";
    const r = try bake.bake(a, .{ .languages_json = plain_languages, .dynamic_json = dyn, .tables = &.{.{ .name = "UI", .csv = csv }} }, .{});
    try expectDiag(r, "UI", "two", "en", 2, "{1}");
    try expectDiag(r, "UI", "one", "en", 2, "{1}");

    // An entry without a row is reported once the table itself is valid.
    const ghost =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "ghost", "params": [ { "index": 0, "dataType": "int" } ] }
        \\] } ] }
    ;
    const g = try bake.bake(a, .{ .languages_json = plain_languages, .dynamic_json = ghost, .tables = &.{.{ .name = "UI", .csv = header ++ "k,a,b,c\n" }} }, .{});
    try expectDiag(g, "UI", "ghost", "", 0, "no matching row");
    try expectDiag(r, "UI", "odd", "", 0, "no Zig type");
}

test "an empty translation next to a non-empty source is missing, not an error" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(), "k,Hello,,\n");
    try t.expectEqual(@as(u32, 0), r.errors);
    try t.expectEqual(@as(u32, 2), r.missing_cells);
}

test "languages.json errors" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try bake.bake(a, .{ .languages_json = "{\"version\":1,\"source\":\"fr\",\"locales\":[{\"code\":\"en\",\"name\":\"E\"}]}", .tables = &.{} }, .{});
    try t.expect(r.errors == 1);
    try t.expectEqualStrings("languages.json", r.diags[0].file);
}

test "diagnostics print the file, table, key, locale and column" {
    var w: std.Io.Writer.Allocating = .init(t.allocator);
    defer w.deinit();
    try (bake.Diag{ .file = "UI.csv", .line = 7, .table = "UI", .key = "k", .locale = "vi-VN", .column = 3, .message = "boom" }).write(&w.writer);
    try t.expectEqualStrings("error: UI.csv:7, table UI, key k, locale vi-VN, column 3: boom\n", w.written());
}

test "languages.json lists the tables to bake; other CSVs are ignored" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const languages =
        \\{ "version": 1, "source": "en", "tables": ["UI"], "locales": [ { "code": "en", "name": "E" }, { "code": "vi-VN", "name": "V" } ] }
    ;
    const ok = try bake.bake(a, .{
        .languages_json = languages,
        .tables = &.{
            .{ .name = "UI", .csv = "Key,en,vi-VN\nk,a,b\n" },
            // Not listed: it would fail (bad header) if it were baked.
            .{ .name = "Stray", .csv = "garbage" },
        },
    }, .{});
    try t.expectEqual(@as(u32, 0), ok.errors);
    try t.expectEqual(@as(u32, 2), ok.blobs[0].locale.code.len);
    var en = try loc.Catalog.load(blobOf(ok, "en"));
    try t.expectEqual(@as(u32, 1), en.tableCount());
    try t.expectEqualStrings("UI", en.tableName(0));

    const missing = try bake.bake(a, .{ .languages_json = languages, .tables = &.{.{ .name = "Other", .csv = "Key,en,vi-VN\n" }} }, .{});
    try expectDiag(missing, "UI", "", "", 0, "UI.csv is missing");
}

test "a cell that is exactly \\e is an empty string; \\e inside text is a bad escape" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(), "blank,\\e,\\e,\\e\nbad,a,a\\eb,a\n");
    try expectDiag(r, "UI", "bad", "vi-VN", 3, "bad escape");
    try t.expect(r.errors == 1);
}

test "styles.json accepts #RRGGBBAA colors and em sizes and rejects bad ones" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try bake.bake(a, .{
        .languages_json = plain_languages,
        .styles_json = "{\"version\":1,\"styles\":{\"a\":{\"color\":\"#11223344\",\"size\":\"1.5em\"},\"b\":{\"size\":\"90%\"}}}",
        .tables = &.{.{ .name = "UI", .csv = header ++ "k,<style=a>x</style>,<style=b>x</style>,x\n" }},
    }, .{});
    try t.expectEqual(@as(u32, 0), good.errors);
    const bad = try bake.bake(a, .{
        .languages_json = plain_languages,
        .styles_json = "{\"version\":1,\"styles\":{\"a\":{\"color\":\"#12345\"},\"b\":{\"size\":\"em\"},\"c\":{\"size\":\"-1em\"}}}",
        .tables = &.{},
    }, .{});
    try t.expectEqual(@as(u32, 3), bad.errors);
}

test "dynamic.json names its source language as a code, sourceCode or a Lokate label" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const csv = header ++ "k,Hi {0},Chao {0},{0}\n";
    const forms = [_][]const u8{ "\"sourceLanguage\": \"en\"", "\"sourceCode\": \"en\"", "\"sourceLanguage\": \"English(en)\"", "\"x\": 1" };
    for (forms) |form| {
        const dyn = try std.fmt.allocPrint(a, "{{ \"schemaVersion\": 1, {s}, \"tables\": [ {{ \"output\": \"UI.csv\", \"entries\": [ {{ \"key\": \"k\", \"params\": [ {{ \"index\": 0, \"dataType\": \"int\" }} ] }} ] }} ] }}", .{form});
        const r = try bake.bake(a, .{ .languages_json = plain_languages, .dynamic_json = dyn, .tables = &.{.{ .name = "UI", .csv = csv }} }, .{});
        try t.expectEqual(@as(u32, 0), r.errors);
    }
    const wrong = try bake.bake(a, .{
        .languages_json = plain_languages,
        .dynamic_json = "{ \"schemaVersion\": 1, \"sourceCode\": \"fr\", \"tables\": [] }",
        .tables = &.{.{ .name = "UI", .csv = csv }},
    }, .{});
    try t.expect(wrong.errors == 1);
}

test "\\e next to a non-empty source is an error; an empty source accepts it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeUi(arena.allocator(), "k,Hello {0},\\e,Xin {0}\nblank,\\e,\\e,\\e\n");
    try t.expectEqual(@as(u32, 1), r.errors);
    try expectDiag(r, "UI", "k", "vi-VN", 3, "intentionally empty");
}

test "names that clash with the generated module are bake errors" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try bakeUi(a, "gk_loc_base,A,B,C\nbuf,A,B,C\nok,A,B,C\n");
    try t.expectEqual(@as(u32, 1), r.errors);
    try expectDiag(r, "UI", "gk_loc_base", "", 0, "reserved");
    // Ordinary keys such as `buf` or `catalog` are fine now that the generated parameters are gk_-prefixed.
    for ([_][]const u8{ "load", "fmt", "text_args", "locales", "Locale", "localeIndex", "schema_hash", "fallback", "source_locale", "entry_count", "gk_x" }) |name| {
        const csv = "Key,en,vi-VN,ja\nk,A,B,C\n";
        const bad = try bake.bake(a, .{ .languages_json = plain_languages, .tables = &.{.{ .name = name, .csv = csv }} }, .{});
        try t.expectEqual(@as(u32, 1), bad.errors);
        try expectDiag(bad, name, "", "", 0, "generated");
    }
}

test "generated accessors do not clash with keys named like their parameters" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const csv = "Key,en,vi-VN,ja\nbuf,Hi {0},Chào {0},こんにちは {0}\ncatalog,A {0},B {0},C {0}\n";
    const dynamic =
        \\{ "schemaVersion": 1, "sourceLanguage": "en", "tables": [ { "key": "UI", "output": "UI.csv", "entries": [
        \\  { "key": "buf", "params": [ { "index": 0, "dataType": "int" } ] },
        \\  { "key": "catalog", "params": [ { "index": 0, "dataType": "string" } ] }
        \\] } ] }
    ;
    const r = try bake.bake(a, .{ .languages_json = plain_languages, .dynamic_json = dynamic, .tables = &.{.{ .name = "UI", .csv = csv }} }, .{});
    try t.expectEqual(@as(u32, 0), r.errors);
    try t.expect(std.mem.indexOf(u8, r.zig_source, "gk_buf: []u8") != null);
    try t.expect(std.mem.indexOf(u8, r.zig_source, "(catalog: *") == null);
}

test "a link source listed twice is an error" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const links =
        \\{ "version": 1, "entries": [
        \\  { "source": { "type": "item", "id": "1" }, "targets": [] },
        \\  { "source": { "type": "item", "id": 1 }, "targets": [] }
        \\] }
    ;
    const r = try bake.bake(a, .{ .languages_json = plain_languages, .tables = &.{.{ .name = "UI", .csv = "Key,en,vi-VN,ja\nk,A,B,C\n", .links_json = links }} }, .{});
    try t.expectEqual(@as(u32, 1), r.errors);
    var found = false;
    for (r.diags) |d| if (std.mem.indexOf(u8, d.message, "listed twice") != null) {
        found = true;
    };
    try t.expect(found);
}

test "the schema hash does not depend on the fallback text of a missing cell" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const csv = "Key,en,vi-VN,ja\nk,Hello {0},,Xin {0}\n";
    const src: bake.Source = .{ .languages_json = plain_languages, .tables = &.{.{ .name = "UI", .csv = csv }} };
    const by_source = try bake.bake(a, src, .{});
    const by_key = try bake.bake(a, src, .{ .fallback = .key });
    for (by_source.blobs, by_key.blobs) |x, y| {
        const cx = try loc.Catalog.load(x.bytes);
        const cy = try loc.Catalog.load(y.bytes);
        try t.expectEqual(cx.schemaHash(), cy.schemaHash());
    }
}

// ---- number specifiers --------------------------------------------------------------------------------------

const number_languages =
    \\{ "version": 1, "source": "en", "locales": [
    \\  { "code": "en", "name": "English" },
    \\  { "code": "de-DE", "name": "German", "number": { "decimal": ",", "group": ".", "percent": "{} %" } },
    \\  { "code": "fr-FR", "name": "French", "number": { "decimal": ",", "group": "\u202f", "percent": "{}\u202f%" } },
    \\  { "code": "tr-TR", "name": "Turkish", "number": { "decimal": ",", "group": ".", "percent": "%{}" } },
    \\  { "code": "xx", "name": "Only a decimal", "number": { "decimal": ";" } }
    \\] }
;
const number_header = "Key,en,de-DE,fr-FR,tr-TR,xx\n";

fn bakeNumbers(a: std.mem.Allocator, rows: []const u8, dynamic: ?[]const u8) !bake.Result {
    const csv = try std.fmt.allocPrint(a, "{s}{s}", .{ number_header, rows });
    return bake.bake(a, .{ .languages_json = number_languages, .dynamic_json = dynamic, .tables = &.{.{ .name = "UI", .csv = csv }} }, .{ .pseudo = true });
}

test "languages.json number symbols reach each blob; missing fields keep the defaults" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeNumbers(arena.allocator(), "gain,Gain {0:P1} on {1:N1},Gain {0:P1} on {1:N1},Gain {0:P1} on {1:N1},Gain {0:P1} on {1:N1},Gain {0:P1} on {1:N1}\n", null);
    try t.expectEqual(@as(u32, 0), r.errors);
    var buf: [64]u8 = undefined;
    const args = [_]loc.Arg{ .{ .float = 0.255 }, .{ .float = 12345.6 } };
    const expected = [_]struct { code: []const u8, text: []const u8 }{
        .{ .code = "en", .text = "Gain 25.5% on 12,345.6" },
        .{ .code = "de-DE", .text = "Gain 25,5 % on 12.345,6" },
        .{ .code = "fr-FR", .text = "Gain 25,5\u{202f}% on 12\u{202f}345,6" },
        .{ .code = "tr-TR", .text = "Gain %25,5 on 12.345,6" },
        .{ .code = "xx", .text = "Gain 25;5% on 12,345;6" },
        // The pseudo locale's symbols differ from every real one, and the specifiers survive its transform.
        .{ .code = "pseudo", .text = "\u{ab}\u{11e}\u{e5}\u{ed}\u{f1} %25\u{b7}5% \u{f6}\u{f1} 12\u{a6}345\u{b7}6~~~~\u{bb}" },
    };
    for (expected) |e| {
        var c = try loc.Catalog.load(blobOf(r, e.code));
        const text = try c.format(c.find("UI.gain").?, &args, &buf);
        if (std.mem.eql(u8, e.code, "pseudo")) {
            try t.expect(std.mem.indexOf(u8, text, "%25\u{b7}5%") != null);
            try t.expect(std.mem.indexOf(u8, text, "12\u{a6}345\u{b7}6") != null);
            try t.expect(c.isPseudo());
            try t.expect(std.mem.indexOf(u8, c.markupOf(c.find("UI.gain").?), "{0:P1}") != null);
            try t.expect(std.mem.indexOf(u8, c.markupOf(c.find("UI.gain").?), "{1:N1}") != null);
        } else try t.expectEqualStrings(e.text, text);
    }
}

test "number symbols in languages.json are validated" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { number: []const u8, needle: []const u8 }{
        .{ .number = "\"x\"", .needle = "must be an object" },
        .{ .number = "{ \"thousands\": \".\" }", .needle = "unknown field 'thousands'" },
        .{ .number = "{ \"decimal\": 1 }", .needle = "number.decimal must be a string" },
        .{ .number = "{ \"decimal\": \"\" }", .needle = "decimal must not be empty" },
        .{ .number = "{ \"percent\": \"%\" }", .needle = "needs one {}" },
        .{ .number = "{ \"percent\": \"{}{}\" }", .needle = "more than one {}" },
        .{ .number = "{ \"group\": \"abcdefghi\" }", .needle = "longer than 8 bytes" },
        .{ .number = "{ \"group\": \"1\" }", .needle = "contains a digit" },
        .{ .number = "{ \"group\": \"\\u0085\" }", .needle = "control character" },
        .{ .number = "{ \"decimal\": \",\" }", .needle = "must differ" },
        .{ .number = "{ \"group\": \"\\u001f\" }", .needle = "control character" },
    };
    for (cases) |c| {
        const json = try std.fmt.allocPrint(a,
            \\{{ "version": 1, "source": "en", "locales": [ {{ "code": "en", "name": "E", "number": {s} }} ] }}
        , .{c.number});
        const r = try bake.bake(a, .{ .languages_json = json, .tables = &.{} }, .{});
        try t.expect(r.errors >= 1);
        try t.expectEqualStrings("languages.json", r.diags[0].file);
        try t.expectEqualStrings("en", r.diags[0].locale);
        try t.expect(std.mem.indexOf(u8, r.diags[0].message, c.needle) != null);
    }
}

test "a bad specifier is a parse error and a translation must keep the source's specifier" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakeNumbers(arena.allocator(),
        \\bad,Gain {0:Q},Gain {0:P},Gain {0:P},Gain {0:P},Gain {0:P}
        \\range,Gain {0:F9},Gain {0:F2},Gain {0:F2},Gain {0:F2},Gain {0:F2}
        \\open,Gain {0:P,Gain {0:P},Gain {0:P},Gain {0:P},Gain {0:P}
        \\lost,Gain {0:P},Gain {0},Gain {0:P},Gain {0:P},Gain {0:P}
        \\other,Gain {0:P},Gain {0:P},Gain {0:P1},Gain {0:P},Gain {0:P}
        \\added,Gain {0},Gain {0:P},Gain {0},Gain {0},Gain {0}
        \\twice,{0:P} and {0:N},{0:P} and {0:N},{0:P} and {0:N},{0:P} and {0:N},{0:P} and {0:N}
        \\same,{0:P} and {0:P},{0:P} and {0:P},{0:P} and {0:P},{0:P} and {0:P},{0:P} and {0:P}
        \\esc,Use \{0:P},Nutze \{0:Q},Utilise \{0:P},\{0:P},\{0:P}
        \\
    , null);
    try expectDiag(r, "UI", "bad", "en", 2, "bad number specifier");
    try expectDiag(r, "UI", "range", "en", 2, "bad number specifier");
    try expectDiag(r, "UI", "open", "en", 2, "bad number specifier");
    // A specifier that differs reads as a missing argument and an extra one, spelled as written.
    try expectDiag(r, "UI", "lost", "de-DE", 3, "{0}");
    try expectDiag(r, "UI", "lost", "de-DE", 3, "missing argument '{0:P}'");
    try expectDiag(r, "UI", "other", "fr-FR", 4, "argument '{0:P1}'");
    try expectDiag(r, "UI", "added", "de-DE", 3, "argument '{0:P}'");
    try expectDiag(r, "UI", "twice", "en", 2, "two different specifiers");
    for (r.diags) |d| {
        try t.expect(!std.mem.eql(u8, d.key, "same"));
        try t.expect(!std.mem.eql(u8, d.key, "esc"));
    }
}

test "number specifiers need an int or float param, and D and O an int" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dyn =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "ok", "params": [ { "index": 0, "dataType": "float" }, { "index": 1, "dataType": "int" }, { "index": 2, "dataType": "int" } ] },
        \\  { "key": "str", "params": [ { "index": 0, "dataType": "string" } ] },
        \\  { "key": "flag", "params": [ { "index": 0, "dataType": "bool" } ] },
        \\  { "key": "pad", "params": [ { "index": 0, "dataType": "float" } ] },
        \\  { "key": "off", "params": [ { "index": 0, "dataType": "float" } ] },
        \\  { "key": "free", "params": [ { "index": 0, "dataType": "string" }, { "index": 1, "dataType": "bool" } ] }
        \\] } ] }
    ;
    const row = "{0:P} {1:D3} {2:O2}";
    const rows =
        "ok," ++ row ++ "," ++ row ++ "," ++ row ++ "," ++ row ++ "," ++ row ++ "\n" ++
        "str,{0:N},{0:N},{0:N},{0:N},{0:N}\n" ++
        "flag,{0:F1},{0:F1},{0:F1},{0:F1},{0:F1}\n" ++
        "pad,{0:D3},{0:D3},{0:D3},{0:D3},{0:D3}\n" ++
        "off,{0:O1},{0:O1},{0:O1},{0:O1},{0:O1}\n" ++
        "free,{0} {1},{0} {1},{0} {1},{0} {1},{0} {1}\n";
    const r = try bakeNumbers(a, rows, dyn);
    try expectDiag(r, "UI", "str", "en", 2, "{0:N} needs an int or float param, but dynamic.json declares a string");
    try expectDiag(r, "UI", "flag", "en", 2, "{0:F1} needs an int or float param, but dynamic.json declares a bool");
    try expectDiag(r, "UI", "pad", "en", 2, "{0:D3} needs an int param, but dynamic.json declares a float");
    try expectDiag(r, "UI", "off", "en", 2, "{0:O1} needs an int param, but dynamic.json declares a float");
    try t.expectEqual(@as(u32, 4), r.errors);
    // With the typed params right, it bakes and the typed accessors source is generated.
    const good = try bakeNumbers(a, "ok," ++ row ++ "," ++ row ++ "," ++ row ++ "," ++ row ++ "," ++ row ++ "\n",
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "ok", "params": [ { "index": 0, "dataType": "float" }, { "index": 1, "dataType": "int" }, { "index": 2, "dataType": "int" } ] }
        \\] } ] }
    );
    try t.expectEqual(@as(u32, 0), good.errors);
    try t.expect(std.mem.indexOf(u8, good.zig_source, "gk_catalog.textArgs(@as(gk_loc.Id, 0)") != null);
}

test "the fixture's vi-VN number symbols and its {0:P} entry" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try bake.bake(arena.allocator(), fixtureSource(), .{});
    var buf: [128]u8 = undefined;
    const args = [_]loc.Arg{ .{ .float = 0.255 }, .{ .float = 12345.6 }, .{ .int = 7 } };
    var en = try loc.Catalog.load(blobOf(result, "en"));
    try t.expectEqualStrings("Bonus 25.5% on 12,345.6 gold (rank 007)", try en.format(en.find("Combat.bonus").?, &args, &buf));
    var vi = try loc.Catalog.load(blobOf(result, "vi-VN"));
    try t.expectEqualStrings("Th\u{1b0}\u{1edf}ng 25,5% cho 12.345,6 v\u{e0}ng (h\u{1ea1}ng 007)", try vi.format(vi.find("Combat.bonus").?, &args, &buf));
    var ja = try loc.Catalog.load(blobOf(result, "ja"));
    try t.expect(ja.numberSymbols().isDefault());
}

// ---- plurals -----------------------------------------------------------------------------------------------

const plural_header = "Key,en,ru,ja\n";
const plural_languages =
    \\{ "version": 1, "source": "en", "locales": [ { "code": "en", "name": "E" }, { "code": "ru", "name": "R" }, { "code": "ja", "name": "J" } ] }
;
const plural_dynamic =
    \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
    \\  { "key": "apples", "params": [ { "index": 0, "dataType": "int", "plural": true } ] }
    \\] } ] }
;

fn bakePlural(a: std.mem.Allocator, rows: []const u8, dynamic: ?[]const u8) !bake.Result {
    const csv = try std.fmt.allocPrint(a, "{s}{s}", .{ plural_header, rows });
    return bake.bake(a, .{
        .languages_json = plural_languages,
        .dynamic_json = dynamic,
        .tables = &.{.{ .name = "UI", .csv = csv }},
    }, .{ .pseudo = true, .length = true });
}

const apples_rows =
    \\title,Shop,Магазин,ショップ
    \\apples#many,,{0} яблок,
    \\apples#other,{0} apples,{0} яблока*,{0}個
    \\apples#few,,{0} яблока,
    \\apples#one,One apple,{0} яблоко,
    \\after,After,После,後
    \\
;

test "plural rows become one entry whose forms follow each language's rules" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakePlural(arena.allocator(), apples_rows, plural_dynamic);
    try t.expectEqual(@as(u32, 0), r.errors);
    var en = try loc.Catalog.load(blobOf(r, "en"));
    var ru = try loc.Catalog.load(blobOf(r, "ru"));
    var ja = try loc.Catalog.load(blobOf(r, "ja"));
    // Keys keep the place of their `other` row, whatever the order of the form rows.
    try t.expectEqual(@as(u32, 3), en.entryCount());
    try t.expectEqual(@as(loc.Id, 1), en.find("UI.apples").?);
    try t.expectEqual(@as(loc.Id, 2), en.find("UI.after").?);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("One apple", try en.format(1, &.{.{ .int = 1 }}, &buf));
    try t.expectEqualStrings("2 apples", try en.format(1, &.{.{ .int = 2 }}, &buf));
    try t.expectEqualStrings("22 яблока", try ru.format(1, &.{.{ .int = 22 }}, &buf));
    try t.expectEqualStrings("25 яблок", try ru.format(1, &.{.{ .int = 25 }}, &buf));
    try t.expectEqualStrings("1.5 яблока*", try ru.format(1, &.{.{ .float = 1.5 }}, &buf));
    try t.expectEqualStrings("7個", try ja.format(1, &.{.{ .int = 7 }}, &buf));
    // English has no `few`, so the Russian row is not part of its blob; Japanese has only `other`.
    try t.expectEqual(@as(u8, 0b100010), en.pluralRules().mask());
    try t.expectEqual(@as(u8, 0b111010), ru.pluralRules().mask());
    try t.expectEqual(@as(u8, 0b100000), ja.pluralRules().mask());
    try t.expect(!en.isMissing(1) and !ru.isMissing(1) and !ja.isMissing(1));
    // The schema is the same in every language, preview locales included, which keep the source's forms.
    try t.expectEqual(en.schemaHash(), ru.schemaHash());
    var pseudo = try loc.Catalog.load(blobOf(r, "pseudo"));
    try t.expectEqual(en.schemaHash(), pseudo.schemaHash());
    try t.expectEqual(en.pluralRules().mask(), pseudo.pluralRules().mask());
    try t.expect(pseudo.pluralMarkup(1, .one).len > "One apple".len);
    var length = try loc.Catalog.load(blobOf(r, "length"));
    try t.expect(std.mem.startsWith(u8, length.pluralMarkup(1, .one), "One apple~"));
    // A catalog with no plural row is still the version 1 format.
    const plain = try bakeUi(arena.allocator(), "k,a,b,c\n");
    try t.expectEqual(@as(u16, 1), loc.layout.rd16(blobOf(plain, "en"), loc.layout.h.version));
}

test "a language needs a row for each category it has, and every key an `other` row" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Russian needs `few` and `many`.
    const lacking = try bakePlural(a, "k#one,One,Один,\nk#other,Many,Много,多\n", null);
    try expectDiag(lacking, "UI", "k", "", 0, "needs a row 'k#few': ru has that form");
    try expectDiag(lacking, "UI", "k", "", 0, "needs a row 'k#many': ru has that form");
    const no_other = try bakePlural(a, "k#one,One,Один,\n", null);
    try expectDiag(no_other, "UI", "k#one", "", 0, "no 'k#other' row");
    const twice = try bakePlural(a, "k#other,A,B,C\nk#other,A,B,C\n", null);
    try expectDiag(twice, "UI", "k#other", "", 0, "duplicate key");
    const both = try bakePlural(a, "k,A,B,C\nk#other,A,B,C\n", null);
    try expectDiag(both, "UI", "k", "", 0, "duplicate key");
}

test "a form may leave out the count but not any other argument or icon" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dynamic =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "k", "params": [ { "index": 0, "dataType": "string" }, { "index": 1, "dataType": "int", "plural": true } ] }
        \\] } ] }
    ;
    const ok = try bakePlural(a,
        \\k#one,Last {0},Один {0},
        \\k#few,,{1} {0},
        \\k#many,,{1} {0},
        \\k#other,{1} {0},{1} {0},{1}{0}
        \\
    , dynamic);
    try t.expectEqual(@as(u32, 0), ok.errors);
    const bad = try bakePlural(a,
        \\k#one,Last,Один {0},
        \\k#few,,{1} {0},
        \\k#many,,{1},
        \\k#other,{1} {0},{1} {0},{1}{0}
        \\
    , dynamic);
    try expectDiag(bad, "UI", "k#one", "en", 2, "missing argument");
    try expectDiag(bad, "UI", "k#many", "ru", 3, "missing argument");
}

test "missing forms are reported by row and fall back to the language's own other" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try bakePlural(arena.allocator(),
        \\k#one,One,Один,
        \\k#few,,,
        \\k#many,,Много,
        \\k#other,Many,Другие,多
        \\
    , null);
    try t.expectEqual(@as(u32, 0), r.errors);
    try t.expectEqual(@as(u32, 1), r.missing_cells);
    try t.expectEqualStrings("UI\tk#few\tru\n", r.report[std.mem.indexOf(u8, r.report, "UI\t").?..]);
    var ru = try loc.Catalog.load(blobOf(r, "ru"));
    try t.expect(ru.isMissing(0));
    try t.expectEqualStrings("Другие", ru.pluralPlain(0, .few));
    try t.expectEqualStrings("Один", ru.pluralPlain(0, .one));
    // Only the `few` form is flagged: `other` has its own cell, and it comes after `few` in the record.
    const record = loc.layout.rd32(ru.blob, ru.entries_off + loc.layout.e.variants);
    const flags_of = struct {
        fn at(c: loc.Catalog, offset: u32, form: usize) u16 {
            return loc.layout.rd16(c.blob, c.variants_off + offset + loc.layout.variant_header_size + form * loc.layout.form_size + loc.layout.form.flags);
        }
    }.at;
    try t.expectEqual(@as(u16, 0), flags_of(ru, record, 0) & loc.layout.EntryFlags.missing); // one
    try t.expectEqual(loc.layout.EntryFlags.missing, flags_of(ru, record, 1) & loc.layout.EntryFlags.missing); // few
    try t.expectEqual(@as(u16, 0), flags_of(ru, record, 2) & loc.layout.EntryFlags.missing); // many
    try t.expectEqual(@as(u16, 0), flags_of(ru, record, 3) & loc.layout.EntryFlags.missing); // other
    // With the key as fallback, a missing form shows the row it is in.
    const keyed = try bake.bake(arena.allocator(), .{
        .languages_json = plural_languages,
        .tables = &.{.{ .name = "UI", .csv = plural_header ++ "k#one,One,Один,\nk#few,,,\nk#many,,Много,\nk#other,Many,,多\n" }},
    }, .{ .fallback = .key });
    var ru_key = try loc.Catalog.load(blobOf(keyed, "ru"));
    try t.expectEqualStrings("#UI.k", ru_key.pluralPlain(0, .other));
    try t.expectEqualStrings("#UI.k#few", ru_key.pluralPlain(0, .few));
}

test "a language with no CLDR rules needs a plural field, and the field is checked" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = "k#one,One,Une\nk#other,Many,Des\n";
    const unknown =
        \\{ "version": 1, "source": "en", "locales": [ { "code": "en", "name": "E" }, { "code": "tlh", "name": "K" } ] }
    ;
    const sheet = "Key,en,tlh\n" ++ rows;
    const r = try bake.bake(a, .{ .languages_json = unknown, .tables = &.{.{ .name = "UI", .csv = sheet }} }, .{});
    try t.expect(r.errors != 0);
    var found = false;
    for (r.diags) |d| if (std.mem.eql(u8, d.locale, "tlh") and std.mem.indexOf(u8, d.message, "no plural rules") != null) {
        found = true;
    };
    try t.expect(found);
    // Without a plural key the language is fine.
    const plain = try bake.bake(a, .{ .languages_json = unknown, .tables = &.{.{ .name = "UI", .csv = "Key,en,tlh\nk,One,Une\n" }} }, .{});
    try t.expectEqual(@as(u32, 0), plain.errors);
    // The field borrows another language's rules, so `tlh` reads like German: 1 is `one`, 0 is `other`.
    const borrowed =
        \\{ "version": 1, "source": "en", "locales": [ { "code": "en", "name": "E" }, { "code": "tlh", "name": "K", "plural": "de" } ] }
    ;
    const ok = try bake.bake(a, .{ .languages_json = borrowed, .tables = &.{.{ .name = "UI", .csv = sheet }} }, .{});
    try t.expectEqual(@as(u32, 0), ok.errors);
    var c = try loc.Catalog.load(blobOf(ok, "tlh"));
    try t.expectEqualStrings("Une", c.pluralPlain(0, c.pluralRules().select(.fromInt(1))));
    try t.expectEqualStrings("Des", c.pluralPlain(0, c.pluralRules().select(.fromInt(0))));
    const bad =
        \\{ "version": 1, "source": "en", "locales": [ { "code": "en", "name": "E" }, { "code": "tlh", "name": "K", "plural": "nope" } ] }
    ;
    const rejected = try bake.bake(a, .{ .languages_json = bad, .tables = &.{.{ .name = "UI", .csv = sheet }} }, .{});
    try t.expect(rejected.errors != 0);
}

test "dynamic.json: the plural param is a number, there is one, and only a plural key has it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sheet = "k#one,One,Один,\nk#few,,Мало,\nk#many,,Много,\nk#other,Many,Другие,多\nplain,P,P,P\n";
    const words =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "k", "params": [ { "index": 0, "dataType": "string", "plural": true } ] }
        \\] } ] }
    ;
    try expectDiag(try bakePlural(a, sheet, words), "UI", "k", "", 0, "must be an int or a float");
    const on_plain =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "plain", "params": [ { "index": 0, "dataType": "int", "plural": true } ] }
        \\] } ] }
    ;
    try expectDiag(try bakePlural(a, sheet, on_plain), "UI", "plain", "", 0, "marked \"plural\"");
    const two =
        \\{ "schemaVersion": 1, "tables": [ { "key": "ui", "output": "UI.csv", "entries": [
        \\  { "key": "k", "params": [ { "index": 0, "dataType": "int", "plural": true }, { "index": 1, "dataType": "int", "plural": true } ] }
        \\] } ] }
    ;
    try expectDiag(try bakePlural(a, sheet, two), "UI", "k", "", 0, "only one param");
}
