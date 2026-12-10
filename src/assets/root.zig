//! gk_assets: the runtime side of the unified asset bake. Headless (std and gk_hash only).
//!
//! A pack (`GKPK`, format in docs/formats/asset-pack.md) is one file of assets: a header, a table sorted by asset id,
//! and 16-byte-aligned payloads. `Pack.parse` validates every offset against the byte length once; after that
//! `find` is a binary search over the table bytes and allocates nothing. A corrupt or truncated pack is an error,
//! never undefined behaviour.
//!
//! An entry can be sealed at bake time (`.seal` import setting, `seal.zig`, version 2 packs): its payload is encrypted
//! and reads as empty until `Pack.unseal` decrypts the pack in place.

const std = @import("std");
const hash = @import("gk_hash");
const Allocator = std.mem.Allocator;

pub const texture = @import("texture.zig");
/// Sealing: encrypting pack entries at bake time and decrypting them in place.
pub const seal = @import("seal.zig");
/// The 32-byte key that seals and unseals pack entries.
pub const Key = seal.Key;

pub const Id = u64;

pub const magic = "GKPK".*;
/// The version of a pack with no sealed entry, and of every pack before sealing existed. `build` writes this unless an
/// entry is sealed.
pub const format_version: u16 = 1;
/// The version of a pack with at least one sealed entry (`Pack.parse` reads both).
pub const sealed_format_version: u16 = 2;
pub const header_size = 32;
pub const entry_size = 40;
/// Payload offsets and the pack base must be multiples of this.
pub const alignment = 16;

pub const Kind = enum(u8) {
    texture = 1,
    sprite_set = 2,
    sprite_page = 3,
    audio = 4,
    font = 5,
    particles = 6,
    config_table = 7,
    config_constants = 8,
    loc = 9,
    loc_blob = 10,
    ui = 11,
    ui_fonts = 12,
    raw = 13,
    /// `GKMS` static mesh (`gk_mesh`, docs/formats/mesh.md).
    mesh = 14,
    /// `GKAN` 3D skeleton and animation container (`gk_gkan`, docs/formats/anim3d.md), baked from a skinned glTF beside its mesh.
    anim3d = 15,
    /// `GKVT` vertex-animation texture (`gk_mesh.vat`, docs/formats/vat.md), baked beside a skinned mesh when its `vat` setting is on.
    vat = 16,
    /// `GKGA` baked glyph atlas of one locale of a UI bundle (docs/formats/glyph-atlas.md), in its own pack
    /// `glyphs-<code>`; loaded with `Engine.loadGlyphAtlas`.
    glyph_atlas = 17,
    /// `GKSC` baked scene or prefab (`gk_scene`, docs/formats/scene.md), from a `*.scene.zon` file.
    scene = 18,
};

/// Entry flag bits (`Asset.flags`). Which bits mean something depends on the kind.
pub const flag_stream: u8 = 1; // audio: stream from the pack instead of decoding at load
pub const flag_astc: u8 = 1; // sprite_page: the page is an `.astc` file, not a PNG

pub const Error = error{
    CorruptData,
    VersionMismatch,
    Misaligned,
    BadSize,
    TableHashMismatch,
    UnsortedIds,
    BadOffset,
    BadRange,
    UnknownKind,
    BadReserved,
    ContentHashMismatch,
    /// A sealed entry is shorter than its 48-byte header or its header is not well formed.
    BadSealedPayload,
};

/// What `Pack.unsealInto` can fail with. `AuthenticationFailed` means a wrong key or changed bytes, `BadSealedPayload` a
/// payload that is malformed or already unsealed, `NotSealed` an entry stored in plain text.
pub const UnsealError = error{ AuthenticationFailed, BadSealedPayload, NotSealed, NotFound, BufferTooSmall };

/// What the lookups that read a payload (`Pack.get`) can fail with. `Sealed`: the entry is sealed and the pack is not unsealed yet.
pub const ReadError = error{ NotFound, WrongKind, Sealed };

/// What the lookups that demand a sealed entry (`Pack.findSealed`, `Pack.expectSealed`) can fail with. `NotSealed`: the
/// entry is stored in plain text, or its pack is not unsealed yet. `NotFound`: the id is not in the pack.
pub const SealedError = error{ NotFound, NotSealed };

/// The id of an asset: xxHash3-64 of its normalized project path (slash-separated, relative to the asset root, no
/// leading `./`, no `..`), including the extension. The bake normalizes; callers pass an already normalized path.
pub fn idOfPath(path: []const u8) Id {
    return hash.XxHash3.hash(0, path);
}

/// The id of a part of a multi-part asset (a loc catalog's locale, a UI bundle's font catalog): xxHash3 of the part
/// name seeded with the parent id.
pub fn subId(parent: Id, name: []const u8) Id {
    return hash.XxHash3.hash(parent, name);
}

/// The id of page `index` of a sprite set, as a PNG (`astc == false`) or an `.astc` file.
pub fn pageId(set: Id, index: u32, astc: bool) Id {
    var buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "page-{d}.{s}", .{ index, if (astc) "astc" else "png" }) catch unreachable;
    return subId(set, name);
}

/// The id of the `anim3d` entry of a skinned glTF: `subId(mesh_id, "anim3d")`.
pub fn anim3dId(mesh: Id) Id {
    return subId(mesh, "anim3d");
}

/// The id of the `vat` entry of a skinned glTF: `subId(mesh_id, "vat")`.
pub fn vatId(mesh: Id) Id {
    return subId(mesh, "vat");
}

/// The id of the baked glyph atlas of locale `code` of a UI bundle: `subId(ui_id, "glyphs/" ++ code)`.
pub fn glyphAtlasId(ui: Id, code: []const u8) Id {
    // Streamed, so any code length hashes like `subId` over the concatenation.
    var h = hash.XxHash3.init(ui);
    h.update("glyphs/");
    h.update(code);
    return h.final();
}

/// The id of the blob of locale `code` of a loc catalog.
pub fn localeId(catalog: Id, code: []const u8) Id {
    return subId(catalog, code);
}

pub const Asset = struct {
    id: Id,
    kind: Kind,
    flags: u8,
    content_hash: u64,
    /// The asset's bytes. Empty for a sealed asset until the pack is unsealed.
    payload: []const u8,
    /// The bake sealed this asset (version 2 packs). Stays true after `Pack.unseal`, which makes `payload` readable.
    sealed: bool = false,
    /// Sealed and not unsealed yet: `payload` is empty. Read through `Pack.get` to get `error.Sealed` instead.
    locked: bool = false,
};

/// Byte offset of table entry `index`, computed in `usize` (a `u32` product overflows past 107 million entries).
pub fn entryOffset(index: u32) usize {
    return header_size + @as(usize, index) * entry_size;
}

fn alignUp(n: u64) u64 {
    return (n + (alignment - 1)) & ~@as(u64, alignment - 1);
}

pub fn contentHash(payload: []const u8) u64 {
    return hash.XxHash3.hash(0, payload);
}

pub const Pack = struct {
    bytes: []const u8,
    count: u32,
    /// The pack has a sealed entry.
    has_sealed: bool = false,
    /// The pack has sealed entries and every one is decrypted. Only `unseal` in this process (or `parseTrusted` on memory
    /// this process unsealed) sets it: bytes from outside never carry it, and the entries' own bytes are not trusted
    /// for it. A copy of the `Pack` made before `unseal` stays locked; use the one `unseal` was called on.
    unsealed: bool = false,

    /// Validates the whole pack. `bytes` must start at a 16-byte-aligned address and outlive the `Pack`. This is the entry
    /// point for every buffer that came from outside the process (a file, a download, a push): it refuses a sealed entry
    /// whose pad holds the unsealed marker (`BadSealedPayload`), because anyone can write that marker next to plain text.
    /// The only way to an unsealed view is `unseal` on the parsed pack.
    pub fn parse(bytes: []const u8) Error!Pack {
        return parseWith(bytes, false);
    }

    /// `parse` for a buffer that this process unsealed itself (a copy of the memory `unseal` decrypted, which holds plaintext
    /// and the marker): the pack comes back with `unsealed` set. Every sealed entry must carry the marker, a mix is
    /// `BadSealedPayload`. Never call it on bytes that came from outside: a file can carry the marker beside plain text.
    pub fn parseTrusted(bytes: []const u8) Error!Pack {
        return parseWith(bytes, true);
    }

    fn parseWith(bytes: []const u8, trusted: bool) Error!Pack {
        if (bytes.len < header_size) return error.CorruptData;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.CorruptData;
        const version = std.mem.readInt(u16, bytes[4..6], .little);
        if (version != format_version and version != sealed_format_version) return error.VersionMismatch;
        if (std.mem.readInt(u16, bytes[6..8], .little) != header_size) return error.CorruptData;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        if (std.mem.readInt(u32, bytes[12..16], .little) != entry_size) return error.CorruptData;
        if (@intFromPtr(bytes.ptr) % alignment != 0) return error.Misaligned;
        if (std.mem.readInt(u64, bytes[16..24], .little) != bytes.len) return error.BadSize;
        const table_end = @as(u64, header_size) + @as(u64, count) * entry_size;
        if (table_end > bytes.len) return error.CorruptData;
        const table = bytes[header_size..@intCast(table_end)];
        if (std.mem.readInt(u64, bytes[24..32], .little) != hash.XxHash3.hash(0, table)) return error.TableHashMismatch;

        const allowed_storage: u16 = if (version == sealed_format_version) seal.storage_sealed else 0;
        var has_sealed = false;
        var any_locked = false;
        var any_marked = false;
        var floor = alignUp(table_end);
        var previous: ?Id = null;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const e = table[@as(usize, i) * entry_size ..][0..entry_size];
            const id = std.mem.readInt(u64, e[0..8], .little);
            if (previous) |p| if (id <= p) return error.UnsortedIds;
            previous = id;
            const offset = std.mem.readInt(u64, e[8..16], .little);
            const size = std.mem.readInt(u64, e[16..24], .little);
            if (offset % alignment != 0 or offset < floor) return error.BadOffset;
            if (offset > bytes.len or size > bytes.len - offset) return error.BadRange;
            floor = offset + size;
            if (std.enums.fromInt(Kind, e[32]) == null) return error.UnknownKind;
            const storage = std.mem.readInt(u16, e[34..36], .little);
            if (storage & ~allowed_storage != 0 or std.mem.readInt(u32, e[36..40], .little) != 0) return error.BadReserved;
            if (storage & seal.storage_sealed != 0) {
                has_sealed = true;
                switch (seal.padState(bytes[@intCast(offset)..][0..@intCast(size)])) {
                    .bad => return error.BadSealedPayload,
                    .locked => any_locked = true,
                    .unsealed => {
                        if (!trusted) return error.BadSealedPayload;
                        any_marked = true;
                    },
                }
            }
        }
        if (any_marked and any_locked) return error.BadSealedPayload;
        return .{ .bytes = bytes, .count = count, .has_sealed = has_sealed, .unsealed = any_marked };
    }

    pub fn len(p: Pack) u32 {
        return p.count;
    }

    fn storageFlags(p: Pack, index: u32) u16 {
        return std.mem.readInt(u16, p.bytes[entryOffset(index)..][34..36], .little);
    }

    /// The bytes the entry has in the file: for a sealed entry the whole sealed payload, readable or not.
    fn stored(p: Pack, index: u32) []const u8 {
        const e = p.bytes[entryOffset(index)..][0..entry_size];
        const offset: usize = @intCast(std.mem.readInt(u64, e[8..16], .little));
        const size: usize = @intCast(std.mem.readInt(u64, e[16..24], .little));
        return p.bytes[offset..][0..size];
    }

    /// The `index`th asset in id order.
    pub fn at(p: Pack, index: u32) Asset {
        std.debug.assert(index < p.count);
        const e = p.bytes[entryOffset(index)..][0..entry_size];
        const sealed = p.has_sealed and p.storageFlags(index) & seal.storage_sealed != 0;
        const raw = p.stored(index);
        const locked = sealed and !p.unsealed;
        return .{
            .id = std.mem.readInt(u64, e[0..8], .little),
            .kind = @enumFromInt(e[32]),
            .flags = e[33],
            .content_hash = std.mem.readInt(u64, e[24..32], .little),
            .payload = if (!sealed) raw else if (locked) raw[0..0] else raw[seal.header_len..],
            .sealed = sealed,
            .locked = locked,
        };
    }

    fn indexOf(p: Pack, id: Id) ?u32 {
        var lo: u32 = 0;
        var hi: u32 = p.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const at_mid = std.mem.readInt(u64, p.bytes[entryOffset(mid)..][0..8], .little);
            if (at_mid == id) return mid;
            if (at_mid < id) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Binary search over the table; no allocation.
    pub fn find(p: Pack, id: Id) ?Asset {
        return p.at(p.indexOf(id) orelse return null);
    }

    /// Like `find`, but the asset must be of `kind`. A sealed entry that is not unsealed is returned with an empty
    /// payload and `locked` set: use `get` when you are about to read the payload.
    pub fn findKind(p: Pack, id: Id, kind: Kind) ?Asset {
        const a = p.find(id) orelse return null;
        return if (a.kind == kind) a else null;
    }

    /// The asset `id` of `kind`, ready to read: `error.Sealed` instead of an empty payload while the entry is sealed and
    /// the pack is not unsealed.
    pub fn get(p: Pack, id: Id, kind: Kind) ReadError!Asset {
        const a = p.find(id) orelse return error.NotFound;
        if (a.kind != kind) return error.WrongKind;
        if (a.locked) return error.Sealed;
        return a;
    }

    /// The asset `id`, which must be sealed and unsealed by now. `error.NotSealed` for an entry stored in plain text, and
    /// for one that is still locked. It trusts the pack to have come through `unseal` (or `openKeyed`) in this process:
    /// `parse` refuses every entry that arrives with the unsealed marker, so a file cannot fake one. Together with
    /// `expectSealed` it keeps a flag-stripping forgery out: anyone can write plain text into a pack and clear the sealed
    /// bit, but only the key holder can make an entry that unseals.
    pub fn findSealed(p: Pack, id: Id) SealedError!Asset {
        const a = p.find(id) orelse return error.NotFound;
        if (!a.sealed or a.locked) return error.NotSealed;
        return a;
    }

    /// `findSealed` that also checks the kind and returns the payload.
    pub fn payloadSealed(p: Pack, id: Id, kind: Kind) (SealedError || error{WrongKind})![]const u8 {
        const a = try p.findSealed(id);
        if (a.kind != kind) return error.WrongKind;
        return a.payload;
    }

    /// Checks that every id in `ids` is in this pack and stored as sealed: `error.NotSealed` for a plain entry,
    /// `error.NotFound` for an id the pack lacks (a forger can drop an entry as easily as rewrite it). The bake lists the
    /// ids it sealed (`assets.zig`, `sealed.<pack>`); check them before `unseal`, since a pack where someone cleared the
    /// sealed bit and wrote their own plain text still parses and verifies. It reads the storage flag only, so it gives the
    /// same answer before and after `unseal`.
    pub fn expectSealed(p: Pack, ids: []const Id) SealedError!void {
        for (ids) |id| {
            const index = p.indexOf(id) orelse return error.NotFound;
            if (p.storageFlags(index) & seal.storage_sealed == 0) return error.NotSealed;
        }
    }

    /// The length of the plaintext of entry `id`, to size the buffer of `unsealInto`: a sealed entry's stored size minus its
    /// 48-byte header, or the payload size of a plain one.
    pub fn plainLen(p: Pack, id: Id) ?usize {
        const index = p.indexOf(id) orelse return null;
        const stored_len = p.stored(index).len;
        return if (p.storageFlags(index) & seal.storage_sealed != 0) stored_len - seal.header_len else stored_len;
    }

    /// Checks every payload against its content hash (O(bytes)); a load-time or debug check, not a per-frame one. The
    /// hash covers the stored bytes, so it needs no key and works on a sealed pack. Call it before `unseal`: after it, the
    /// sealed entries hold plaintext, which the hash no longer covers, and `verify` skips them (their tags checked them).
    pub fn verify(p: Pack) Error!void {
        var i: u32 = 0;
        while (i < p.count) : (i += 1) {
            if (p.unsealed and p.storageFlags(i) & seal.storage_sealed != 0) continue;
            if (contentHash(p.stored(i)) != std.mem.readInt(u64, p.bytes[entryOffset(i)..][24..32], .little)) return error.ContentHashMismatch;
        }
    }

    /// Decrypts every sealed entry where it sits and marks it, so `Asset.payload` of those entries becomes readable and
    /// views stay slices of the pack. `bytes` is the same memory as the pack (a writable view of it). Allocates nothing and
    /// costs one pass over the sealed bytes. Call `verify` first if you want the content check.
    ///
    /// `bytes` that are not the pack's own memory are `error.WrongBuffer`, before anything is decrypted or changed.
    ///
    /// A pack with nothing sealed is left alone. Unsealing twice is `error.BadSealedPayload`: an entry that is already
    /// marked is refused before anything is decrypted. On `AuthenticationFailed` (a wrong key or changed bytes) the entries
    /// before the failing one are unsealed and the failing one is destroyed: the pack is not usable, close it. Wipe your
    /// copy of `key` afterwards.
    pub fn unseal(p: *Pack, bytes: []align(alignment) u8, key: *const Key) (seal.FormatError || seal.AuthenticationError || error{WrongBuffer})!void {
        if (bytes.ptr != p.bytes.ptr or bytes.len != p.bytes.len) return error.WrongBuffer;
        if (!p.has_sealed) return;
        var i: u32 = 0;
        while (i < p.count) : (i += 1) {
            if (p.storageFlags(i) & seal.storage_sealed == 0) continue;
            const e = p.bytes[entryOffset(i)..][0..entry_size];
            const offset: usize = @intCast(std.mem.readInt(u64, e[8..16], .little));
            const size: usize = @intCast(std.mem.readInt(u64, e[16..24], .little));
            try seal.openInPlace(bytes[offset..][0..size], std.mem.readInt(u64, e[0..8], .little), @enumFromInt(e[32]), e[33], key);
        }
        p.unsealed = true;
    }

    /// Decrypts the sealed entry `id` into `out` and returns the plaintext, leaving the pack as it is. For a pack the
    /// caller cannot write (one compiled into the binary). Size `out` with `plainLen(id)`. It authenticates every time: a
    /// plain entry is `error.NotSealed`, an entry already marked unsealed is `error.BadSealedPayload`, and only a locked
    /// entry is decrypted, so plain text a forger wrote never comes back as data.
    pub fn unsealInto(p: Pack, id: Id, key: *const Key, out: []u8) UnsealError![]const u8 {
        const index = p.indexOf(id) orelse return error.NotFound;
        if (p.storageFlags(index) & seal.storage_sealed == 0) return error.NotSealed;
        const e = p.bytes[entryOffset(index)..][0..entry_size];
        return seal.openInto(p.stored(index), id, @enumFromInt(e[32]), e[33], key, out);
    }
};

/// How an id differs between two packs (`diff`).
pub const ChangeKind = enum { added, removed, changed };

pub const Change = struct {
    id: Id,
    kind: ChangeKind,
    /// The asset's kind in the new pack (the old one for `removed`).
    asset_kind: Kind,
    /// Set for `changed` when the kind of the id differs between the packs.
    kind_changed: bool = false,
};

/// Compares two packs entry by entry (both tables are sorted, so this is one merge pass, no allocation besides `out`)
/// and appends one `Change` per id that was added, removed, or whose content hash, kind or flags differ. Ids found in
/// both packs with equal hash, kind and flags are not reported: that is the A3 hot-reload rule, the payload bytes are
/// never read. The hot-reload watcher feeds the result to its per-kind reloaders; `old == null` reports every entry
/// of `new` as added.
pub fn diff(a: Allocator, old: ?Pack, new: Pack, out: *std.ArrayList(Change)) Allocator.Error!void {
    const old_count: u32 = if (old) |o| o.count else 0;
    var i: u32 = 0;
    var j: u32 = 0;
    while (i < old_count or j < new.count) {
        const oe = if (i < old_count) old.?.at(i) else null;
        const ne = if (j < new.count) new.at(j) else null;
        if (oe != null and (ne == null or oe.?.id < ne.?.id)) {
            try out.append(a, .{ .id = oe.?.id, .kind = .removed, .asset_kind = oe.?.kind });
            i += 1;
        } else if (ne != null and (oe == null or ne.?.id < oe.?.id)) {
            try out.append(a, .{ .id = ne.?.id, .kind = .added, .asset_kind = ne.?.kind });
            j += 1;
        } else {
            const o = oe.?;
            const n = ne.?;
            if (o.content_hash != n.content_hash or o.kind != n.kind or o.flags != n.flags or old.?.stored(i).len != new.stored(j).len)
                try out.append(a, .{ .id = n.id, .kind = .changed, .asset_kind = n.kind, .kind_changed = o.kind != n.kind });
            i += 1;
            j += 1;
        }
    }
}

pub const NewEntry = struct {
    id: Id,
    kind: Kind,
    flags: u8 = 0,
    payload: []const u8,
    /// Seal the payload with the key given to `buildSealed`. The pack is then version 2.
    seal: bool = false,
};

/// What `build` and `buildSealed` can fail with. `MissingKey` means an entry asked to be sealed and no key was given.
pub const BuildError = error{ DuplicateId, PackTooLarge, MissingKey } || Allocator.Error;

/// Builds a pack with no sealed entry (`NewEntry.seal` is `error.MissingKey`; see `buildSealed`). Entries are sorted by
/// id (the input order does not matter), so the output is a pure function of the set of entries. The result is 16-byte
/// aligned; free it with `a.free`.
pub fn build(a: Allocator, entries: []const NewEntry) BuildError![]align(alignment) u8 {
    return buildSealed(a, entries, null);
}

/// `build`, sealing the entries that ask for it with `key`. A pack with a sealed entry is version 2 (the storage flag
/// and the 48-byte sealed payload header are in docs/formats/asset-pack.md); one without stays byte-identical to
/// version 1. The output is still a pure function of the entries and the key.
pub fn buildSealed(a: Allocator, entries: []const NewEntry, key: ?*const Key) BuildError![]align(alignment) u8 {
    const sorted = try a.dupe(NewEntry, entries);
    defer a.free(sorted);
    std.mem.sort(NewEntry, sorted, {}, struct {
        fn less(_: void, x: NewEntry, y: NewEntry) bool {
            return x.id < y.id;
        }
    }.less);
    var any_sealed = false;
    for (sorted, 0..) |e, i| {
        if (i > 0 and e.id == sorted[i - 1].id) return error.DuplicateId;
        if (e.seal) any_sealed = true;
    }
    if (any_sealed and key == null) return error.MissingKey;

    const table_end = @as(u64, header_size) + @as(u64, sorted.len) * entry_size;
    var total: u64 = alignUp(table_end);
    for (sorted) |e| total = alignUp(total) + storedLen(e);
    const size = std.math.cast(usize, total) orelse return error.PackTooLarge;

    const out = try a.alignedAlloc(u8, .fromByteUnits(alignment), size);
    @memset(out, 0);
    var offset = alignUp(table_end);
    for (sorted, 0..) |e, i| {
        const row = out[header_size + i * entry_size ..][0..entry_size];
        const stored = out[@intCast(offset)..][0..storedLen(e)];
        if (e.seal) seal.seal(stored, e.id, e.kind, e.flags, e.payload, key.?) else @memcpy(stored, e.payload);
        std.mem.writeInt(u64, row[0..8], e.id, .little);
        std.mem.writeInt(u64, row[8..16], offset, .little);
        std.mem.writeInt(u64, row[16..24], stored.len, .little);
        std.mem.writeInt(u64, row[24..32], contentHash(stored), .little);
        row[32] = @intFromEnum(e.kind);
        row[33] = e.flags;
        std.mem.writeInt(u16, row[34..36], if (e.seal) seal.storage_sealed else 0, .little);
        offset = alignUp(offset + stored.len);
    }
    out[0..4].* = magic;
    std.mem.writeInt(u16, out[4..6], if (any_sealed) sealed_format_version else format_version, .little);
    std.mem.writeInt(u16, out[6..8], header_size, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(sorted.len), .little);
    std.mem.writeInt(u32, out[12..16], entry_size, .little);
    std.mem.writeInt(u64, out[16..24], total, .little);
    std.mem.writeInt(u64, out[24..32], hash.XxHash3.hash(0, out[header_size..@intCast(table_end)]), .little);
    return out;
}

fn storedLen(e: NewEntry) usize {
    return if (e.seal) seal.sealedLen(e.payload.len) else e.payload.len;
}

const tests = @import("tests.zig");

test {
    std.testing.refAllDecls(@This());
    _ = tests;
    _ = texture;
    _ = seal;
}
