//! gk_loc: a localization string catalog over zero-copy locale blobs baked by `gk-loc-bake` from Lokate's
//! GabKit-mode output. Lookups and formatting never allocate. See docs/loc.md and docs/formats/loc.md.
//!
//! Game rules emit string ids, never text. A key is the generated per-table enum (compile-time safe), a dense
//! `Id`, or the entry name `Table.key`. The text engine's rich-text parsing is not here: the UI side
//! (`gk_ui.LocBridge`) parses each locale's markup once when the locale changes.

const std = @import("std");
const hash = @import("gk_hash");

pub const layout = @import("layout.zig");
pub const markup = @import("markup.zig");
pub const builder = @import("builder.zig");
/// CLDR plural categories and rules (`Category`, `Rules`, `Operands`).
pub const plural = @import("plural.zig");
/// The plural form a number selects.
pub const Category = plural.Category;
pub const Builder = builder;
/// Number formatting (`{n:SPEC}`), re-exported so a game needs no second import.
pub const numfmt = @import("gk_numfmt");

/// A dense entry id: tables in name order, keys in source order.
pub const Id = u32;
pub const Fallback = enum { source_language, key };

/// One `{n}` or `{n:SPEC}` argument. The type is chosen by the generated accessor from `dynamic.json`.
pub const Arg = union(enum) { int: i64, float: f64, bool: bool, string: []const u8 };

/// Argument strings for `NodeHandle.setTextArgs`. The same type as `rich.Arguments`.
pub const TextArgs = [10]?[]const u8;

pub const FormatError = error{ NoSpaceLeft, MissingArgument };
pub const LoadError = error{ CorruptData, VersionMismatch, UnsupportedVariants, SchemaMismatch };

const log = std.log.scoped(.gk_loc);

pub const Link = struct { type: []const u8, id: []const u8 };

/// A zero-copy view of one locale blob. Keep the blob alive and unchanged while the catalog is in use.
pub const Catalog = struct {
    blob: []const u8,
    entry_count: u32,
    table_count: u32,
    tables_off: u32,
    entries_off: u32,
    index_off: u32,
    index_slots: u32,
    links_off: u32,
    links_len: u32,
    pool_off: u32,
    flags: u16,
    /// Version 2: where the plural records start, how many keys are plural, and the locale's rules (empty when none).
    variants_off: u32 = 0,
    variants_count: u32 = 0,
    plural_rules: plural.Rules = .{},
    /// The locale's number symbols for `{n:SPEC}`; borrows the blob.
    numbers: numfmt.Symbols = .{},
    log_state: LogState = .{},

    /// Dev-build diagnostics (on when `std.debug.runtime_safety`; `setLogging` overrides either way).
    ///
    /// - A missing translation is logged once per entry. One bit per entry id records it: ids below
    ///   `inline_log_ids` (4096) use storage inside the catalog; a larger catalog gives `setLogBuffer` a caller buffer
    ///   of `logWords()` words. An id that does not fit is not logged, and a single "further missing translations are
    ///   not reported" line says so, once.
    /// - A `textByName` name that is not in the catalog is logged once per name while it is among the last 16 distinct
    ///   unknown names; an older name that comes back after 16 others is logged again.
    /// - `emitted` counts the lines logged since load; tests and tools read it.
    pub const LogState = struct {
        enabled: bool = std.debug.runtime_safety,
        inline_seen: [inline_log_words]u64 = @splat(0),
        /// Caller storage from `setLogBuffer`; used instead of `inline_seen` when set.
        external: []u64 = &.{},
        unknown: [16]u64 = @splat(0),
        unknown_next: u8 = 0,
        overflow_reported: bool = false,
        emitted: u32 = 0,

        const Mark = enum { fresh, seen, overflow_first, overflow };

        fn words(s: *LogState) []u64 {
            return if (s.external.len != 0) s.external else &s.inline_seen;
        }

        fn markMissing(s: *LogState, id: u32) Mark {
            if (!s.enabled) return .seen;
            const w = s.words();
            const word = id / 64;
            if (word >= w.len) {
                if (s.overflow_reported) return .overflow;
                s.overflow_reported = true;
                s.emitted += 1;
                return .overflow_first;
            }
            const bit = @as(u64, 1) << @intCast(id % 64);
            if (w[word] & bit != 0) return .seen;
            w[word] |= bit;
            s.emitted += 1;
            return .fresh;
        }

        fn markUnknown(s: *LogState, key: u64) bool {
            if (!s.enabled) return false;
            for (s.unknown) |k| if (k == key) return false;
            s.unknown[s.unknown_next] = key;
            s.unknown_next = (s.unknown_next + 1) % @as(u8, s.unknown.len);
            s.emitted += 1;
            return true;
        }
    };
    pub const inline_log_words = 64;
    pub const inline_log_ids = inline_log_words * 64;

    pub fn load(blob: []const u8) LoadError!Catalog {
        const f = layout;
        if (blob.len < f.header_size) return error.CorruptData;
        if (!std.mem.eql(u8, blob[0..4], &f.magic)) return error.CorruptData;
        const version = f.rd16(blob, f.h.version);
        if (version != f.version and version != f.version_plurals) return error.VersionMismatch;
        const flags = f.rd16(blob, f.h.flags);
        if (flags & ~f.HeaderFlags.known != 0) return error.CorruptData;
        const variants_off = f.rd32(blob, f.h.variants_off);
        const variants_count = f.rd32(blob, f.h.variants_count);
        if (version == f.version and (variants_count != 0 or variants_off != 0)) return error.UnsupportedVariants;
        if ((variants_count == 0) != (variants_off == 0)) return error.CorruptData;

        const entry_count = f.rd32(blob, f.h.entry_count);
        const table_count = f.rd32(blob, f.h.table_count);
        const slots = f.rd32(blob, f.h.index_slots);
        const pool_off = f.rd32(blob, f.h.pool_off);
        const pool_len = f.rd32(blob, f.h.pool_len);
        const links_off = f.rd32(blob, f.h.links_off);
        const links_len = f.rd32(blob, f.h.links_len);
        var c: Catalog = .{
            .blob = blob,
            .entry_count = entry_count,
            .table_count = table_count,
            .tables_off = f.rd32(blob, f.h.tables_off),
            .entries_off = f.rd32(blob, f.h.entries_off),
            .index_off = f.rd32(blob, f.h.index_off),
            .index_slots = slots,
            .links_off = links_off,
            .links_len = links_len,
            .pool_off = pool_off,
            .flags = flags,
            .variants_off = variants_off,
            .variants_count = variants_count,
        };
        if (pool_off + @as(u64, pool_len) != blob.len) return error.CorruptData;
        if (!inBounds(blob, c.tables_off, @as(u64, table_count) * f.table_size) or
            !inBounds(blob, c.entries_off, @as(u64, entry_count) * f.entry_size) or
            !inBounds(blob, c.index_off, @as(u64, slots) * 4) or
            !inBounds(blob, links_off, links_len)) return error.CorruptData;
        if (slots < 2 or !std.math.isPowerOfTwo(slots) or slots / 2 < entry_count) return error.CorruptData;
        if (c.pool(f.rd32(blob, f.h.locale_off), f.rd32(blob, f.h.locale_len)) == null or
            c.pool(f.rd32(blob, f.h.source_off), f.rd32(blob, f.h.source_len)) == null) return error.CorruptData;

        const numbers_off = f.rd32(blob, f.h.numbers_off);
        const numbers_len = f.rd32(blob, f.h.numbers_len);
        if (numbers_len == 0 and numbers_off != 0) return error.CorruptData;
        const number_bytes = c.pool(numbers_off, numbers_len) orelse return error.CorruptData;
        c.numbers = numfmt.Symbols.decode(number_bytes) orelse return error.CorruptData;

        const record_size = try c.checkVariants();

        var covered: u32 = 0;
        for (0..table_count) |t| {
            const row = blob[c.tables_off + t * f.table_size ..];
            if (c.pool(f.rd32(row, 0), f.rd32(row, 4)) == null) return error.CorruptData;
            const first = f.rd32(row, 8);
            const count = f.rd32(row, 12);
            if (first != covered or @as(u64, first) + count > entry_count) return error.CorruptData;
            covered += count;
        }
        if (covered != entry_count) return error.CorruptData;
        for (0..entry_count) |i| {
            const row = blob[c.entries_off + i * f.entry_size ..];
            if (c.pool(f.rd32(row, f.e.name_off), f.rd32(row, f.e.name_len)) == null or
                c.pool(f.rd32(row, f.e.markup_off), f.rd32(row, f.e.markup_len)) == null or
                c.pool(f.rd32(row, f.e.plain_off), f.rd32(row, f.e.plain_len)) == null) return error.CorruptData;
            if (f.rd16(row, f.e.flags) & ~f.EntryFlags.known != 0 or f.rd16(row, f.e.arg_mask) >= 1 << 10 or
                !c.validRecord(f.rd32(row, f.e.variants), record_size)) return error.CorruptData;
        }
        for (0..slots) |i| if (f.rd32(blob, c.index_off + i * 4) > entry_count) return error.CorruptData;
        try c.checkLinks();
        return c;
    }

    /// Checks the plural rules, the section bounds and every form of a version 2 blob; returns the size of one record
    /// (0 when there are none).
    fn checkVariants(c: *Catalog) LoadError!u32 {
        const f = layout;
        if (c.variants_count == 0) return 0;
        if (!inBounds(c.blob, c.variants_off, f.variants_prefix_size)) return error.CorruptData;
        const prefix = c.blob[c.variants_off..];
        inline for (.{ "zero", "one", "two", "few", "many" }, 0..) |rule_name, i| {
            @field(c.plural_rules, rule_name) = c.pool(f.rd32(prefix, i * 8), f.rd32(prefix, i * 8 + 4)) orelse return error.CorruptData;
        }
        if (!c.plural_rules.valid()) return error.CorruptData;
        const forms: u32 = @popCount(c.plural_rules.mask());
        const record_size = f.variant_header_size + forms * f.form_size;
        const total = f.variants_prefix_size + @as(u64, c.variants_count) * record_size;
        if (c.variants_off + total > c.pool_off) return error.CorruptData;
        for (0..c.variants_count) |r| {
            const record = c.blob[c.variants_off + f.variants_prefix_size + r * record_size ..];
            if (record[0] > 9 or record[1] != 0 or record[2] != 0 or record[3] != 0) return error.CorruptData;
            for (0..forms) |i| {
                const slot = record[f.variant_header_size + i * f.form_size ..];
                if (c.pool(f.rd32(slot, f.form.markup_off), f.rd32(slot, f.form.markup_len)) == null or
                    c.pool(f.rd32(slot, f.form.plain_off), f.rd32(slot, f.form.plain_len)) == null or
                    f.rd16(slot, f.form.flags) & ~f.EntryFlags.known != 0 or
                    f.rd16(slot, f.form.arg_mask) >= 1 << 10) return error.CorruptData;
            }
        }
        return record_size;
    }

    /// An entry's `variants` field: 0, or the offset of one of the section's records.
    fn validRecord(c: *const Catalog, offset: u32, record_size: u32) bool {
        if (offset == 0) return true;
        if (c.variants_count == 0 or offset < layout.variants_prefix_size) return false;
        const rel = offset - layout.variants_prefix_size;
        return rel % record_size == 0 and rel / record_size < c.variants_count;
    }

    fn inBounds(blob: []const u8, off: u64, len: u64) bool {
        return off + len <= blob.len;
    }

    fn checkLinks(c: *const Catalog) LoadError!void {
        const f = layout;
        if (c.links_len == 0) return;
        if (c.links_len < f.links_prefix_size) return error.CorruptData;
        const sources = f.rd32(c.blob, c.links_off);
        const targets = f.rd32(c.blob, c.links_off + 4);
        const need = f.links_prefix_size + @as(u64, sources) * f.link_source_size + @as(u64, targets) * f.link_target_size;
        if (need != c.links_len) return error.CorruptData;
        for (0..sources) |i| {
            const row = c.blob[c.links_off + f.links_prefix_size + i * f.link_source_size ..];
            if (f.rd32(row, 0) >= c.table_count or c.pool(f.rd32(row, 4), f.rd32(row, 8)) == null or
                c.pool(f.rd32(row, 12), f.rd32(row, 16)) == null or
                @as(u64, f.rd32(row, 20)) + f.rd32(row, 24) > targets) return error.CorruptData;
        }
        const base = c.links_off + f.links_prefix_size + sources * f.link_source_size;
        for (0..targets) |i| {
            const row = c.blob[base + i * f.link_target_size ..];
            if (c.pool(f.rd32(row, 0), f.rd32(row, 4)) == null or c.pool(f.rd32(row, 8), f.rd32(row, 12)) == null)
                return error.CorruptData;
        }
    }

    fn pool(c: *const Catalog, off: u32, len: u32) ?[]const u8 {
        const pool_len = c.blob.len - c.pool_off;
        if (@as(u64, off) + len > pool_len) return null;
        return c.blob[c.pool_off + off ..][0..len];
    }

    /// The locale code, for example `vi-VN`.
    pub fn locale(c: *const Catalog) []const u8 {
        return c.pool(layout.rd32(c.blob, layout.h.locale_off), layout.rd32(c.blob, layout.h.locale_len)).?;
    }

    pub fn sourceLocale(c: *const Catalog) []const u8 {
        return c.pool(layout.rd32(c.blob, layout.h.source_off), layout.rd32(c.blob, layout.h.source_len)).?;
    }

    /// The locale's decimal and group separators and percent pattern (defaults when the language gave none).
    pub fn numberSymbols(c: *const Catalog) numfmt.Symbols {
        return c.numbers;
    }

    pub fn isPseudo(c: *const Catalog) bool {
        return c.flags & layout.HeaderFlags.pseudo != 0;
    }

    /// What a missing entry shows, as baked.
    pub fn fallback(c: *const Catalog) Fallback {
        return if (c.flags & layout.HeaderFlags.fallback_key != 0) .key else .source_language;
    }

    pub fn schemaHash(c: *const Catalog) u64 {
        return layout.rd64(c.blob, layout.h.schema_hash);
    }

    /// Recompute the content hash over the whole blob, header included (O(size)); load only checks structure.
    pub fn verify(c: *const Catalog) bool {
        return layout.rd64(c.blob, layout.h.content_hash) == layout.contentHash(c.blob);
    }

    pub fn setLogging(c: *Catalog, on: bool) void {
        c.log_state.enabled = on;
    }

    pub fn entryCount(c: *const Catalog) u32 {
        return c.entry_count;
    }

    pub fn tableCount(c: *const Catalog) u32 {
        return c.table_count;
    }

    pub fn tableName(c: *const Catalog, table: u32) []const u8 {
        std.debug.assert(table < c.table_count);
        const row = c.blob[c.tables_off + table * layout.table_size ..];
        return c.pool(layout.rd32(row, 0), layout.rd32(row, 4)).?;
    }

    pub fn tableIndex(c: *const Catalog, table_name: []const u8) ?u32 {
        for (0..c.table_count) |t| if (std.mem.eql(u8, c.tableName(@intCast(t)), table_name)) return @intCast(t);
        return null;
    }

    /// The id range `[first, first + count)` of a table.
    pub fn tableRange(c: *const Catalog, table: u32) struct { first: Id, count: u32 } {
        const row = c.blob[c.tables_off + table * layout.table_size ..];
        return .{ .first = layout.rd32(row, 8), .count = layout.rd32(row, 12) };
    }

    fn rec(c: *const Catalog, id: Id) []const u8 {
        std.debug.assert(id < c.entry_count);
        return c.blob[c.entries_off + @as(usize, id) * layout.entry_size ..][0..layout.entry_size];
    }

    /// The entry's full name, `Table.key`.
    pub fn name(c: *const Catalog, id: Id) []const u8 {
        const r = c.rec(id);
        return c.pool(layout.rd32(r, layout.e.name_off), layout.rd32(r, layout.e.name_len)).?;
    }

    /// The entry's GKRT source text, after the baked fallback.
    pub fn markupOf(c: *const Catalog, id: Id) []const u8 {
        const r = c.rec(id);
        return c.pool(layout.rd32(r, layout.e.markup_off), layout.rd32(r, layout.e.markup_len)).?;
    }

    /// The text without tags or escapes. Arguments stay as `{n}`; use `format` to substitute them.
    pub fn plain(c: *const Catalog, id: Id) []const u8 {
        const r = c.rec(id);
        return c.pool(layout.rd32(r, layout.e.plain_off), layout.rd32(r, layout.e.plain_len)).?;
    }

    pub fn isMissing(c: *const Catalog, id: Id) bool {
        return layout.rd16(c.rec(id), layout.e.flags) & layout.EntryFlags.missing != 0;
    }

    /// Bits 0..9: the argument indices the entry uses.
    pub fn argMask(c: *const Catalog, id: Id) u16 {
        return layout.rd16(c.rec(id), layout.e.arg_mask);
    }

    /// Whether the entry has plural forms (its key had `#one`, `#other` and the like rows in the source sheet).
    pub fn isPlural(c: *const Catalog, id: Id) bool {
        return layout.rd32(c.rec(id), layout.e.variants) != 0;
    }

    /// The argument `{n}` whose number picks the entry's form, or null when the entry is not plural.
    pub fn countArg(c: *const Catalog, id: Id) ?u8 {
        const offset = layout.rd32(c.rec(id), layout.e.variants);
        return if (offset == 0) null else c.blob[c.variants_off + offset];
    }

    /// The locale's plural rules; the categories it has are `pluralRules().mask()`. A catalog with no plural entry
    /// reports only `other`.
    pub fn pluralRules(c: *const Catalog) plural.Rules {
        return c.plural_rules;
    }

    const Form = struct { markup: []const u8, plain: []const u8 };

    /// The form of a plural entry for `category`; a category the locale does not have shows `other`. Null for an entry
    /// that is not plural.
    fn formOf(c: *const Catalog, id: Id, category_: Category) ?Form {
        const offset = layout.rd32(c.rec(id), layout.e.variants);
        if (offset == 0) return null;
        const mask = c.plural_rules.mask();
        const wanted = @as(u8, 1) << @intFromEnum(category_);
        const bit = if (mask & wanted != 0) wanted else @as(u8, 1) << @intFromEnum(Category.other);
        const index: usize = @popCount(mask & (bit - 1));
        const slot = c.blob[c.variants_off + offset + layout.variant_header_size + index * layout.form_size ..];
        return .{
            .markup = c.pool(layout.rd32(slot, layout.form.markup_off), layout.rd32(slot, layout.form.markup_len)).?,
            .plain = c.pool(layout.rd32(slot, layout.form.plain_off), layout.rd32(slot, layout.form.plain_len)).?,
        };
    }

    /// The markup of the entry's form for `category` (`markupOf` for an entry that is not plural).
    pub fn pluralMarkup(c: *const Catalog, id: Id, category_: Category) []const u8 {
        return if (c.formOf(id, category_)) |f| f.markup else c.markupOf(id);
    }

    /// The plain text of the entry's form for `category` (`plain` for an entry that is not plural).
    pub fn pluralPlain(c: *const Catalog, id: Id, category_: Category) []const u8 {
        return if (c.formOf(id, category_)) |f| f.plain else c.plain(id);
    }

    fn categoryOf(c: *const Catalog, id: Id, count: numfmt.Value) Category {
        const arg = c.countArg(id) orelse return .other;
        // The `other` form decides how the number is shown, so it decides the visible fraction digits.
        const spec = markup.specOf(c.markupOf(id), arg) orelse "";
        return c.plural_rules.select(plural.Operands.of(count, spec));
    }

    /// The category `count` selects for the entry in this locale; `other` when the entry is not plural. A count shown
    /// with a specifier (`{0:F1}`) is judged as shown: 1 with `F1` reads "1.0", which English counts as `other`.
    pub fn category(c: *const Catalog, key: anytype, count: numfmt.Value) Category {
        return c.categoryOf(c.idOf(key), count);
    }

    /// The markup `format` uses: the form the count argument selects, or the only markup when the entry is not plural.
    /// A count that is missing or is not a number selects `other`.
    fn markupFor(c: *const Catalog, id: Id, args: []const Arg) []const u8 {
        const index = c.countArg(id) orelse return c.markupOf(id);
        if (index >= args.len) return c.markupOf(id);
        const value: numfmt.Value = switch (args[index]) {
            .int => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .bool, .string => return c.markupOf(id),
        };
        return c.pluralMarkup(id, c.categoryOf(id, value));
    }

    /// The dense id of an entry named `Table.key`, or null. No allocation.
    pub fn find(c: *const Catalog, entry_name: []const u8) ?Id {
        const mask = c.index_slots - 1;
        var slot: u32 = @intCast(layout.nameHash(entry_name) & mask);
        // Bounded so a damaged index with no empty slot cannot loop forever.
        for (0..c.index_slots) |_| {
            const v = layout.rd32(c.blob, c.index_off + @as(usize, slot) * 4);
            if (v == 0) return null;
            if (std.mem.eql(u8, c.name(v - 1), entry_name)) return v - 1;
            slot = (slot + 1) & mask;
        }
        return null;
    }

    /// Convert a generated enum key (a type with a `gk_loc_base` constant), or an `Id`, to an id.
    pub fn idOf(c: *const Catalog, key: anytype) Id {
        const T = @TypeOf(key);
        const id: Id = switch (@typeInfo(T)) {
            .@"enum" => T.gk_loc_base + @backingInt(key),
            .int, .comptime_int => key,
            else => @compileError("loc key must be a generated key enum or an Id, not " ++ @typeName(T)),
        };
        std.debug.assert(id < c.entry_count);
        return id;
    }

    /// Note a use of the entry: in dev builds a missing translation is logged once (see `LogState`).
    pub fn noteUse(c: *Catalog, id: Id) void {
        if (!c.isMissing(id)) return;
        switch (c.log_state.markMissing(id)) {
            .seen, .overflow => {},
            .fresh => log.warn("missing translation for '{s}' in {s}; showing the {s}", .{
                c.name(id),
                c.locale(),
                if (c.fallback() == .key) "key" else "source-language text",
            }),
            .overflow_first => log.warn("further missing translations in {s} are not reported: the catalog has more than {d} entries; give it a larger buffer with setLogBuffer", .{ c.locale(), c.log_state.words().len * 64 }),
        }
    }

    /// Words a `setLogBuffer` buffer needs for this catalog.
    pub fn logWords(c: *const Catalog) usize {
        return (c.entry_count + 63) / 64;
    }

    /// Track missing-translation logging in caller storage instead of the catalog's own (4096 ids). The buffer must
    /// hold `logWords()` words and outlive the catalog; it is cleared here.
    pub fn setLogBuffer(c: *Catalog, buf: []u64) void {
        std.debug.assert(buf.len >= c.logWords());
        @memset(buf, 0);
        c.log_state.external = buf;
        c.log_state.overflow_reported = false;
    }

    /// The plain text of an entry. Never allocates. A missing translation shows the baked fallback.
    pub fn text(c: *Catalog, key: anytype) []const u8 {
        const id = c.idOf(key);
        c.noteUse(id);
        return c.plain(id);
    }

    /// The plain text of the form `count` selects, with `{n}` left as written (like `text`). Never allocates.
    /// An entry that is not plural gives its one text.
    pub fn pluralText(c: *Catalog, key: anytype, count: numfmt.Value) []const u8 {
        const id = c.idOf(key);
        c.noteUse(id);
        return c.pluralPlain(id, c.categoryOf(id, count));
    }

    /// Like `text` for a runtime name. A name that is not in the catalog comes back unchanged and is logged once.
    pub fn textByName(c: *Catalog, entry_name: []const u8) []const u8 {
        const id = c.find(entry_name) orelse {
            if (c.log_state.markUnknown(layout.nameHash(entry_name)))
                log.warn("unknown key '{s}' (not in the {s} catalog)", .{ entry_name, c.locale() });
            return entry_name;
        };
        c.noteUse(id);
        return c.plain(id);
    }

    /// Substitute `{n}` and `{n:SPEC}` arguments into the entry's text. A plural entry uses the form its count argument
    /// selects (see `countArg`). Numbers follow the specifier and this
    /// catalog's number symbols; arguments are inserted literally, never parsed, and the template decides their order,
    /// so a translation may reorder them.
    pub fn format(c: *Catalog, key: anytype, args: []const Arg, buf: []u8) FormatError![]u8 {
        const id = c.idOf(key);
        c.noteUse(id);
        return renderArgs(c.markupFor(id, args), args, c.numbers, buf);
    }

    /// The same arguments as finished strings for `NodeHandle.setTextArgs`: clears `out`, then writes argument `i`
    /// formatted with the specifier this entry gives index `i` and this catalog's number symbols. The strings live
    /// in `buf` (string arguments stay in the caller's own bytes); `setTextArgs` copies them.
    pub fn textArgs(c: *Catalog, key: anytype, args: []const Arg, out: *TextArgs, buf: []u8) FormatError!void {
        if (args.len > out.len) return error.MissingArgument; // arguments are indexed 0..9
        const id = c.idOf(key);
        c.noteUse(id);
        const template = c.markupFor(id, args);
        var w = ArgWriter.init(out, buf);
        w.symbols = c.numbers;
        for (args, 0..) |arg, i| try w.setFormatted(@intCast(i), arg, markup.specOf(template, @intCast(i)) orelse "");
    }

    /// Entries whose translation is missing, from `cursor` on; advance the cursor past the result.
    pub fn nextMissing(c: *const Catalog, cursor: *Id) ?Id {
        while (cursor.* < c.entry_count) {
            const id = cursor.*;
            cursor.* += 1;
            if (c.isMissing(id)) return id;
        }
        return null;
    }

    pub fn missingCount(c: *const Catalog) u32 {
        var n: u32 = 0;
        var cursor: Id = 0;
        while (c.nextMissing(&cursor)) |_| n += 1;
        return n;
    }

    pub const LinkTargets = struct {
        catalog: *const Catalog,
        first: u32,
        len: u32,

        pub fn at(t: LinkTargets, i: usize) Link {
            std.debug.assert(i < t.len);
            const base = t.catalog.links_off + layout.links_prefix_size +
                layout.rd32(t.catalog.blob, t.catalog.links_off) * layout.link_source_size;
            const r = t.catalog.blob[base + (t.first + i) * layout.link_target_size ..];
            return .{
                .type = t.catalog.pool(layout.rd32(r, 0), layout.rd32(r, 4)).?,
                .id = t.catalog.pool(layout.rd32(r, 8), layout.rd32(r, 12)).?,
            };
        }
    };

    /// The tooltip link targets recorded for a source row of a table (`<Table>.links.json`), or null.
    pub fn linkTargets(c: *const Catalog, table: []const u8, source_type: []const u8, source_id: []const u8) ?LinkTargets {
        if (c.links_len == 0) return null;
        const table_index = c.tableIndex(table) orelse return null;
        var lo: usize = 0;
        var hi: usize = layout.rd32(c.blob, c.links_off);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = c.blob[c.links_off + layout.links_prefix_size + mid * layout.link_source_size ..];
            const order = blk: {
                const t = layout.rd32(r, 0);
                if (t != table_index) break :blk std.math.order(t, table_index);
                const ty = c.pool(layout.rd32(r, 4), layout.rd32(r, 8)).?;
                const o1 = std.mem.order(u8, ty, source_type);
                if (o1 != .eq) break :blk o1;
                break :blk std.mem.order(u8, c.pool(layout.rd32(r, 12), layout.rd32(r, 16)).?, source_id);
            };
            switch (order) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ .catalog = c, .first = layout.rd32(r, 20), .len = layout.rd32(r, 24) },
            }
        }
        return null;
    }
};

/// Substitute arguments into markup, resolving escapes and dropping tags. Result is a slice of `buf`.
pub fn renderArgs(src: []const u8, args: []const Arg, symbols: numfmt.Symbols, buf: []u8) FormatError![]u8 {
    var n: usize = 0;
    var s: markup.Scanner = .{ .markup = src };
    while (s.next()) |piece| switch (piece) {
        .text => |t| {
            if (t.len > buf.len - n) return error.NoSpaceLeft;
            @memcpy(buf[n..][0..t.len], t);
            n += t.len;
        },
        .arg => |a| {
            if (a.index >= args.len) return error.MissingArgument;
            n += (try writeArgSpec(args[a.index], a.spec, symbols, buf[n..])).len;
        },
    };
    return buf[0..n];
}

/// Render one argument as text into `out`: integers in decimal, floats in the shortest form that reads back
/// exactly (`{d}`), booleans as `true` or `false`, strings unchanged.
pub fn writeArg(arg: Arg, out: []u8) FormatError![]u8 {
    return switch (arg) {
        .string => |s| blk: {
            if (s.len > out.len) return error.NoSpaceLeft;
            @memcpy(out[0..s.len], s);
            break :blk out[0..s.len];
        },
        .int => |v| std.fmt.bufPrint(out, "{d}", .{v}) catch return error.NoSpaceLeft,
        .float => |v| std.fmt.bufPrint(out, "{d}", .{v}) catch return error.NoSpaceLeft,
        .bool => |v| std.fmt.bufPrint(out, "{}", .{v}) catch return error.NoSpaceLeft,
    };
}

/// Like `writeArg`, but a number follows the specifier text (`F1`, `P`, `N2`, `D3`, `O2`; see docs/formats/rich-text.md)
/// and `symbols`. An empty specifier, or one on a bool or string, leaves the plain form: the baker only lets numbers
/// carry a specifier, and a blob it wrote never holds a bad one.
pub fn writeArgSpec(arg: Arg, spec_text: []const u8, symbols: numfmt.Symbols, out: []u8) FormatError![]u8 {
    const spec = numfmt.Spec.parse(spec_text) orelse return writeArg(arg, out);
    const value: numfmt.Value = switch (arg) {
        .int => |v| .{ .int = v },
        .float => |v| .{ .float = v },
        .bool, .string => return writeArg(arg, out),
    };
    return numfmt.format(out, spec, value, symbols) catch return error.NoSpaceLeft;
}

/// Fills a `TextArgs` for `NodeHandle.setTextArgs`. Numbers and booleans are formatted into `buf`; strings are
/// referenced, not copied. `setTextArgs` copies everything, so both may be reused right after.
pub const ArgWriter = struct {
    out: *TextArgs,
    buf: []u8,
    used: usize = 0,
    /// Used by `setFormatted`.
    symbols: numfmt.Symbols = .{},

    pub fn init(out: *TextArgs, buf: []u8) ArgWriter {
        out.* = @splat(null);
        return .{ .out = out, .buf = buf };
    }

    pub fn set(w: *ArgWriter, index: u8, arg: Arg) FormatError!void {
        return w.setFormatted(index, arg, "");
    }

    /// Like `set`, with the specifier text of the slot (empty for a plain `{n}`).
    pub fn setFormatted(w: *ArgWriter, index: u8, arg: Arg, spec: []const u8) FormatError!void {
        std.debug.assert(index < 10);
        switch (arg) {
            .string => |s| w.out[index] = s,
            else => {
                const text_out = try writeArgSpec(arg, spec, w.symbols, w.buf[w.used..]);
                w.out[index] = text_out;
                w.used += text_out.len;
            },
        }
    }
};

test {
    _ = @import("tests.zig");
    std.testing.refAllDecls(markup);
}
