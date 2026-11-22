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
    try t.expectEqual(@as(u32, 14), baked.entry_count);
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
    var args: loc.TextArgs = @splat(null);
    var buf: [64]u8 = undefined;
    try baked.text_args.Combat.summary(&args, &buf, "Mai", 3, 10.5, true);
    try t.expectEqualStrings("Mai", args[0].?);
    try t.expectEqualStrings("3", args[1].?);
    try t.expectEqualStrings("10.5", args[2].?);
    try t.expectEqualStrings("true", args[3].?);
    try t.expect(args[4] == null);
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
    try clash.text_args.UI.catalog(&args, &buf, 0.5);
    try t.expectEqual(@as(?usize, 0), clash.localeIndex("en"));
}
