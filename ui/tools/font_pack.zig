const std = @import("std");
const c = @import("text_native");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4 or args.len > 5) {
        std.debug.print("usage: ui-font-pack FONT STRINGS.txt OUTPUT.zst [FACE_INDEX]\n", .{});
        return error.InvalidArguments;
    }
    const a = init.gpa;
    const cwd = std.Io.Dir.cwd();
    const font = try cwd.readFileAlloc(init.io, args[1], a, .limited(128 << 20));
    defer a.free(font);
    const strings = try cwd.readFileAlloc(init.io, args[2], a, .limited(64 << 20));
    defer a.free(strings);
    const index = if (args.len == 5) try std.fmt.parseInt(u32, args[4], 10) else 0;
    const source = c.hb_blob_create(font.ptr, @intCast(font.len), c.HB_MEMORY_MODE_READONLY, null, null) orelse return error.OutOfMemory;
    defer c.hb_blob_destroy(source);
    if (index >= c.hb_face_count(source)) return error.InvalidFont;
    const face = c.hb_face_create(source, index) orelse return error.OutOfMemory;
    defer c.hb_face_destroy(face);
    if (!(hasTable(face, "glyf") or hasTable(face, "CFF ") or hasTable(face, "CFF2"))) return error.InvalidFont;
    for ([_]*const [4]u8{ "COLR", "CBDT", "sbix", "SVG " }) |table| {
        if (hasTable(face, table)) return error.ColorFont;
    }
    var family: [256]u8 = undefined;
    var family_len: c_uint = family.len;
    _ = c.hb_ot_name_get_utf8(face, c.HB_OT_NAME_ID_FONT_FAMILY, null, &family_len, &family);
    if (std.ascii.findIgnoreCase(family[0..family_len], "emoji") != null) return error.EmojiFont;

    const input = c.hb_subset_input_create_or_fail() orelse return error.OutOfMemory;
    defer c.hb_subset_input_destroy(input);
    const unicode = c.hb_subset_input_unicode_set(input);
    c.hb_set_add_range(unicode, 0x20, 0x7e);
    c.hb_set_add_range(unicode, 0xa0, 0x17f);
    c.hb_set_add_range(unicode, 0x1ea0, 0x1ef9);
    for ([_]u32{ 0x01a0, 0x01a1, 0x01af, 0x01b0, 0x0300, 0x0301, 0x0302, 0x0303, 0x0306, 0x0309, 0x031b, 0x0323, 0x2013, 0x2014, 0x2018, 0x2019, 0x201c, 0x201d, 0x2026, 0xfffd }) |cp|
        c.hb_set_add(unicode, cp);
    const view = try std.unicode.Utf8View.init(strings);
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| c.hb_set_add(unicode, cp);
    if (c.hb_set_allocation_successful(unicode) == 0) return error.OutOfMemory;

    const drop = c.hb_subset_input_set(input, c.HB_SUBSET_SETS_DROP_TABLE_TAG);
    for ([_]*const [4]u8{ "COLR", "CPAL", "CBDT", "CBLC", "sbix", "SVG ", "EBDT", "EBLC" }) |tag|
        c.hb_set_add(drop, std.mem.readInt(u32, tag, .big));
    if (c.hb_set_allocation_successful(drop) == 0) return error.OutOfMemory;
    const subset = c.hb_subset_or_fail(face, input) orelse return error.SubsetFailed;
    defer c.hb_face_destroy(subset);
    const blob = c.hb_face_reference_blob(subset) orelse return error.SubsetFailed;
    defer c.hb_blob_destroy(blob);
    var length: c_uint = 0;
    const bytes = c.hb_blob_get_data(blob, &length);
    if (length == 0) return error.SubsetFailed;
    const compressed = try a.alloc(u8, c.ZSTD_compressBound(length));
    defer a.free(compressed);
    const written = c.ZSTD_compress(compressed.ptr, compressed.len, bytes, length, 12);
    if (c.ZSTD_isError(written) != 0) return error.CompressionFailed;
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = compressed[0..written] });
    std.debug.print("{s}: {d} bytes original, {d} subset, {d} zstd\n", .{ args[1], font.len, length, written });
}

fn hasTable(face: *c.hb_face_t, tag: *const [4]u8) bool {
    const table = c.hb_face_reference_table(face, std.mem.readInt(u32, tag, .big));
    defer c.hb_blob_destroy(table);
    return c.hb_blob_get_length(table) > 0;
}
