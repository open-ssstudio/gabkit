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
    base[4] = 3;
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

// --- sealed entries (version 2) --------------------------------------------------------------------------------------

/// The published test key. It protects nothing: the v2 fixture is sealed with it so that anyone can read the format.
pub const test_key: assets.Key = .{ 0x47, 0x4b, 0x49, 0x54, 0x2d, 0x74, 0x65, 0x73, 0x74, 0x2d, 0x6b, 0x65, 0x79, 0x2d, 0x6e, 0x6f, 0x74, 0x2d, 0x61, 0x2d, 0x73, 0x65, 0x63, 0x72, 0x65, 0x74, 0x21, 0x21, 0x21, 0x21, 0x21, 0x21 };

pub const marker = "ECONOMY-MARKER-sword=100";

/// The v2 fixture. Regenerate only with a format version bump: it is the byte-level contract.
pub const sealed_entries = [_]assets.NewEntry{
    .{ .id = assets.idOfPath("textures/hero.png"), .kind = .texture, .payload = "GKTX-open" },
    .{ .id = assets.idOfPath("economy/prices.table.json"), .kind = .config_table, .flags = 0, .payload = marker ++ " and more table bytes", .seal = true },
    .{ .id = assets.idOfPath("economy/drops.table.json"), .kind = .config_table, .payload = "DROPS-MARKER-rate=0.25 and more", .seal = true },
    .{ .id = assets.idOfPath("config/empty.raw"), .kind = .raw, .payload = "", .seal = true },
};

const sealed_fixture_array align(assets.alignment) = @embedFile("testdata/v2-sealed.gkpack").*;
const sealed_fixture: []const u8 = &sealed_fixture_array;

fn alignedCopy(a: std.mem.Allocator, bytes: []const u8) ![]align(assets.alignment) u8 {
    const copy = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), bytes.len);
    @memcpy(copy, bytes);
    return copy;
}

test "builder output equals the committed v2 fixture byte for byte" {
    const out = try assets.buildSealed(std.testing.allocator, &sealed_entries, &test_key);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, sealed_fixture, out);
    try std.testing.expectEqual(assets.sealed_format_version, std.mem.readInt(u16, out[4..6], .little));
}

test "a sealed pack reads empty until unsealed, then returns the exact bytes" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    var pack = try Pack.parse(bytes);
    try pack.verify();
    try std.testing.expect(pack.has_sealed);

    for (sealed_entries) |e| {
        const got = pack.find(e.id).?;
        try std.testing.expectEqual(e.seal, got.sealed);
        try std.testing.expectEqual(e.kind, got.kind);
        try std.testing.expectEqual(e.seal, got.locked);
        if (e.seal) {
            try std.testing.expectEqual(@as(usize, 0), got.payload.len);
            try std.testing.expectError(error.Sealed, pack.get(e.id, e.kind));
            try std.testing.expectError(error.NotSealed, pack.findSealed(e.id));
            try std.testing.expectEqual(e.payload.len, pack.plainLen(e.id).?);
        } else {
            try std.testing.expectEqualSlices(u8, e.payload, got.payload);
            try std.testing.expectEqualSlices(u8, e.payload, (try pack.get(e.id, e.kind)).payload);
            try std.testing.expectError(error.NotSealed, pack.findSealed(e.id));
        }
    }
    // The marker is not in the file.
    try std.testing.expect(std.mem.find(u8, bytes, marker) == null);
    try std.testing.expect(std.mem.find(u8, bytes, "DROPS-MARKER") == null);

    try pack.unseal(bytes, &test_key);
    for (sealed_entries) |e| try std.testing.expectEqualSlices(u8, e.payload, pack.find(e.id).?.payload);
    try std.testing.expectEqualStrings(marker ++ " and more table bytes", try pack.payloadSealed(sealed_entries[1].id, .config_table));
    try std.testing.expectError(error.WrongKind, pack.payloadSealed(sealed_entries[1].id, .raw));
    try std.testing.expect(pack.unsealed);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(pack.find(sealed_entries[1].id).?.payload.ptr) % 16);
    // Unsealing again is refused before anything is decrypted, and the plaintext stays.
    try std.testing.expectError(error.BadSealedPayload, pack.unseal(bytes, &test_key));
    try std.testing.expectEqualSlices(u8, sealed_entries[1].payload, pack.find(sealed_entries[1].id).?.payload);
    try pack.verify(); // skips the entries that are unsealed now
}

test "unsealInto leaves the pack alone and copies into the caller's buffer" {
    const pack = try Pack.parse(sealed_fixture);
    var out: [64]u8 = undefined;
    const got = try pack.unsealInto(sealed_entries[1].id, &test_key, &out);
    try std.testing.expectEqualSlices(u8, sealed_entries[1].payload, got);
    try std.testing.expect(std.mem.find(u8, sealed_fixture, marker) == null);
    try std.testing.expectError(error.BufferTooSmall, pack.unsealInto(sealed_entries[1].id, &test_key, out[0..3]));
    try std.testing.expectError(error.NotFound, pack.unsealInto(1, &test_key, &out));
    // It authenticates every time: an entry that is not sealed is refused, never copied as data.
    try std.testing.expectError(error.NotSealed, pack.unsealInto(sealed_entries[0].id, &test_key, &out));
    try std.testing.expectError(error.AuthenticationFailed, pack.unsealInto(sealed_entries[1].id, &@as(assets.Key, @splat(0)), &out));
}

test "a wrong key, one flipped byte and swapped entries each fail authentication" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    var pack = try Pack.parse(bytes);
    try std.testing.expectError(error.AuthenticationFailed, pack.unseal(bytes, &@as(assets.Key, @splat(7))));

    // One flipped ciphertext byte.
    @memcpy(bytes, sealed_fixture);
    pack = try Pack.parse(bytes);
    const start = std.mem.readInt(u64, bytes[assets.entryOffset(entryIndex(pack, sealed_entries[1].id)) + 8 ..][0..8], .little);
    bytes[start + assets.seal.header_len + 3] ^= 1;
    try std.testing.expectError(error.AuthenticationFailed, pack.unseal(bytes, &test_key));

    // Two sealed payloads of equal length swapped: each decrypts with the other's id, which the check binds.
    const same = [_]assets.NewEntry{
        .{ .id = 10, .kind = .raw, .payload = "aaaaaaaa", .seal = true },
        .{ .id = 20, .kind = .raw, .payload = "bbbbbbbb", .seal = true },
    };
    const built = try assets.buildSealed(a, &same, &test_key);
    defer a.free(built);
    var swapped = try Pack.parse(built);
    const off0 = std.mem.readInt(u64, built[assets.entryOffset(0) + 8 ..][0..8], .little);
    const off1 = std.mem.readInt(u64, built[assets.entryOffset(1) + 8 ..][0..8], .little);
    var tmp: [assets.seal.header_len + 8]u8 = undefined;
    @memcpy(&tmp, built[off0..][0..tmp.len]);
    @memcpy(built[off0..][0..tmp.len], built[off1..][0..tmp.len]);
    @memcpy(built[off1..][0..tmp.len], &tmp);
    try std.testing.expectError(error.AuthenticationFailed, swapped.unseal(built, &test_key));
}

fn entryIndex(pack: Pack, id: assets.Id) u32 {
    var i: u32 = 0;
    while (pack.at(i).id != id) : (i += 1) {}
    return i;
}

test "a pack with nothing sealed stays version 1 and byte identical" {
    // Asking for no seal with a key at hand changes nothing: this is the v1 fixture again.
    const out = try assets.buildSealed(std.testing.allocator, &fixture_entries, &test_key);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, fixture, out);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, out[4..6], .little));
    try std.testing.expectError(error.MissingKey, assets.build(std.testing.allocator, &sealed_entries));
}

test "version 1 packs refuse the storage flag, and version 2 refuses other bits" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    const Mutate = struct {
        fn run(buf: []u8, field_offset: usize, comptime T: type, value: T) void {
            std.mem.writeInt(T, buf[assets.header_size + field_offset ..][0..@sizeOf(T)], value, .little);
            const count = std.mem.readInt(u32, buf[8..12], .little);
            std.mem.writeInt(u64, buf[24..32], std.hash.XxHash3.hash(0, buf[assets.header_size..][0 .. count * assets.entry_size]), .little);
        }
    };
    // Entry 0 is whichever id sorts first; set an unknown storage bit on it.
    Mutate.run(bytes, 34, u16, 2);
    try std.testing.expectError(error.BadReserved, Pack.parse(bytes));
    @memcpy(bytes, sealed_fixture);
    bytes[4] = 1;
    try std.testing.expectError(error.BadReserved, Pack.parse(bytes));
    @memcpy(bytes, sealed_fixture);
    bytes[4] = 3;
    try std.testing.expectError(error.VersionMismatch, Pack.parse(bytes));
    // A sealed entry too short for its header.
    @memcpy(bytes, sealed_fixture);
    for (0..sealed_entries.len) |i| {
        const row = assets.header_size + i * assets.entry_size;
        if (std.mem.readInt(u16, bytes[row + 34 ..][0..2], .little) == 0) continue;
        Mutate.run(bytes, i * assets.entry_size + 16, u64, 10);
        break;
    }
    try std.testing.expectError(error.BadSealedPayload, Pack.parse(bytes));
}

test "diff compares sealed entries by stored bytes, before or after unsealing" {
    const a = std.testing.allocator;
    const old_bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(old_bytes);
    const new_bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(new_bytes);
    var old = try Pack.parse(old_bytes);
    try old.unseal(old_bytes, &test_key);
    var out: std.ArrayList(assets.Change) = .empty;
    defer out.deinit(a);
    try assets.diff(a, old, try Pack.parse(new_bytes), &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "only unseal and parseTrusted give an unsealed view; parse refuses memory that was unsealed" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    const before = try Pack.parse(bytes);
    var pack = before;
    try std.testing.expect(!before.unsealed);
    try pack.unseal(bytes, &test_key);
    // The copy taken before `unseal` stays locked: the entries' own bytes are not trusted.
    try std.testing.expect(before.find(sealed_entries[1].id).?.locked);
    try std.testing.expectEqual(@as(usize, 0), before.find(sealed_entries[1].id).?.payload.len);
    // A parse of the unsealed memory is refused, as for any outside bytes.
    try std.testing.expectError(error.BadSealedPayload, Pack.parse(bytes));
    // The trusted parse of memory this process unsealed knows it, and a second unseal through it is refused.
    var again = try Pack.parseTrusted(bytes);
    try std.testing.expect(again.unsealed and again.has_sealed);
    try std.testing.expectEqualStrings(marker ++ " and more table bytes", try again.payloadSealed(sealed_entries[1].id, .config_table));
    try std.testing.expectError(error.BadSealedPayload, again.unseal(bytes, &test_key));
    try again.verify();
    // On a pack that is still locked it is a plain parse.
    const locked = try Pack.parseTrusted(sealed_fixture);
    try std.testing.expect(locked.has_sealed and !locked.unsealed);
}

/// Plain text behind the unsealed marker in a sealed entry, the sealed bit left set, both hashes redone: no key needed.
fn forgeMarker(buf: []u8, target: assets.Id) void {
    const view = Pack.parse(sealed_fixture) catch unreachable;
    const row = assets.entryOffset(entryIndex(view, target));
    const offset = std.mem.readInt(u64, buf[row + 8 ..][0..8], .little);
    const size = std.mem.readInt(u64, buf[row + 16 ..][0..8], .little);
    const lie = "FORGED-PRICES sword=1";
    @memset(buf[offset..][0..size], 0);
    @memcpy(buf[offset + 40 ..][0..8], "UNSEALED");
    @memcpy(buf[offset + 48 ..][0..lie.len], lie);
    std.mem.writeInt(u64, buf[row + 24 ..][0..8], assets.contentHash(buf[offset..][0..size]), .little);
    std.mem.writeInt(u64, buf[24..32], std.hash.XxHash3.hash(0, buf[assets.header_size..][0 .. view.count * assets.entry_size]), .little);
}

test "unseal refuses a buffer that is not the pack's own memory, before changing anything" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    const other = try alignedCopy(a, sealed_fixture);
    defer a.free(other);
    var pack = try Pack.parse(bytes);
    try std.testing.expectError(error.WrongBuffer, pack.unseal(other, &test_key));
    try std.testing.expectError(error.WrongBuffer, pack.unseal(bytes[0 .. bytes.len - 16], &test_key));
    try std.testing.expect(!pack.unsealed);
    try std.testing.expectEqualSlices(u8, sealed_fixture, bytes);
    try std.testing.expectEqualSlices(u8, sealed_fixture, other);
    // The right buffer still works afterwards.
    try pack.unseal(bytes, &test_key);
    try std.testing.expect(pack.unsealed);
}

test "a marker written next to plain text is refused everywhere" {
    const a = std.testing.allocator;
    const target = sealed_entries[1].id;
    var buf: [64]u8 = undefined;

    // As a file: the parse refuses it.
    const forged = try alignedCopy(a, sealed_fixture);
    defer a.free(forged);
    forgeMarker(forged, target);
    try std.testing.expectError(error.BadSealedPayload, Pack.parse(forged));

    // Written into memory a pack already parsed: the entry stays locked and every lookup refuses it.
    const live = try alignedCopy(a, sealed_fixture);
    defer a.free(live);
    var pack = try Pack.parse(live);
    forgeMarker(live, target);
    try std.testing.expect(pack.find(target).?.locked);
    try std.testing.expectError(error.Sealed, pack.get(target, .config_table));
    try std.testing.expectError(error.NotSealed, pack.findSealed(target));
    try std.testing.expectError(error.NotSealed, pack.payloadSealed(target, .config_table));
    try std.testing.expectError(error.BadSealedPayload, pack.unsealInto(target, &test_key, &buf));
    try std.testing.expectError(error.BadSealedPayload, pack.unseal(live, &test_key));
    try std.testing.expect(!pack.unsealed);
}

test "a failure partway leaves the pack locked, never half read" {
    const a = std.testing.allocator;
    const bytes = try alignedCopy(a, sealed_fixture);
    defer a.free(bytes);
    var pack = try Pack.parse(bytes);
    // Break the last sealed entry (in id order) and unseal: the pack fails as a whole and stays locked.
    var last: u32 = 0;
    var i: u32 = 0;
    while (i < pack.len()) : (i += 1) {
        if (pack.at(i).sealed) last = i;
    }
    const start = std.mem.readInt(u64, bytes[assets.entryOffset(last) + 8 ..][0..8], .little);
    bytes[start + 30] ^= 1; // inside the tag
    try std.testing.expectError(error.AuthenticationFailed, pack.unseal(bytes, &test_key));
    try std.testing.expect(!pack.unsealed);
    i = 0;
    while (i < pack.len()) : (i += 1) {
        const got = pack.at(i);
        if (!got.sealed) continue;
        // Every sealed entry reads as locked, including the ones decrypted before the failure: the pack is not unsealed.
        try std.testing.expect(got.locked and got.payload.len == 0);
    }
    // The memory now holds marked and locked entries: neither parse takes it.
    try std.testing.expectError(error.BadSealedPayload, Pack.parse(bytes));
    try std.testing.expectError(error.BadSealedPayload, Pack.parseTrusted(bytes));
}

test "a flag-stripping forgery parses and verifies but is refused by expectSealed and findSealed" {
    const a = std.testing.allocator;
    const forged = try alignedCopy(a, sealed_fixture);
    defer a.free(forged);
    const target = sealed_entries[1].id;
    const index = blk: {
        const p = try Pack.parse(forged);
        var i: u32 = 0;
        while (p.at(i).id != target) : (i += 1) {}
        break :blk i;
    };
    const row = assets.header_size + index * assets.entry_size;
    const offset = std.mem.readInt(u64, forged[row + 8 ..][0..8], .little);
    const size = std.mem.readInt(u64, forged[row + 16 ..][0..8], .little);
    // Plain text where the sealed payload was, the sealed bit cleared, both hashes redone: no key needed.
    const lie = "FORGED-PRICES sword=1";
    @memset(forged[offset..][0..size], 0);
    @memcpy(forged[offset..][0..lie.len], lie);
    std.mem.writeInt(u16, forged[row + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u64, forged[row + 24 ..][0..8], assets.contentHash(forged[offset..][0..size]), .little);
    const count = std.mem.readInt(u32, forged[8..12], .little);
    std.mem.writeInt(u64, forged[24..32], std.hash.XxHash3.hash(0, forged[assets.header_size..][0 .. count * assets.entry_size]), .little);

    var pack = try Pack.parse(forged);
    try pack.verify();
    try std.testing.expect(std.mem.startsWith(u8, pack.find(target).?.payload, lie));
    // The key holder's unseal skips the forged entry quietly: only the expected-sealed list and the sealed lookup see it.
    try std.testing.expectError(error.NotSealed, pack.expectSealed(&.{target}));
    try std.testing.expectError(error.NotSealed, pack.findSealed(target));
    try std.testing.expectError(error.NotSealed, pack.payloadSealed(target, .config_table));
    // The genuine pack passes the same list.
    const genuine = try Pack.parse(sealed_fixture);
    try genuine.expectSealed(&.{ sealed_entries[1].id, sealed_entries[2].id, sealed_entries[3].id });
    try std.testing.expectError(error.NotFound, genuine.expectSealed(&.{12345})); // a dropped entry is as bad as a plain one
    try std.testing.expectError(error.NotSealed, genuine.expectSealed(&.{sealed_entries[0].id}));
}

test "plainLen sizes the buffer of unsealInto" {
    const pack = try Pack.parse(sealed_fixture);
    var buf: [128]u8 = undefined;
    for (sealed_entries) |e| {
        const n = pack.plainLen(e.id).?;
        try std.testing.expectEqual(e.payload.len, n);
        if (e.seal) try std.testing.expectEqualStrings(e.payload, try pack.unsealInto(e.id, &test_key, buf[0..n]));
    }
    try std.testing.expect(pack.plainLen(1) == null);
}
