//! gk_assets: the runtime side of the unified asset bake. Headless (std and gk_hash only).
//!
//! A pack (`GKPK`, format in docs/formats/asset-pack.md) is one file of assets: a header, a table sorted by asset id,
//! and 16-byte-aligned payloads. `Pack.parse` validates every offset against the byte length once; after that
//! `find` is a binary search over the table bytes and allocates nothing. A corrupt or truncated pack is an error,
//! never undefined behaviour.

const std = @import("std");
const hash = @import("gk_hash");
const Allocator = std.mem.Allocator;

pub const texture = @import("texture.zig");

pub const Id = u64;

pub const magic = "GKPK".*;
pub const format_version: u16 = 1;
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
};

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
    var buf: [256]u8 = undefined;
    std.debug.assert(code.len <= buf.len - "glyphs/".len);
    @memcpy(buf[0.."glyphs/".len], "glyphs/");
    @memcpy(buf["glyphs/".len..][0..code.len], code);
    return subId(ui, buf[0 .. "glyphs/".len + code.len]);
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
    payload: []const u8,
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

    /// Validates the whole pack. `bytes` must start at a 16-byte-aligned address and outlive the `Pack`.
    pub fn parse(bytes: []const u8) Error!Pack {
        if (bytes.len < header_size) return error.CorruptData;
        if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.CorruptData;
        if (std.mem.readInt(u16, bytes[4..6], .little) != format_version) return error.VersionMismatch;
        if (std.mem.readInt(u16, bytes[6..8], .little) != header_size) return error.CorruptData;
        const count = std.mem.readInt(u32, bytes[8..12], .little);
        if (std.mem.readInt(u32, bytes[12..16], .little) != entry_size) return error.CorruptData;
        if (@intFromPtr(bytes.ptr) % alignment != 0) return error.Misaligned;
        if (std.mem.readInt(u64, bytes[16..24], .little) != bytes.len) return error.BadSize;
        const table_end = @as(u64, header_size) + @as(u64, count) * entry_size;
        if (table_end > bytes.len) return error.CorruptData;
        const table = bytes[header_size..@intCast(table_end)];
        if (std.mem.readInt(u64, bytes[24..32], .little) != hash.XxHash3.hash(0, table)) return error.TableHashMismatch;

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
            if (std.mem.readInt(u16, e[34..36], .little) != 0 or std.mem.readInt(u32, e[36..40], .little) != 0) return error.BadReserved;
        }
        return .{ .bytes = bytes, .count = count };
    }

    pub fn len(p: Pack) u32 {
        return p.count;
    }

    /// The `index`th asset in id order.
    pub fn at(p: Pack, index: u32) Asset {
        std.debug.assert(index < p.count);
        const e = p.bytes[entryOffset(index)..][0..entry_size];
        const offset: usize = @intCast(std.mem.readInt(u64, e[8..16], .little));
        const size: usize = @intCast(std.mem.readInt(u64, e[16..24], .little));
        return .{
            .id = std.mem.readInt(u64, e[0..8], .little),
            .kind = @enumFromInt(e[32]),
            .flags = e[33],
            .content_hash = std.mem.readInt(u64, e[24..32], .little),
            .payload = p.bytes[offset..][0..size],
        };
    }

    /// Binary search over the table; no allocation.
    pub fn find(p: Pack, id: Id) ?Asset {
        var lo: u32 = 0;
        var hi: u32 = p.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = p.bytes[entryOffset(mid)..][0..8];
            const at_mid = std.mem.readInt(u64, e, .little);
            if (at_mid == id) return p.at(mid);
            if (at_mid < id) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// Like `find`, but the asset must be of `kind`.
    pub fn findKind(p: Pack, id: Id, kind: Kind) ?Asset {
        const a = p.find(id) orelse return null;
        return if (a.kind == kind) a else null;
    }

    /// Checks every payload against its content hash (O(bytes)); a load-time or debug check, not a per-frame one.
    pub fn verify(p: Pack) Error!void {
        var i: u32 = 0;
        while (i < p.count) : (i += 1) {
            const a = p.at(i);
            if (contentHash(a.payload) != a.content_hash) return error.ContentHashMismatch;
        }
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
            if (o.content_hash != n.content_hash or o.kind != n.kind or o.flags != n.flags or o.payload.len != n.payload.len)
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
};

pub const BuildError = error{ DuplicateId, PackTooLarge } || Allocator.Error;

/// Builds a pack. Entries are sorted by id (the input order does not matter), so the output is a pure function of the
/// set of entries. The result is 16-byte aligned; free it with `a.free`.
pub fn build(a: Allocator, entries: []const NewEntry) BuildError![]align(alignment) u8 {
    const sorted = try a.dupe(NewEntry, entries);
    defer a.free(sorted);
    std.mem.sort(NewEntry, sorted, {}, struct {
        fn less(_: void, x: NewEntry, y: NewEntry) bool {
            return x.id < y.id;
        }
    }.less);
    for (sorted, 0..) |e, i| if (i > 0 and e.id == sorted[i - 1].id) return error.DuplicateId;

    const table_end = @as(u64, header_size) + @as(u64, sorted.len) * entry_size;
    var total: u64 = alignUp(table_end);
    for (sorted) |e| total = alignUp(total) + e.payload.len;
    const size = std.math.cast(usize, total) orelse return error.PackTooLarge;

    const out = try a.alignedAlloc(u8, .fromByteUnits(alignment), size);
    @memset(out, 0);
    var offset = alignUp(table_end);
    for (sorted, 0..) |e, i| {
        const row = out[header_size + i * entry_size ..][0..entry_size];
        std.mem.writeInt(u64, row[0..8], e.id, .little);
        std.mem.writeInt(u64, row[8..16], offset, .little);
        std.mem.writeInt(u64, row[16..24], e.payload.len, .little);
        std.mem.writeInt(u64, row[24..32], contentHash(e.payload), .little);
        row[32] = @intFromEnum(e.kind);
        row[33] = e.flags;
        @memcpy(out[@intCast(offset)..][0..e.payload.len], e.payload);
        offset = alignUp(offset + e.payload.len);
    }
    out[0..4].* = magic;
    std.mem.writeInt(u16, out[4..6], format_version, .little);
    std.mem.writeInt(u16, out[6..8], header_size, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(sorted.len), .little);
    std.mem.writeInt(u32, out[12..16], entry_size, .little);
    std.mem.writeInt(u64, out[16..24], total, .little);
    std.mem.writeInt(u64, out[24..32], hash.XxHash3.hash(0, out[header_size..@intCast(table_end)]), .little);
    return out;
}

const tests = @import("tests.zig");

test {
    std.testing.refAllDecls(@This());
    _ = tests;
    _ = texture;
}
