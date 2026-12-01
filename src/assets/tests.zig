const std = @import("std");
const assets = @import("root.zig");
const Pack = assets.Pack;
const Kind = assets.Kind;

/// The v1 fixture. Regenerate only with a format version bump: it is the byte-level contract.
pub const fixture_entries = [_]assets.NewEntry{
    .{ .id = assets.idOfPath("textures/hero.png"), .kind = .texture, .payload = "GKTX-not-real-but-opaque-here" },
    .{ .id = assets.idOfPath("audio/click.ogg"), .kind = .audio, .flags = assets.flag_stream, .payload = "OggS" },
    .{ .id = assets.idOfPath("config/empty.raw"), .kind = .raw, .payload = "" },
    .{ .id = assets.subId(assets.idOfPath("sprites/horde.sprites"), "x"), .kind = .sprite_page, .flags = assets.flag_astc, .payload = &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17 } },
};

const fixture_array align(assets.alignment) = @embedFile("testdata/v1.gkpack").*;
const fixture: []const u8 = &fixture_array;

test "builder output equals the committed v1 fixture byte for byte" {
    const out = try assets.build(std.testing.allocator, &fixture_entries);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, fixture, out);
}

test "the fixture parses and every entry is found by id" {
    const pack = try Pack.parse(fixture);
    try pack.verify();
    try std.testing.expectEqual(@as(u32, fixture_entries.len), pack.len());
    for (fixture_entries) |e| {
        const a = pack.find(e.id).?;
        try std.testing.expectEqual(e.kind, a.kind);
        try std.testing.expectEqual(e.flags, a.flags);
        try std.testing.expectEqualSlices(u8, e.payload, a.payload);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(a.payload.ptr) % assets.alignment);
    }
    try std.testing.expect(pack.find(assets.idOfPath("nope")) == null);
    try std.testing.expect(pack.findKind(assets.idOfPath("audio/click.ogg"), .texture) == null);
    // sorted ids
    var prev: ?assets.Id = null;
    var i: u32 = 0;
    while (i < pack.len()) : (i += 1) {
        const id = pack.at(i).id;
        if (prev) |p| try std.testing.expect(id > p);
        prev = id;
    }
}

test "ids are fixed: golden values" {
    try std.testing.expectEqual(@as(u64, std.hash.XxHash3.hash(0, "textures/hero.png")), assets.idOfPath("textures/hero.png"));
    try std.testing.expect(assets.pageId(7, 0, false) != assets.pageId(7, 0, true));
    try std.testing.expect(assets.pageId(7, 0, false) != assets.pageId(8, 0, false));
    try std.testing.expectEqual(assets.pageId(7, 3, true), assets.subId(7, "page-3.astc"));
}

test "empty pack" {
    const out = try assets.build(std.testing.allocator, &.{});
    defer std.testing.allocator.free(out);
    const pack = try Pack.parse(out);
    try std.testing.expectEqual(@as(u32, 0), pack.len());
    try std.testing.expect(pack.find(1) == null);
    try std.testing.expectEqual(@as(usize, assets.header_size), out.len);
}

test "duplicate ids are a build error" {
    try std.testing.expectError(error.DuplicateId, assets.build(std.testing.allocator, &.{
        .{ .id = 1, .kind = .raw, .payload = "a" },
        .{ .id = 1, .kind = .raw, .payload = "b" },
    }));
}

test "input order does not change the output" {
    var reversed: [fixture_entries.len]assets.NewEntry = undefined;
    for (&reversed, 0..) |*r, i| r.* = fixture_entries[fixture_entries.len - 1 - i];
    const a = try assets.build(std.testing.allocator, &reversed);
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualSlices(u8, fixture, a);
}

test "lookup allocates nothing" {
    // find, at and verify take no allocator; this test fails to compile if that changes.
    const pack = try Pack.parse(fixture);
    for (fixture_entries) |e| try std.testing.expect(pack.find(e.id) != null);
}

fn parseCopy(bytes: []const u8) anyerror!void {
    const copy = std.testing.allocator.alignedAlloc(u8, .fromByteUnits(assets.alignment), bytes.len) catch return;
    defer std.testing.allocator.free(copy);
    @memcpy(copy, bytes);
    const pack = try Pack.parse(copy);
    // A pack that parses must be fully readable: no entry may reach outside the bytes.
    var i: u32 = 0;
    while (i < pack.len()) : (i += 1) {
        const a = pack.at(i);
        const start = @intFromPtr(a.payload.ptr) - @intFromPtr(copy.ptr);
        try std.testing.expect(start + a.payload.len <= copy.len);
        _ = pack.find(a.id);
    }
    pack.verify() catch {};
}

test "every truncation is an error" {
    var n: usize = 0;
    while (n < fixture.len) : (n += 1) {
        try std.testing.expectError(if (n < assets.header_size) error.CorruptData else error.BadSize, parseCopy(fixture[0..n]));
    }
}

test "every single-bit flip is an error or still safe to read" {
    const copy = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(assets.alignment), fixture.len);
    defer std.testing.allocator.free(copy);
    var rejected: usize = 0;
    for (0..fixture.len) |byte| for (0..8) |bit| {
        @memcpy(copy, fixture);
        copy[byte] ^= @as(u8, 1) << @intCast(bit);
        parseCopy(copy) catch {
            rejected += 1;
        };
    };
    // Header, table and padding-free regions are all checked; only payload bytes may flip silently (verify catches them).
    try std.testing.expect(rejected > 0);
}

test "payload bit flips are caught by verify" {
    const pack0 = try Pack.parse(fixture);
    const hero = pack0.find(assets.idOfPath("textures/hero.png")).?;
    const copy = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(assets.alignment), fixture.len);
    defer std.testing.allocator.free(copy);
    @memcpy(copy, fixture);
    const at = @intFromPtr(hero.payload.ptr) - @intFromPtr(fixture.ptr);
    copy[at] ^= 1;
    const pack = try Pack.parse(copy);
    try std.testing.expectError(error.ContentHashMismatch, pack.verify());
}

test "hostile tables: huge offsets and sizes, overlap, misalignment, unknown kind" {
    const base = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(assets.alignment), fixture.len);
    defer std.testing.allocator.free(base);
    const Mutate = struct {
        fn run(buf: []u8, entry: usize, field_offset: usize, comptime T: type, value: T) !void {
            std.mem.writeInt(T, buf[assets.header_size + entry * assets.entry_size + field_offset ..][0..@sizeOf(T)], value, .little);
            // Re-seal the table hash so only the field under test is wrong.
            const count = std.mem.readInt(u32, buf[8..12], .little);
            const table = buf[assets.header_size..][0 .. count * assets.entry_size];
            std.mem.writeInt(u64, buf[24..32], std.hash.XxHash3.hash(0, table), .little);
        }
    };
    const cases = .{
        .{ 8, u64, @as(u64, std.math.maxInt(u64) - 15), error.BadRange }, // offset near overflow (aligned)
        .{ 8, u64, @as(u64, 1), error.BadOffset }, // misaligned
        .{ 8, u64, @as(u64, 0), error.BadOffset }, // inside the table
        .{ 16, u64, @as(u64, std.math.maxInt(u64)), error.BadRange }, // size overflows
        .{ 32, u8, @as(u8, 99), error.UnknownKind },
        .{ 34, u16, @as(u16, 1), error.BadReserved },
    };
    inline for (cases) |c| {
        @memcpy(base, fixture);
        try Mutate.run(base, 1, c[0], c[1], c[2]);
        try std.testing.expectError(c[3], Pack.parse(base));
    }
    // Overlap: point entry 2's offset back at entry 1's payload.
    @memcpy(base, fixture);
    const first = std.mem.readInt(u64, base[assets.header_size + 8 ..][0..8], .little);
    try Mutate.run(base, 1, 8, u64, first);
    try std.testing.expectError(error.BadOffset, Pack.parse(base));
    // Unsorted ids.
    @memcpy(base, fixture);
    const id0 = std.mem.readInt(u64, base[assets.header_size..][0..8], .little);
    try Mutate.run(base, 1, 0, u64, id0);
    try std.testing.expectError(error.UnsortedIds, Pack.parse(base));
    // Absurd count.
    @memcpy(base, fixture);
    std.mem.writeInt(u32, base[8..12], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.CorruptData, Pack.parse(base));
    // Misaligned base.
    const shifted = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(assets.alignment), fixture.len + 16);
    defer std.testing.allocator.free(shifted);
    @memcpy(shifted[1..][0..fixture.len], fixture);
    try std.testing.expectError(error.Misaligned, Pack.parse(shifted[1..][0..fixture.len]));
    // Wrong magic, wrong version.
    @memcpy(base, fixture);
    base[0] = 'X';
    try std.testing.expectError(error.CorruptData, Pack.parse(base));
    @memcpy(base, fixture);
    base[4] = 2;
    try std.testing.expectError(error.VersionMismatch, Pack.parse(base));
}

test "kinds are stable" {
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(Kind.texture));
    try std.testing.expectEqual(@as(u8, 13), @intFromEnum(Kind.raw));
    try std.testing.expectEqual(@as(u8, 14), @intFromEnum(Kind.mesh));
    try std.testing.expectEqual(@as(u8, 15), @intFromEnum(Kind.anim3d));
    try std.testing.expect(assets.anim3dId(1) != 1 and assets.anim3dId(1) == assets.subId(1, "anim3d"));
    try std.testing.expectEqual(@as(u8, 16), @intFromEnum(Kind.vat));
    try std.testing.expectEqual(@as(u8, 17), @intFromEnum(Kind.glyph_atlas));
    try std.testing.expect(assets.vatId(1) != 1 and assets.vatId(1) == assets.subId(1, "vat") and assets.vatId(1) != assets.anim3dId(1));
}

test "entry offsets are computed in usize" {
    // 107,374,183 entries of 40 bytes overflow a u32 product; the offset math must not.
    const last: u32 = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(usize, assets.header_size) + @as(usize, last) * assets.entry_size, assets.entryOffset(last));
    try std.testing.expect(assets.entryOffset(last) > std.math.maxInt(u32));
}

test "diff reports added, removed and changed ids by content hash, kind and flags" {
    const a = std.testing.allocator;
    const hero = assets.idOfPath("hero.png");
    const click = assets.idOfPath("click.ogg");
    const gone = assets.idOfPath("gone.raw");
    const fresh = assets.idOfPath("fresh.raw");
    const same = assets.idOfPath("same.raw");
    const old_bytes = try assets.build(a, &.{
        .{ .id = hero, .kind = .texture, .payload = "AAAA" },
        .{ .id = click, .kind = .audio, .payload = "OggS" },
        .{ .id = gone, .kind = .raw, .payload = "x" },
        .{ .id = same, .kind = .raw, .payload = "same" },
    });
    defer a.free(old_bytes);
    const new_bytes = try assets.build(a, &.{
        .{ .id = hero, .kind = .texture, .payload = "BBBB" }, // content changed
        .{ .id = click, .kind = .audio, .flags = assets.flag_stream, .payload = "OggS" }, // flags only
        .{ .id = fresh, .kind = .raw, .payload = "new" },
        .{ .id = same, .kind = .raw, .payload = "same" },
    });
    defer a.free(new_bytes);
    var out: std.ArrayList(assets.Change) = .empty;
    defer out.deinit(a);
    try assets.diff(a, try Pack.parse(old_bytes), try Pack.parse(new_bytes), &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
    var seen: [4]bool = @splat(false);
    for (out.items) |c| {
        if (c.id == hero) {
            try std.testing.expectEqual(assets.ChangeKind.changed, c.kind);
            seen[0] = true;
        } else if (c.id == click) {
            try std.testing.expectEqual(assets.ChangeKind.changed, c.kind);
            seen[1] = true;
        } else if (c.id == gone) {
            try std.testing.expectEqual(assets.ChangeKind.removed, c.kind);
            seen[2] = true;
        } else if (c.id == fresh) {
            try std.testing.expectEqual(assets.ChangeKind.added, c.kind);
            seen[3] = true;
        } else return error.UnexpectedChange;
    }
    for (seen) |s| try std.testing.expect(s);

    // Identical packs and a first load.
    out.clearRetainingCapacity();
    try assets.diff(a, try Pack.parse(old_bytes), try Pack.parse(old_bytes), &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try assets.diff(a, null, try Pack.parse(old_bytes), &out);
    try std.testing.expectEqual(@as(usize, 4), out.items.len);
}

test "glyphAtlasId is subId of the UI id and glyphs/<code>" {
    const ui = assets.idOfPath("ui/menu.ui");
    try std.testing.expectEqual(assets.subId(ui, "glyphs/ja"), assets.glyphAtlasId(ui, "ja"));
    try std.testing.expect(assets.glyphAtlasId(ui, "ja") != assets.glyphAtlasId(ui, "en"));
    // Any length, past every stack buffer.
    const code: [1000]u8 = @splat('x');
    const joined = "glyphs/".* ++ code;
    try std.testing.expectEqual(assets.subId(ui, &joined), assets.glyphAtlasId(ui, &code));
}
