//! Compiles the module the baker generated from the fixture and checks it against the blobs baked with it.

const std = @import("std");
const loc = @import("gk_loc");
const baked = @import("baked");
const baked_key = @import("baked_key");
const t = std.testing;

const en_blob = @embedFile("blob_en");
const vi_blob = @embedFile("blob_vi");
const ja_blob = @embedFile("blob_ja");
const pseudo_blob = @embedFile("blob_pseudo");
const key_vi_blob = @embedFile("blob_key_vi");

test "keys are comptime enums that resolve through the catalog" {
    var vi = try baked.load(vi_blob);
    try t.expectEqualStrings("Ch\u{1a1}i", vi.text(baked.UI.play));
    var en = try baked.load(en_blob);
    try t.expectEqualStrings("Play", en.text(baked.UI.play));
    try t.expectEqualStrings("Deal {0} damage in {1} times.", en.plain(en.idOf(baked.Combat.damage)));
    try t.expectEqual(@as(u32, 15), baked.entry_count);
    try t.expectEqualStrings("en", baked.source_locale);
}

test "typed accessors format arguments" {
    var vi = try baked.load(vi_blob);
    var buf: [128]u8 = undefined;
    const text = try baked.fmt.Combat.damage(&vi, &buf, 10.5, 3);
    try t.expectEqualStrings("G\u{e2}y 10.5 s\u{e1}t th\u{1b0}\u{1a1}ng trong 3 l\u{1ea7}n.", text);
    var ja = try baked.load(ja_blob);
    const reordered = try baked.fmt.Combat.damage(&ja, &buf, 10, 3);
    try t.expect(std.mem.startsWith(u8, reordered, "3"));
}

test "text args fill setTextArgs slots" {
    var vi = try baked.load(vi_blob);
    var args: loc.TextArgs = @splat(null);
    var buf: [64]u8 = undefined;
    try baked.text_args.Combat.summary(&vi, &args, &buf, "Mai", 3, 10.5, true);
    try t.expectEqualStrings("Mai", args[0].?);
    try t.expectEqualStrings("3", args[1].?);
    try t.expectEqualStrings("10.5", args[2].?);
    try t.expectEqualStrings("true", args[3].?);
    try t.expect(args[4] == null);
}

test "specifiers format through the typed accessors with the catalog's symbols" {
    var buf: [128]u8 = undefined;
    var en = try baked.load(en_blob);
    try t.expectEqualStrings("Bonus 25.5% on 12,345.6 gold (rank 007)", try baked.fmt.Combat.bonus(&en, &buf, 0.255, 12345.6, 7));
    var vi = try baked.load(vi_blob);
    try t.expectEqualStrings("Th\u{1b0}\u{1edf}ng 25,5% cho 12.345,6 v\u{e0}ng (h\u{1ea1}ng 007)", try baked.fmt.Combat.bonus(&vi, &buf, 0.255, 12345.6, 7));
    // `text_args` hands `setTextArgs` finished strings, one per index, each with its own specifier.
    var args: loc.TextArgs = @splat(null);
    try baked.text_args.Combat.bonus(&vi, &args, &buf, 0.255, 12345.6, 7);
    try t.expectEqualStrings("25,5%", args[0].?);
    try t.expectEqualStrings("12.345,6", args[1].?);
    try t.expectEqualStrings("007", args[2].?);
    try t.expect(args[3] == null);
    try baked.text_args.Combat.bonus(&en, &args, &buf, -0.5, 0, -7);
    try t.expectEqualStrings("-50%", args[0].?);
    try t.expectEqualStrings("0.0", args[1].?);
    try t.expectEqualStrings("-007", args[2].?);
    // The pseudo locale's distinct symbols make a number nobody localized stand out.
    var pseudo = try baked.load(pseudo_blob);
    try baked.text_args.Combat.bonus(&pseudo, &args, &buf, 0.255, 12345.6, 7);
    try t.expectEqualStrings("%25\u{b7}5%", args[0].?);
    try t.expectEqualStrings("12\u{a6}345\u{b7}6", args[1].?);
}

test "locale list and schema" {
    try t.expectEqual(@as(usize, 4), baked.locales.len);
    try t.expectEqual(@as(?usize, 1), baked.localeIndex("vi-VN"));
    try t.expectEqual(@as(?usize, null), baked.localeIndex("xx"));
    try t.expect(baked.locales[3].pseudo);
    _ = try baked.load(pseudo_blob);
    // Blobs baked with other options still match the key enums: the schema is tables and keys only.
    _ = try baked_key.load(key_vi_blob);
    try t.expectEqual(baked.schema_hash, baked_key.schema_hash);
    var kv = try baked_key.load(key_vi_blob);
    try t.expectEqualStrings("#UI.settings", kv.text(baked_key.UI.settings));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const other = try loc.Builder.build(arena.allocator(), .{
        .locale = "en",
        .source_locale = "en",
        .tables = &.{.{ .name = "UI", .entries = &.{.{ .key = "play", .markup = "Play" }} }},
    });
    try t.expectError(error.SchemaMismatch, baked.load(other));
}

const clash = @import("clash");
const clash_vi_blob = @embedFile("blob_clash_vi");

test "tables and keys named like generated locals compile and resolve" {
    var vi = try clash.load(clash_vi_blob);
    try t.expectEqualStrings("code vi", vi.text(clash.code.x));
    try t.expectEqualStrings("blob vi", vi.text(clash.blob.x));
    try t.expectEqualStrings("catalog vi", vi.text(clash.catalog.x));
    try t.expectEqualStrings("i vi", vi.text(clash.i.x));
    try t.expectEqualStrings("l vi", vi.text(clash.l.x));
    try t.expectEqualStrings("Don gian", vi.text(clash.UI.plain));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Cap 7", try clash.fmt.UI.loc(&vi, &buf, 7));
    try t.expectEqualStrings("Chao you", try clash.fmt.UI.buf(&vi, &buf, "you"));
    var args: loc.TextArgs = @splat(null);
    try clash.text_args.UI.catalog(&vi, &args, &buf, 0.5);
    try t.expectEqual(@as(?usize, 0), clash.localeIndex("en"));
}

const shop = @import("baked_plural");

test "plural keys: one enum member, a typed accessor that picks the form, and the category" {
    var en = try shop.load(@embedFile("blob_plural_en"));
    var ru = try shop.load(@embedFile("blob_plural_ru"));
    var ja = try shop.load(@embedFile("blob_plural_ja"));
    var buf: [64]u8 = undefined;
    // A plural key is one entry, whatever the number of rows in the sheet.
    try t.expectEqual(@as(u32, 3), shop.entry_count);
    try t.expectEqualStrings("{0} apples", en.text(shop.Shop.apples));
    try t.expectEqualStrings("1 apple", try shop.fmt.Shop.apples(&en, &buf, 1));
    try t.expectEqualStrings("0 apples", try shop.fmt.Shop.apples(&en, &buf, 0));
    try t.expectEqualStrings("21 \u{44f}\u{431}\u{43b}\u{43e}\u{43a}\u{43e}", try shop.fmt.Shop.apples(&ru, &buf, 21));
    try t.expectEqualStrings("3 \u{44f}\u{431}\u{43b}\u{43e}\u{43a}\u{430}", try shop.fmt.Shop.apples(&ru, &buf, 3));
    try t.expectEqualStrings("5 \u{44f}\u{431}\u{43b}\u{43e}\u{43a}", try shop.fmt.Shop.apples(&ru, &buf, 5));
    try t.expectEqualStrings("5\u{500b}\u{306e}\u{308a}\u{3093}\u{3054}", try shop.fmt.Shop.apples(&ja, &buf, 5));
    // The count of `left` is argument 1, a float, and the `one` form leaves it out.
    try t.expectEqualStrings("Last {0}", en.pluralPlain(en.find("Shop.left").?, .one));
    try t.expectEqualStrings("2 sword left", try shop.fmt.Shop.left(&en, &buf, "sword", 2));
    try t.expectEqualStrings("Last sword", try shop.fmt.Shop.left(&en, &buf, "sword", 1));
    // `text_args` fills the arguments and returns the form for `setTextArgsForm`.
    var args: loc.TextArgs = @splat(null);
    try t.expectEqual(loc.Category.few, try shop.text_args.Shop.apples(&ru, &args, &buf, 23));
    try t.expectEqualStrings("23", args[0].?);
    try t.expectEqual(loc.Category.one, try shop.text_args.Shop.apples(&en, &args, &buf, 1));
    try t.expectEqual(loc.Category.other, try shop.text_args.Shop.apples(&ja, &args, &buf, 1));
    // The Russian `many` form of `left` has no translation: it shows the Russian `other`, and the entry is missing.
    try t.expect(ru.isMissing(ru.find("Shop.left").?));
    try t.expect(!ru.isMissing(ru.find("Shop.apples").?));
    try t.expectEqualStrings(ru.pluralPlain(ru.find("Shop.left").?, .other), ru.pluralPlain(ru.find("Shop.left").?, .many));
    try t.expect(ru.pluralRules().mask() & (1 << @intFromEnum(loc.Category.few)) != 0);
}
