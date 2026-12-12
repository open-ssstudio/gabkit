//! Locale blob (`GKLC`, versions 1 and 2) layout constants and little-endian field access. The format is documented in
//! docs/formats/loc.md. Readers never cast the blob to a struct, so it needs no particular alignment.

const std = @import("std");
const hash = @import("gk_hash");
const markup = @import("markup.zig");

pub const magic = "GKLC".*;
/// A blob without plural forms. The baker writes the lowest version that can hold the catalog, so a catalog that uses
/// no plurals is byte-identical to what version 1 always wrote.
pub const version: u16 = 1;
/// A blob with a variants section: the plural forms.
pub const version_plurals: u16 = 2;

pub const header_size = 96;
pub const table_size = 16;
pub const entry_size = 32;
pub const link_source_size = 28;
pub const link_target_size = 16;
pub const links_prefix_size = 8;
/// The variants section starts with the locale's plural rules: five (pool offset, length) pairs, zero to many.
pub const variants_prefix_size = 40;
/// A plural record: the count argument (u8) and three zero bytes, then one form per category the locale has.
pub const variant_header_size = 4;
/// The size of one form in a plural record (see `form` for its fields).
pub const form_size = 20;

/// Header field offsets.
pub const h = struct {
    pub const magic = 0;
    pub const version = 4;
    pub const flags = 6;
    pub const locale_off = 8;
    pub const locale_len = 12;
    pub const source_off = 16;
    pub const source_len = 20;
    pub const entry_count = 24;
    pub const table_count = 28;
    pub const tables_off = 32;
    pub const entries_off = 36;
    pub const index_off = 40;
    pub const index_slots = 44;
    pub const links_off = 48;
    pub const links_len = 52;
    pub const variants_off = 56;
    pub const variants_count = 60;
    pub const pool_off = 64;
    pub const pool_len = 68;
    pub const schema_hash = 72;
    pub const content_hash = 80;
    /// The number symbols: one pool string (`numfmt.Symbols.encode`), or 0, 0 for the defaults.
    pub const numbers_off = 88;
    pub const numbers_len = 92;
};

/// Entry field offsets.
pub const e = struct {
    pub const name_off = 0;
    pub const name_len = 4;
    pub const markup_off = 8;
    pub const markup_len = 12;
    pub const plain_off = 16;
    pub const plain_len = 20;
    pub const flags = 24;
    pub const arg_mask = 26;
    /// Version 2: the byte offset of the entry's plural record from the start of the variants section, 0 for none.
    /// Always 0 in version 1.
    pub const variants = 28;
};

pub const HeaderFlags = struct {
    /// Missing entries show `#Table.key` instead of the source-language text.
    pub const fallback_key: u16 = 1;
    pub const pseudo: u16 = 2;
    /// The blob needs a reader that knows number formats: the locale has non-default number symbols, or some entry has
    /// an `{n:SPEC}` slot. A reader without them rejects the unknown flag instead of showing a raw `{0:P}`.
    pub const numbers: u16 = 4;
    pub const known: u16 = 7;
};

/// Form field offsets (a form is the markup, plain text, flags and argument mask of one plural category).
pub const form = struct {
    pub const markup_off = 0;
    pub const markup_len = 4;
    pub const plain_off = 8;
    pub const plain_len = 12;
    pub const flags = 16;
    pub const arg_mask = 18;
};

pub const EntryFlags = struct {
    /// The locale had no translation; the text comes from the configured fallback.
    pub const missing: u16 = 1;
    /// The markup contains at least one `{n}` argument.
    pub const args: u16 = 2;
    /// The plain text differs from the markup (tags or escapes were removed).
    pub const markup: u16 = 4;
    /// An intentionally empty string (`\e` in the source table).
    pub const empty: u16 = 8;
    pub const known: u16 = 15;
};

pub fn rd16(blob: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, blob[off..][0..2], .little);
}
pub fn rd32(blob: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}
pub fn rd64(blob: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, blob[off..][0..8], .little);
}
pub fn wr16(blob: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, blob[off..][0..2], v, .little);
}
pub fn wr32(blob: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, blob[off..][0..4], v, .little);
}
pub fn wr64(blob: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, blob[off..][0..8], v, .little);
}

/// Hash of an entry's full name (`Table.key`) for the open-addressing index.
pub fn nameHash(name: []const u8) u64 {
    return hash.fnv64(name);
}

/// FNV-1a 64 over the whole blob with the content-hash field itself read as zero.
pub fn contentHash(blob: []const u8) u64 {
    var hasher: hash.Fnv64 = .{};
    hasher.bytes(blob[0..h.content_hash]);
    hasher.bytes(&.{ 0, 0, 0, 0, 0, 0, 0, 0 });
    hasher.bytes(blob[h.content_hash + 8 ..]);
    return hasher.final();
}

/// Fingerprint of the ordered table and key lists and each entry's source-language argument mask. Stored in the blob and exported by the generated module.
pub fn schemaHash(tables: anytype) u64 {
    var hasher: hash.Fnv64 = .{};
    hasher.int(@as(u32, @intCast(tables.len)));
    for (tables) |table| {
        hasher.bytesFramed(table.name);
        hasher.int(@as(u32, @intCast(table.entries.len)));
        for (table.entries) |entry| {
            hasher.bytesFramed(entry.key);
            // The accessors generated from dynamic.json depend on which `{n}` an entry takes.
            hasher.int(entry.source_arg_mask orelse markup.argMask(entry.markup));
            // A plural key has another accessor (it also returns the category), so it is part of the schema.
            if (entry.plural) |p| hasher.int(@as(u32, p.count_arg) + 1);
        }
    }
    return hasher.final();
}
