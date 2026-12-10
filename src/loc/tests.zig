const std = @import("std");
const loc = @import("root.zig");
const Builder = loc.Builder;
const t = std.testing;

const UiKey = enum(u32) {
    play = 0,
    title = 1,
    bold = 2,
    empty = 3,
    greet = 4,
    reorder = 5,
    pub const gk_loc_base: u32 = 0;
};
const CombatKey = enum(u32) {
    hit = 0,
    pub const gk_loc_base: u32 = 6;
};

fn sample(a: std.mem.Allocator, locale: []const u8, fallback_key: bool) ![]u8 {
    const ui = [_]Builder.EntrySpec{
        .{ .key = "play", .markup = "Play" },
        .{ .key = "title", .markup = "Ti\u{1ebf}ng Vi\u{1ec7}t", .missing = true },
        .{ .key = "bold", .markup = "<b>Hi</b> \\<tag> a\\\\b" },
        .{ .key = "empty", .markup = "" },
        .{ .key = "greet", .markup = "Hello {0}, you have {1} <b>coins</b>" },
        .{ .key = "reorder", .markup = "{1} of {0} {1}" },
    };
    const combat = [_]Builder.EntrySpec{.{ .key = "hit", .markup = "Deal {0} damage in {1} times; crit {2}: {3}" }};
    const links = [_]Builder.LinkSpec{
        .{ .table = "UI", .source_type = "item", .source_id = "1002", .targets = &.{} },
        .{ .table = "UI", .source_type = "item", .source_id = "1001", .targets = &.{.{ .type = "keyword", .id = "106" }} },
        .{ .table = "Combat", .source_type = "item", .source_id = "7", .targets = &.{ .{ .type = "keyword", .id = "1" }, .{ .type = "item", .id = "2" } } },
    };
    return Builder.build(a, .{
        .locale = locale,
        .source_locale = "en",
        .fallback_key = fallback_key,
        .tables = &.{ .{ .name = "UI", .entries = &ui }, .{ .name = "Combat", .entries = &combat } },
        .links = &links,
    });
}

test "load, lookup by enum, id and name" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "vi-VN", false);
    var c = try loc.Catalog.load(blob);
    try t.expect(c.verify());
    try t.expectEqualStrings("vi-VN", c.locale());
    try t.expectEqualStrings("en", c.sourceLocale());
    try t.expectEqual(@as(u32, 7), c.entryCount());
    try t.expectEqual(@as(u32, 2), c.tableCount());
    try t.expectEqualStrings("Play", c.text(UiKey.play));
    try t.expectEqualStrings("Ti\u{1ebf}ng Vi\u{1ec7}t", c.text(UiKey.title));
    try t.expectEqualStrings("Hi <tag> a\\b", c.text(UiKey.bold));
    try t.expectEqualStrings("<b>Hi</b> \\<tag> a\\\\b", c.markupOf(c.idOf(UiKey.bold)));
    try t.expectEqualStrings("", c.text(UiKey.empty));
    try t.expect(!c.isMissing(c.idOf(UiKey.empty)));
    try t.expectEqualStrings("Hello {0}, you have {1} coins", c.text(UiKey.greet));
    try t.expectEqual(@as(?loc.Id, 6), c.find("Combat.hit"));
    try t.expectEqual(@as(?loc.Id, null), c.find("Combat.nope"));
    try t.expectEqual(@as(?loc.Id, null), c.find("combat.hit"));
    try t.expectEqualStrings("Combat.hit", c.name(c.idOf(CombatKey.hit)));
    try t.expectEqualStrings("Play", c.textByName("UI.play"));
    try t.expectEqualStrings("Nope.key", c.textByName("Nope.key"));
    try t.expectEqual(@as(u16, 0b11), c.argMask(c.idOf(UiKey.greet)));
    try t.expectEqual(loc.Fallback.source_language, c.fallback());
    try t.expect(!c.isPseudo());
}

test "every name resolves through the index" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "en", false);
    const c = try loc.Catalog.load(blob);
    var id: loc.Id = 0;
    while (id < c.entryCount()) : (id += 1) try t.expectEqual(@as(?loc.Id, id), c.find(c.name(id)));
}

test "format substitutes by template order and is allocation free" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "en", false);
    var c = try loc.Catalog.load(blob);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Hello Mai, you have 12 coins", try c.format(UiKey.greet, &.{ .{ .string = "Mai" }, .{ .int = 12 } }, &buf));
    // A translation that reorders arguments: the template decides.
    try t.expectEqualStrings("B of A B", try c.format(UiKey.reorder, &.{ .{ .string = "A" }, .{ .string = "B" } }, &buf));
    try t.expectEqualStrings(
        "Deal 2.5 damage in -3 times; crit true: x",
        try c.format(CombatKey.hit, &.{ .{ .float = 2.5 }, .{ .int = -3 }, .{ .bool = true }, .{ .string = "x" } }, &buf),
    );
    try t.expectError(error.MissingArgument, c.format(UiKey.greet, &.{.{ .int = 1 }}, &buf));
    var tiny: [4]u8 = undefined;
    try t.expectError(error.NoSpaceLeft, c.format(UiKey.greet, &.{ .{ .string = "Mai" }, .{ .int = 12 } }, &tiny));
    // Arguments are inserted literally, never parsed.
    try t.expectEqualStrings("Hello <b>{1}</b>, you have 3 coins", try c.format(UiKey.greet, &.{ .{ .string = "<b>{1}</b>" }, .{ .int = 3 } }, &buf));
}

test "ArgWriter fills TextArgs" {
    var args: loc.TextArgs = undefined;
    var buf: [32]u8 = undefined;
    var w = loc.ArgWriter.init(&args, &buf);
    try w.set(0, .{ .float = 10.0 });
    try w.set(1, .{ .int = 3 });
    try w.set(2, .{ .string = "str" });
    try w.set(3, .{ .bool = false });
    try t.expectEqualStrings("10", args[0].?);
    try t.expectEqualStrings("3", args[1].?);
    try t.expectEqualStrings("str", args[2].?);
    try t.expectEqualStrings("false", args[3].?);
    try t.expect(args[4] == null);
    var small: [2]u8 = undefined;
    var w2 = loc.ArgWriter.init(&args, &small);
    try t.expectError(error.NoSpaceLeft, w2.set(0, .{ .int = 12345 }));
}

test "missing entries are flagged, logged once and counted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "vi-VN", true);
    var c = try loc.Catalog.load(blob);
    try t.expectEqual(loc.Fallback.key, c.fallback());
    try t.expectEqual(@as(u32, 1), c.missingCount());
    var cursor: loc.Id = 0;
    try t.expectEqual(@as(?loc.Id, 1), c.nextMissing(&cursor));
    try t.expectEqual(@as(?loc.Id, null), c.nextMissing(&cursor));
    c.setLogging(true);
    _ = c.text(UiKey.title);
    _ = c.text(UiKey.title);
    _ = c.textByName("UI.title");
    try t.expectEqual(@as(u32, 1), c.log_state.emitted);
    _ = c.textByName("Nope.a");
    _ = c.textByName("Nope.a");
    try t.expectEqual(@as(u32, 2), c.log_state.emitted);
    _ = c.text(UiKey.play);
    try t.expectEqual(@as(u32, 2), c.log_state.emitted);
    c.setLogging(false);
    var d = try loc.Catalog.load(blob);
    d.setLogging(false);
    _ = d.text(UiKey.title);
    try t.expectEqual(@as(u32, 0), d.log_state.emitted);
}

test "link targets" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "en", false);
    const c = try loc.Catalog.load(blob);
    const one = c.linkTargets("UI", "item", "1001").?;
    try t.expectEqual(@as(u32, 1), one.len);
    try t.expectEqualStrings("keyword", one.at(0).type);
    try t.expectEqualStrings("106", one.at(0).id);
    try t.expectEqual(@as(u32, 0), c.linkTargets("UI", "item", "1002").?.len);
    const two = c.linkTargets("Combat", "item", "7").?;
    try t.expectEqual(@as(u32, 2), two.len);
    try t.expectEqualStrings("2", two.at(1).id);
    try t.expectEqual(@as(?loc.Catalog.LinkTargets, null), c.linkTargets("UI", "item", "1003"));
    try t.expectEqual(@as(?loc.Catalog.LinkTargets, null), c.linkTargets("Nope", "item", "1001"));
}

test "builder is deterministic and the schema hash tracks the keys" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try sample(a, "vi-VN", false);
    const two = try sample(a, "vi-VN", false);
    try t.expectEqualSlices(u8, one, two);
    const other = try sample(a, "ja", false);
    const c1 = try loc.Catalog.load(one);
    const c2 = try loc.Catalog.load(other);
    try t.expectEqual(c1.schemaHash(), c2.schemaHash());
    const changed = try Builder.build(a, .{ .locale = "en", .source_locale = "en", .tables = &.{.{ .name = "UI", .entries = &.{.{ .key = "other", .markup = "x" }} }} });
    try t.expect((try loc.Catalog.load(changed)).schemaHash() != c1.schemaHash());
    // The source-language argument mask is part of the schema: a template that gains an argument changes the accessors.
    const wider = try Builder.build(a, .{ .locale = "en", .source_locale = "en", .tables = &.{.{ .name = "UI", .entries = &.{.{ .key = "k", .markup = "a {0}" }} }} });
    const narrower = try Builder.build(a, .{ .locale = "en", .source_locale = "en", .tables = &.{.{ .name = "UI", .entries = &.{.{ .key = "k", .markup = "a" }} }} });
    try t.expect((try loc.Catalog.load(wider)).schemaHash() != (try loc.Catalog.load(narrower)).schemaHash());
    // A fallback text does not change it when the baker passes the source mask.
    const fallback = try Builder.build(a, .{ .locale = "vi", .source_locale = "en", .tables = &.{.{ .name = "UI", .entries = &.{.{ .key = "k", .markup = "#UI.k", .missing = true, .source_arg_mask = 1 }} }} });
    try t.expectEqual((try loc.Catalog.load(wider)).schemaHash(), (try loc.Catalog.load(fallback)).schemaHash());
}

test "verify covers the header too" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try sample(a, "en", false);
    try t.expect((try loc.Catalog.load(good)).verify());
    // Flags, the schema hash and the locale pointer are in the header, not after it.
    for ([_]usize{ loc.layout.h.flags, loc.layout.h.schema_hash, loc.layout.h.locale_len }) |at| {
        const copy = try a.dupe(u8, good);
        copy[at] ^= 1;
        if (loc.Catalog.load(copy)) |c| try t.expect(!c.verify()) else |_| {}
    }
    const body = try a.dupe(u8, good);
    body[body.len - 1] ^= 1;
    try t.expect(!(try loc.Catalog.load(body)).verify());
}

test "missing-translation logging: a bit per id, overflow reported once, caller buffer for big catalogs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const count = loc.Catalog.inline_log_ids + 10;
    const entries = try a.alloc(Builder.EntrySpec, count);
    for (entries, 0..) |*e, i| e.* = .{ .key = try std.fmt.allocPrint(a, "k{d}", .{i}), .markup = "x", .missing = true };
    const blob = try Builder.build(a, .{ .locale = "vi", .source_locale = "en", .tables = &.{.{ .name = "T", .entries = entries }} });

    var c = try loc.Catalog.load(blob);
    c.setLogging(true);
    for (0..count) |i| _ = c.text(@as(loc.Id, @intCast(i)));
    // Every id below the inline capacity once, plus the one overflow line.
    try t.expectEqual(@as(u32, loc.Catalog.inline_log_ids + 1), c.log_state.emitted);
    for (0..count) |i| _ = c.text(@as(loc.Id, @intCast(i)));
    try t.expectEqual(@as(u32, loc.Catalog.inline_log_ids + 1), c.log_state.emitted);

    var d = try loc.Catalog.load(blob);
    d.setLogging(true);
    const words = try a.alloc(u64, d.logWords());
    d.setLogBuffer(words);
    for (0..count) |i| _ = d.text(@as(loc.Id, @intCast(i)));
    try t.expectEqual(@as(u32, count), d.log_state.emitted);
}

test "load rejects damaged blobs without reading out of bounds" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try sample(a, "en", false);
    try t.expectError(error.CorruptData, loc.Catalog.load(good[0..10]));
    try t.expectError(error.CorruptData, loc.Catalog.load(good[0 .. good.len - 1]));
    const bad = try a.dupe(u8, good);
    bad[0] = 'X';
    try t.expectError(error.CorruptData, loc.Catalog.load(bad));
    const future = try a.dupe(u8, good);
    loc.layout.wr16(future, loc.layout.h.version, 3);
    try t.expectError(error.VersionMismatch, loc.Catalog.load(future));
    const variants = try a.dupe(u8, good);
    loc.layout.wr32(variants, loc.layout.h.variants_count, 1);
    try t.expectError(error.UnsupportedVariants, loc.Catalog.load(variants));
    const variants_off = try a.dupe(u8, good);
    loc.layout.wr32(variants_off, loc.layout.h.variants_off, 8);
    try t.expectError(error.UnsupportedVariants, loc.Catalog.load(variants_off));
    // Flip every byte in turn: load either succeeds or reports an error, never traps.
    const probe = try a.dupe(u8, good);
    for (0..probe.len) |i| {
        const old = probe[i];
        probe[i] = old ^ 0xff;
        if (loc.Catalog.load(probe)) |cat| {
            var id: loc.Id = 0;
            while (id < cat.entryCount()) : (id += 1) {
                _ = cat.name(id);
                _ = cat.plain(id);
                _ = cat.markupOf(id);
            }
            _ = cat.find("UI.play");
            _ = cat.linkTargets("UI", "item", "1001");
        } else |_| {}
        probe[i] = old;
    }
}

test "empty catalog" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try Builder.build(arena.allocator(), .{ .locale = "en", .source_locale = "en", .tables = &.{} });
    const c = try loc.Catalog.load(blob);
    try t.expectEqual(@as(u32, 0), c.entryCount());
    try t.expectEqual(@as(?loc.Id, null), c.find("A.b"));
}

const de_numbers: loc.numfmt.Symbols = .{ .decimal = ",", .group = ".", .percent = "{} %" };

fn numbered(a: std.mem.Allocator, locale: []const u8, numbers: loc.numfmt.Symbols) ![]u8 {
    return Builder.build(a, .{
        .locale = locale,
        .source_locale = "en",
        .numbers = numbers,
        .tables = &.{.{ .name = "N", .entries = &.{
            .{ .key = "gain", .markup = "Gain {0:P1} on {1:N1} gold, rank {2:D3}, next {3:O2}" },
            .{ .key = "fix", .markup = "<b>{0:F2}</b> / {0:F2}" },
            .{ .key = "plain", .markup = "{0}" },
            .{ .key = "esc", .markup = "\\{0:P} and {0:Q}" },
        } }},
    });
}

test "format applies the specifier with the catalog's number symbols" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var buf: [128]u8 = undefined;
    const args = [_]loc.Arg{ .{ .float = 0.255 }, .{ .float = 12345.6 }, .{ .int = 7 }, .{ .int = 7 } };
    var en = try loc.Catalog.load(try numbered(arena.allocator(), "en", .{}));
    try t.expectEqualStrings("Gain 25.5% on 12,345.6 gold, rank 007, next 9", try en.format(@as(loc.Id, 0), &args, &buf));
    var de = try loc.Catalog.load(try numbered(arena.allocator(), "de-DE", de_numbers));
    try t.expectEqualStrings("Gain 25,5 % on 12.345,6 gold, rank 007, next 9", try de.format(@as(loc.Id, 0), &args, &buf));
    try t.expectEqualStrings("de-DE", de.locale());
    try t.expectEqualStrings(",", de.numberSymbols().decimal);
    var tr = try loc.Catalog.load(try numbered(arena.allocator(), "tr-TR", .{ .decimal = ",", .group = ".", .percent = "%{}" }));
    try t.expectEqualStrings("Gain %25,5 on 12.345,6 gold, rank 007, next 9", try tr.format(@as(loc.Id, 0), &args, &buf));
    // The same index twice, tags dropped; an int goes through F exactly.
    try t.expectEqualStrings("2,25 / 2,25", try de.format(@as(loc.Id, 1), &.{.{ .float = 2.25 }}, &buf));
    try t.expectEqualStrings("5,00 / 5,00", try de.format(@as(loc.Id, 1), &.{.{ .int = 5 }}, &buf));
    // No specifier: floats stay shortest round-trip with `.` in every locale; ints as is.
    try t.expectEqualStrings("10.5", try de.format(@as(loc.Id, 2), &.{.{ .float = 10.5 }}, &buf));
    try t.expectEqualStrings("-3", try de.format(@as(loc.Id, 2), &.{.{ .int = -3 }}, &buf));
    // A specifier on a string or bool leaves it as is.
    try t.expectEqualStrings("x / x", try de.format(@as(loc.Id, 1), &.{.{ .string = "x" }}, &buf));
    try t.expectEqualStrings("true / true", try de.format(@as(loc.Id, 1), &.{.{ .bool = true }}, &buf));
    // An escaped brace is text, and a bad specifier is not an argument.
    try t.expectEqualStrings("{0:P} and {0:Q}", try de.format(@as(loc.Id, 3), &.{.{ .float = 1 }}, &buf));
    var tiny: [6]u8 = undefined;
    try t.expectError(error.NoSpaceLeft, de.format(@as(loc.Id, 0), &args, &tiny));
}

test "textArgs gives finished strings per index" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var de = try loc.Catalog.load(try numbered(arena.allocator(), "de-DE", de_numbers));
    var out: loc.TextArgs = undefined;
    var buf: [64]u8 = undefined;
    try de.textArgs(@as(loc.Id, 0), &.{ .{ .float = 0.255 }, .{ .float = 12345.6 }, .{ .int = 7 }, .{ .int = 7 } }, &out, &buf);
    try t.expectEqualStrings("25,5 %", out[0].?);
    try t.expectEqualStrings("12.345,6", out[1].?);
    try t.expectEqualStrings("007", out[2].?);
    try t.expectEqualStrings("9", out[3].?);
    try t.expect(out[4] == null);
    try de.textArgs(@as(loc.Id, 2), &.{.{ .float = 0.5 }}, &out, &buf);
    try t.expectEqualStrings("0.5", out[0].?);
    try t.expect(out[1] == null);
    var tiny: [4]u8 = undefined;
    try t.expectError(error.NoSpaceLeft, de.textArgs(@as(loc.Id, 0), &.{ .{ .float = 0.255 }, .{ .float = 1 } }, &out, &tiny));
}

test "the number symbols are stored in the blob; the defaults take no space" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try numbered(a, "en", .{});
    try t.expectEqual(@as(u32, 0), loc.layout.rd32(plain, loc.layout.h.numbers_off));
    try t.expectEqual(@as(u32, 0), loc.layout.rd32(plain, loc.layout.h.numbers_len));
    const c = try loc.Catalog.load(plain);
    try t.expect(c.numberSymbols().isDefault());
    const blob = try numbered(a, "de-DE", de_numbers);
    try t.expect(loc.layout.rd32(blob, loc.layout.h.numbers_len) != 0);
    var loaded = try loc.Catalog.load(blob);
    try t.expect(loaded.verify());
    try t.expectEqualStrings("{} %", loaded.numberSymbols().percent);
    // Equal symbols bake to equal bytes.
    try t.expectEqualSlices(u8, blob, try numbered(a, "de-DE", de_numbers));
    // Invalid symbols are refused by the writer, and a damaged blob by the reader.
    try t.expectError(error.BadNumberSymbols, numbered(a, "x", .{ .percent = "%" }));
    const damaged = try a.dupe(u8, blob);
    const at = loc.layout.rd32(damaged, loc.layout.h.pool_off) + loc.layout.rd32(damaged, loc.layout.h.numbers_off);
    damaged[at + 1] = 'x'; // the field separator after the decimal
    try t.expectError(error.CorruptData, loc.Catalog.load(damaged));
}

test "the numbers header flag marks blobs an older reader cannot show correctly" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flag = loc.layout.HeaderFlags.numbers;
    const flags = struct {
        fn of(blob: []const u8) u16 {
            return loc.layout.rd16(blob, loc.layout.h.flags);
        }
    }.of;
    const plain_entries: []const loc.Builder.EntrySpec = &.{.{ .key = "a", .markup = "Gain {0} <b>{1}</b>" }};
    const no_specs = try Builder.build(a, .{ .locale = "en", .source_locale = "en", .tables = &.{.{ .name = "N", .entries = plain_entries }} });
    try t.expectEqual(@as(u16, 0), flags(no_specs) & flag);
    // Non-default symbols alone set it, and so does a specifier alone, and a missing entry's fallback text counts.
    const symbols_only = try Builder.build(a, .{ .locale = "de", .source_locale = "en", .numbers = de_numbers, .tables = &.{.{ .name = "N", .entries = plain_entries }} });
    try t.expectEqual(flag, flags(symbols_only) & flag);
    const spec_only = try numbered(a, "en", .{});
    try t.expectEqual(flag, flags(spec_only) & flag);
    const missing_spec = try Builder.build(a, .{ .locale = "de", .source_locale = "en", .tables = &.{.{ .name = "N", .entries = &.{.{ .key = "a", .markup = "{0:P}", .missing = true }} }} });
    try t.expectEqual(flag, flags(missing_spec) & flag);
    // An escaped brace is not a slot.
    const escaped = try Builder.build(a, .{ .locale = "en", .source_locale = "en", .tables = &.{.{ .name = "N", .entries = &.{.{ .key = "a", .markup = "\\{0:P}" }} }} });
    try t.expectEqual(@as(u16, 0), flags(escaped) & flag);
    // A reader that knows the flag loads them all.
    _ = try loc.Catalog.load(spec_only);
    _ = try loc.Catalog.load(symbols_only);
    // A bad number-symbol offset with no length is corrupt.
    const damaged = try a.dupe(u8, no_specs);
    loc.layout.wr32(damaged, loc.layout.h.numbers_off, 8);
    try t.expectError(error.CorruptData, loc.Catalog.load(damaged));
}

test "textArgs refuses more than ten arguments" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var c = try loc.Catalog.load(try numbered(arena.allocator(), "en", .{}));
    var out: loc.TextArgs = undefined;
    var buf: [64]u8 = undefined;
    const many: [11]loc.Arg = @splat(.{ .int = 1 });
    try t.expectError(error.MissingArgument, c.textArgs(c.find("N.plain").?, &many, &out, &buf));
}

const Form = Builder.FormSpec;

const english: loc.plural.Rules = .{ .one = "i = 1 and v = 0" };
const russian: loc.plural.Rules = .{
    .one = "v = 0 and i % 10 = 1 and i % 100 != 11",
    .few = "v = 0 and i % 10 = 2..4 and i % 100 != 12..14",
    .many = "v = 0 and i % 10 = 0 or v = 0 and i % 10 = 5..9 or v = 0 and i % 100 = 11..14",
};

fn pluralBlob(a: std.mem.Allocator, rules: loc.plural.Rules, forms: []const Form) ![]u8 {
    return Builder.build(a, .{
        .locale = "xx",
        .source_locale = "en",
        .plural_rules = rules,
        .tables = &.{.{ .name = "P", .entries = &.{
            .{ .key = "plain", .markup = "Hello" },
            .{ .key = "apples", .markup = forms[forms.len - 1].markup, .plural = .{ .forms = forms } },
        } }},
    });
}

test "plural entries pick the form their count argument selects" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var en = try loc.Catalog.load(try pluralBlob(a, english, &.{
        .{ .category = .one, .markup = "One <b>apple</b>" },
        .{ .category = .other, .markup = "{0} apples" },
    }));
    try t.expectEqual(loc.layout.version_plurals, loc.layout.rd16(en.blob, loc.layout.h.version));
    try t.expect(en.verify());
    const apples = en.find("P.apples").?;
    const plain = en.find("P.plain").?;
    try t.expect(en.isPlural(apples) and !en.isPlural(plain));
    try t.expectEqual(@as(?u8, 0), en.countArg(apples));
    try t.expectEqual(@as(?u8, null), en.countArg(plain));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("One apple", try en.format(apples, &.{.{ .int = 1 }}, &buf));
    try t.expectEqualStrings("0 apples", try en.format(apples, &.{.{ .int = 0 }}, &buf));
    try t.expectEqualStrings("5 apples", try en.format(apples, &.{.{ .int = 5 }}, &buf));
    try t.expectEqualStrings("One apple", try en.format(apples, &.{.{ .float = 1 }}, &buf));
    try t.expectEqualStrings("1.5 apples", try en.format(apples, &.{.{ .float = 1.5 }}, &buf));
    // A count that is not a number selects `other`.
    try t.expectEqualStrings("x apples", try en.format(apples, &.{.{ .string = "x" }}, &buf));
    // `text` and `plain` show the `other` form; `pluralText` picks one, and an entry that is not plural has one text.
    try t.expectEqualStrings("{0} apples", en.text(apples));
    try t.expectEqualStrings("One apple", en.pluralText(apples, .{ .int = 1 }));
    try t.expectEqualStrings("{0} apples", en.pluralText(apples, .{ .int = 2 }));
    try t.expectEqualStrings("One <b>apple</b>", en.pluralMarkup(apples, .one));
    try t.expectEqualStrings("{0} apples", en.pluralMarkup(apples, .few)); // a category English does not have
    try t.expectEqualStrings("Hello", en.pluralText(plain, .{ .int = 1 }));
    try t.expectEqual(loc.Category.other, en.category(plain, .{ .int = 1 }));
    try t.expectEqual(loc.Category.one, en.category(apples, .{ .int = 1 }));
    // The count is the entry's own argument, not always {0}, and a form may leave it out.
    var left_cat = try loc.Catalog.load(try Builder.build(a, .{ .locale = "en", .source_locale = "en", .plural_rules = english, .tables = &.{.{ .name = "P", .entries = &.{
        .{ .key = "left", .markup = "{1} left of {0}", .plural = .{ .count_arg = 1, .forms = &.{
            .{ .category = .one, .markup = "Last of {0}" },
            .{ .category = .other, .markup = "{1} left of {0}" },
        } } },
    } }} }));
    const left = left_cat.find("P.left").?;
    try t.expectEqualStrings("Last of x", try left_cat.format(left, &.{ .{ .string = "x" }, .{ .int = 1 } }, &buf));
    try t.expectEqualStrings("3 left of x", try left_cat.format(left, &.{ .{ .string = "x" }, .{ .int = 3 } }, &buf));
    // The entry's argument mask is the union of its forms.
    try t.expectEqual(@as(u16, 0b11), left_cat.argMask(left));
    // `textArgs` formats the arguments with the selected form's specifiers.
    var args: loc.TextArgs = undefined;
    try en.textArgs(apples, &.{.{ .int = 1 }}, &args, &buf);
    try t.expectEqualStrings("1", args[0].?);
}

test "a count shown with a specifier is judged as shown" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var en = try loc.Catalog.load(try pluralBlob(arena.allocator(), english, &.{
        .{ .category = .one, .markup = "{0:F1} apple" },
        .{ .category = .other, .markup = "{0:F1} apples" },
    }));
    const apples = en.find("P.apples").?;
    var buf: [64]u8 = undefined;
    // `other`'s `F1` says the count is shown with one fraction digit, so 1 is "1.0" and English calls that `other`.
    try t.expectEqualStrings("1.0 apples", try en.format(apples, &.{.{ .int = 1 }}, &buf));
    try t.expectEqualStrings("1.0 apples", try en.format(apples, &.{.{ .float = 1 }}, &buf));
}

test "a language with more categories and one with only other" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ru = try loc.Catalog.load(try pluralBlob(a, russian, &.{
        .{ .category = .one, .markup = "{0} jabloko" },
        .{ .category = .few, .markup = "{0} jabloka" },
        .{ .category = .many, .markup = "{0} jablok" },
        .{ .category = .other, .markup = "{0} jabloka*" },
    }));
    const apples = ru.find("P.apples").?;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("21 jabloko", try ru.format(apples, &.{.{ .int = 21 }}, &buf));
    try t.expectEqualStrings("23 jabloka", try ru.format(apples, &.{.{ .int = 23 }}, &buf));
    try t.expectEqualStrings("11 jablok", try ru.format(apples, &.{.{ .int = 11 }}, &buf));
    try t.expectEqualStrings("1.5 jabloka*", try ru.format(apples, &.{.{ .float = 1.5 }}, &buf));
    try t.expectEqual(@as(u8, 0b111010), ru.pluralRules().mask());
    var ja = try loc.Catalog.load(try pluralBlob(a, .{}, &.{.{ .category = .other, .markup = "{0}個" }}));
    try t.expectEqualStrings("1個", try ja.format(ja.find("P.apples").?, &.{.{ .int = 1 }}, &buf));
    try t.expectEqual(loc.Category.other, ja.category(ja.find("P.apples").?, .{ .int = 1 }));
}

test "a missing form is flagged and shows its fallback" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ru = try loc.Catalog.load(try Builder.build(arena.allocator(), .{
        .locale = "ru",
        .source_locale = "en",
        .plural_rules = russian,
        .tables = &.{.{ .name = "P", .entries = &.{.{ .key = "apples", .markup = "{0} jablok", .missing = true, .plural = .{ .forms = &.{
            .{ .category = .one, .markup = "{0} jabloko" },
            .{ .category = .few, .markup = "{0} jablok", .missing = true },
            .{ .category = .many, .markup = "{0} jablok" },
            .{ .category = .other, .markup = "{0} jablok" },
        } } }} }},
    }));
    try t.expect(ru.isMissing(ru.find("P.apples").?));
    try t.expectEqual(@as(u32, 1), ru.missingCount());
}

test "the baker's mistakes are refused by the builder" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one_other = [_]Form{ .{ .category = .one, .markup = "a" }, .{ .category = .other, .markup = "b" } };
    // Forms that are not the rules' categories, out of order, repeated, or with a rule that does not parse.
    try t.expectError(error.BadPlural, pluralBlob(a, .{}, &one_other));
    try t.expectError(error.BadPlural, pluralBlob(a, english, &.{ .{ .category = .other, .markup = "b" }, .{ .category = .one, .markup = "a" } }));
    try t.expectError(error.BadPlural, pluralBlob(a, .{ .one = "i =" }, &one_other));
}

test "plural blobs load, and damaged ones never read out of bounds" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try pluralBlob(a, russian, &.{
        .{ .category = .one, .markup = "{0} jabloko" },
        .{ .category = .few, .markup = "{0} jabloka" },
        .{ .category = .many, .markup = "{0} jablok" },
        .{ .category = .other, .markup = "{0} jabloka*" },
    });
    // Version 1 has no variants section: a v1 reader's gate holds for a blob that claims one.
    const as_v1 = try a.dupe(u8, good);
    loc.layout.wr16(as_v1, loc.layout.h.version, 1);
    try t.expectError(error.UnsupportedVariants, loc.Catalog.load(as_v1));
    // The record header's reserved bytes must be zero.
    const reserved = try a.dupe(u8, good);
    reserved[loc.layout.rd32(good, loc.layout.h.variants_off) + loc.layout.variants_prefix_size + 1] = 1;
    try t.expectError(error.CorruptData, loc.Catalog.load(reserved));
    // A record offset that points nowhere, or a rule that does not parse: flip every byte in turn.
    const probe = try a.dupe(u8, good);
    for (0..probe.len) |i| {
        const old = probe[i];
        probe[i] = old ^ 0xff;
        if (loc.Catalog.load(probe)) |loaded| {
            var cat = loaded;
            var buf: [64]u8 = undefined;
            var id: loc.Id = 0;
            while (id < cat.entryCount()) : (id += 1) {
                _ = cat.plain(id);
                _ = cat.pluralMarkup(id, .few);
                _ = cat.countArg(id);
                _ = cat.format(id, &.{ .{ .int = 3 }, .{ .int = 4 } }, &buf) catch {};
            }
        } else |_| {}
        probe[i] = old;
    }
}

test "a catalog without plurals is still version 1 with no variants section" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blob = try sample(arena.allocator(), "en", false);
    try t.expectEqual(@as(u16, 1), loc.layout.rd16(blob, loc.layout.h.version));
    try t.expectEqual(@as(u32, 0), loc.layout.rd32(blob, loc.layout.h.variants_off));
    const c = try loc.Catalog.load(blob);
    try t.expect(!c.isPlural(0));
    try t.expectEqual(loc.Category.other, c.category(0, .{ .int = 1 }));
}
