//! Writes a locale blob. Used by the baker and by tests; the runtime never allocates. The output is deterministic:
//! the same spec always produces the same bytes.

const std = @import("std");
const format = @import("layout.zig");
const markup_mod = @import("markup.zig");
const numfmt = @import("gk_numfmt");
const plural_mod = @import("plural.zig");
const Allocator = std.mem.Allocator;

pub const EntrySpec = struct {
    key: []const u8,
    /// GKRT source text. Empty means an intentionally empty string.
    markup: []const u8,
    /// The locale had no translation and `markup` is the fallback text.
    missing: bool = false,
    /// The source-language `{n}` mask for the schema hash. Null takes it from `markup`, which is right for the
    /// source locale; the baker sets it for every locale so a `#Table.key` fallback does not change the schema.
    source_arg_mask: ?u16 = null,
    /// The plural forms of this key. `markup` is then the `other` form (what `text` shows) and `missing` is set when any
    /// form is missing.
    plural: ?Plural = null,
};

/// One form of a plural key.
pub const FormSpec = struct {
    /// The plural category this form is for.
    category: plural_mod.Category,
    /// GKRT source text of the form, as `EntrySpec.markup`.
    markup: []const u8,
    /// This form had no translation and `markup` is the fallback.
    missing: bool = false,
};

/// The plural forms of one key (`EntrySpec.plural`).
pub const Plural = struct {
    /// The argument whose value picks the form, `{0}` to `{9}`.
    count_arg: u8 = 0,
    /// Exactly the categories of `Spec.plural_rules`, in category order, `other` last.
    forms: []const FormSpec,
};

pub const TableSpec = struct {
    name: []const u8,
    entries: []const EntrySpec,
};

pub const LinkSpec = struct {
    table: []const u8,
    source_type: []const u8,
    source_id: []const u8,
    targets: []const Target,

    pub const Target = struct { type: []const u8, id: []const u8 };
};

pub const Spec = struct {
    locale: []const u8,
    source_locale: []const u8,
    fallback_key: bool = false,
    pseudo: bool = false,
    /// The locale's number symbols for `{n:SPEC}`; the defaults are stored as nothing.
    numbers: numfmt.Symbols = .{},
    /// The locale's plural rules, stored in the blob when any entry is plural.
    plural_rules: plural_mod.Rules = .{},
    tables: []const TableSpec,
    links: []const LinkSpec = &.{},
};

/// Why a blob could not be built. `BadPlural` means a plural key's forms do not match the locale's plural rules: a
/// category is missing, extra or out of order, or the count argument is past `{9}`. It is also returned when
/// `Spec.plural_rules` itself does not parse.
pub const Error = error{ OutOfMemory, TooLarge, UnknownLinkTable, BadNumberSymbols, BadPlural };

const Pool = struct {
    bytes: std.ArrayList(u8) = .empty,
    seen: std.StringHashMapUnmanaged(u32) = .empty,

    fn add(p: *Pool, a: Allocator, s: []const u8) Error!struct { off: u32, len: u32 } {
        if (s.len == 0) return .{ .off = 0, .len = 0 };
        const len = std.math.cast(u32, s.len) orelse return error.TooLarge;
        if (p.seen.get(s)) |off| return .{ .off = off, .len = len };
        const off = std.math.cast(u32, p.bytes.items.len) orelse return error.TooLarge;
        if (p.bytes.items.len + s.len > std.math.maxInt(u32)) return error.TooLarge;
        try p.bytes.appendSlice(a, s);
        // The key borrows the pool's own copy, which never moves because the map stores offsets only.
        try p.seen.put(a, try a.dupe(u8, s), off);
        return .{ .off = off, .len = len };
    }
};

fn lessLink(spec: []const LinkSpec, tables: []const TableSpec, a: usize, b: usize) bool {
    const x = spec[a];
    const y = spec[b];
    const tx = tableIndex(tables, x.table).?;
    const ty = tableIndex(tables, y.table).?;
    if (tx != ty) return tx < ty;
    switch (std.mem.order(u8, x.source_type, y.source_type)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return std.mem.order(u8, x.source_id, y.source_id) == .lt;
}

fn tableIndex(tables: []const TableSpec, name: []const u8) ?usize {
    for (tables, 0..) |t, i| if (std.mem.eql(u8, t.name, name)) return i;
    return null;
}

/// Build the blob. The result is owned by `a`; intermediate allocations also use `a`, so pass an arena.
pub fn build(a: Allocator, spec: Spec) Error![]u8 {
    var pool: Pool = .{};
    const locale = try pool.add(a, spec.locale);
    const source = try pool.add(a, spec.source_locale);
    if (spec.numbers.problem() != null) return error.BadNumberSymbols;
    var number_bytes: [3 * numfmt.Symbols.percent_max]u8 = undefined;
    const numbers = if (spec.numbers.isDefault()) try pool.add(a, "") else try pool.add(a, spec.numbers.encode(&number_bytes));

    var entry_count: usize = 0;
    var uses_numbers = !spec.numbers.isDefault();
    const rules_mask = spec.plural_rules.mask();
    var plural_count: u32 = 0;
    for (spec.tables) |t| {
        entry_count += t.entries.len;
        for (t.entries) |en| {
            if (markup_mod.hasSpec(en.markup)) uses_numbers = true;
            const p = en.plural orelse continue;
            plural_count += 1;
            if (p.count_arg > 9 or p.forms.len != @popCount(rules_mask)) return error.BadPlural;
            var expect: u8 = 0;
            for (p.forms) |form| {
                const bit = @as(u8, 1) << @intFromEnum(form.category);
                if (bit <= expect) return error.BadPlural; // not in category order, or a repeat
                expect |= bit;
                if (markup_mod.hasSpec(form.markup)) uses_numbers = true;
            }
            if (expect != rules_mask) return error.BadPlural;
        }
    }
    if (!spec.plural_rules.valid()) return error.BadPlural;
    const form_count: usize = @popCount(rules_mask);
    const record_size = format.variant_header_size + form_count * format.form_size;
    const variants = try a.alloc(u8, if (plural_count == 0) 0 else format.variants_prefix_size + plural_count * record_size);
    @memset(variants, 0);
    var next_record: u32 = format.variants_prefix_size;
    if (plural_count != 0) for ([_]plural_mod.Category{ .zero, .one, .two, .few, .many }, 0..) |c, i| {
        const rule = try pool.add(a, spec.plural_rules.text(c));
        format.wr32(variants, i * 8, rule.off);
        format.wr32(variants, i * 8 + 4, rule.len);
    };
    if (entry_count > std.math.maxInt(u32) / 2 or spec.tables.len > std.math.maxInt(u32)) return error.TooLarge;

    const tables = try a.alloc(u8, spec.tables.len * format.table_size);
    const entries = try a.alloc(u8, entry_count * format.entry_size);
    var plain_buf: std.ArrayList(u8) = .empty;
    var name_buf: std.ArrayList(u8) = .empty;
    var id: u32 = 0;
    for (spec.tables, 0..) |t, ti| {
        const tname = try pool.add(a, t.name);
        const row = tables[ti * format.table_size ..][0..format.table_size];
        format.wr32(row, 0, tname.off);
        format.wr32(row, 4, tname.len);
        format.wr32(row, 8, id);
        format.wr32(row, 12, @intCast(t.entries.len));
        for (t.entries) |en| {
            name_buf.clearRetainingCapacity();
            try name_buf.appendSlice(a, t.name);
            try name_buf.append(a, '.');
            try name_buf.appendSlice(a, en.key);
            const name = try pool.add(a, name_buf.items);
            const mk = try pool.add(a, en.markup);
            try plain_buf.resize(a, en.markup.len);
            const plain_text = markup_mod.plain(en.markup, plain_buf.items);
            const plain = if (std.mem.eql(u8, plain_text, en.markup)) mk else try pool.add(a, plain_text);
            var mask = markup_mod.argMask(en.markup);
            var variant_offset: u32 = 0;
            if (en.plural) |p| {
                variant_offset = next_record;
                const record = variants[next_record..][0..record_size];
                next_record += @intCast(record_size);
                record[0] = p.count_arg;
                for (p.forms, 0..) |form, fi| {
                    const fm = try pool.add(a, form.markup);
                    try plain_buf.resize(a, form.markup.len);
                    const form_plain = markup_mod.plain(form.markup, plain_buf.items);
                    const fp = if (std.mem.eql(u8, form_plain, form.markup)) fm else try pool.add(a, form_plain);
                    const fmask = markup_mod.argMask(form.markup);
                    mask |= fmask;
                    var fflags: u16 = 0;
                    if (form.missing) fflags |= format.EntryFlags.missing;
                    if (fmask != 0) fflags |= format.EntryFlags.args;
                    if (!std.mem.eql(u8, form_plain, form.markup)) fflags |= format.EntryFlags.markup;
                    if (form.markup.len == 0 and !form.missing) fflags |= format.EntryFlags.empty;
                    const slot = record[format.variant_header_size + fi * format.form_size ..][0..format.form_size];
                    format.wr32(slot, format.form.markup_off, fm.off);
                    format.wr32(slot, format.form.markup_len, fm.len);
                    format.wr32(slot, format.form.plain_off, fp.off);
                    format.wr32(slot, format.form.plain_len, fp.len);
                    format.wr16(slot, format.form.flags, fflags);
                    format.wr16(slot, format.form.arg_mask, fmask);
                }
            }
            var flags: u16 = 0;
            if (en.missing) flags |= format.EntryFlags.missing;
            if (mask != 0) flags |= format.EntryFlags.args;
            if (!std.mem.eql(u8, plain_text, en.markup)) flags |= format.EntryFlags.markup;
            if (en.markup.len == 0 and !en.missing) flags |= format.EntryFlags.empty;
            const rec = entries[id * format.entry_size ..][0..format.entry_size];
            format.wr32(rec, format.e.name_off, name.off);
            format.wr32(rec, format.e.name_len, name.len);
            format.wr32(rec, format.e.markup_off, mk.off);
            format.wr32(rec, format.e.markup_len, mk.len);
            format.wr32(rec, format.e.plain_off, plain.off);
            format.wr32(rec, format.e.plain_len, plain.len);
            format.wr16(rec, format.e.flags, flags);
            format.wr16(rec, format.e.arg_mask, mask);
            format.wr32(rec, format.e.variants, variant_offset);
            id += 1;
        }
    }

    // Open-addressing index: slot holds entry id + 1, 0 is empty. At most half full.
    var slots: usize = 2;
    while (slots < entry_count * 2) slots *= 2;
    const index = try a.alloc(u8, slots * 4);
    @memset(index, 0);
    {
        var eid: u32 = 0;
        while (eid < entry_count) : (eid += 1) {
            const rec = entries[eid * format.entry_size ..][0..format.entry_size];
            const name = pool.bytes.items[format.rd32(rec, format.e.name_off)..][0..format.rd32(rec, format.e.name_len)];
            var slot: usize = @intCast(format.nameHash(name) & (slots - 1));
            while (format.rd32(index, slot * 4) != 0) slot = (slot + 1) & (slots - 1);
            format.wr32(index, slot * 4, eid + 1);
        }
    }

    // Links: sources sorted by (table, type, id).
    var links: std.ArrayList(u8) = .empty;
    if (spec.links.len != 0) {
        for (spec.links) |l| if (tableIndex(spec.tables, l.table) == null) return error.UnknownLinkTable;
        const order = try a.alloc(usize, spec.links.len);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, LinkOrder{ .spec = spec.links, .tables = spec.tables }, struct {
            fn less(ctx: LinkOrder, x: usize, y: usize) bool {
                return lessLink(ctx.spec, ctx.tables, x, y);
            }
        }.less);
        var target_total: usize = 0;
        for (spec.links) |l| target_total += l.targets.len;
        const sources = try a.alloc(u8, spec.links.len * format.link_source_size);
        const targets = try a.alloc(u8, target_total * format.link_target_size);
        var ti: u32 = 0;
        for (order, 0..) |src_index, si| {
            const l = spec.links[src_index];
            const rec = sources[si * format.link_source_size ..][0..format.link_source_size];
            const ty = try pool.add(a, l.source_type);
            const sid = try pool.add(a, l.source_id);
            format.wr32(rec, 0, @intCast(tableIndex(spec.tables, l.table).?));
            format.wr32(rec, 4, ty.off);
            format.wr32(rec, 8, ty.len);
            format.wr32(rec, 12, sid.off);
            format.wr32(rec, 16, sid.len);
            format.wr32(rec, 20, ti);
            format.wr32(rec, 24, @intCast(l.targets.len));
            for (l.targets) |tg| {
                const trec = targets[ti * format.link_target_size ..][0..format.link_target_size];
                const tty = try pool.add(a, tg.type);
                const tid = try pool.add(a, tg.id);
                format.wr32(trec, 0, tty.off);
                format.wr32(trec, 4, tty.len);
                format.wr32(trec, 8, tid.off);
                format.wr32(trec, 12, tid.len);
                ti += 1;
            }
        }
        try links.resize(a, format.links_prefix_size);
        format.wr32(links.items, 0, @intCast(spec.links.len));
        format.wr32(links.items, 4, @intCast(target_total));
        try links.appendSlice(a, sources);
        try links.appendSlice(a, targets);
    }

    // Sections follow the header in this order, each padded to 8 bytes; the pool is last.
    const tables_off = format.header_size;
    const entries_off = std.mem.alignForward(usize, tables_off + tables.len, 8);
    const index_off = std.mem.alignForward(usize, entries_off + entries.len, 8);
    const links_off = std.mem.alignForward(usize, index_off + index.len, 8);
    const variants_off = std.mem.alignForward(usize, links_off + links.items.len, 8);
    const pool_off = std.mem.alignForward(usize, variants_off + variants.len, 8);
    const total = pool_off + pool.bytes.items.len;
    if (total > std.math.maxInt(u32)) return error.TooLarge;

    const out = try a.alloc(u8, total);
    @memset(out, 0);
    @memcpy(out[0..4], &format.magic);
    format.wr16(out, format.h.version, if (plural_count == 0) format.version else format.version_plurals);
    var flags: u16 = 0;
    if (spec.fallback_key) flags |= format.HeaderFlags.fallback_key;
    if (spec.pseudo) flags |= format.HeaderFlags.pseudo;
    if (uses_numbers) flags |= format.HeaderFlags.numbers;
    format.wr16(out, format.h.flags, flags);
    format.wr32(out, format.h.locale_off, locale.off);
    format.wr32(out, format.h.locale_len, locale.len);
    format.wr32(out, format.h.source_off, source.off);
    format.wr32(out, format.h.source_len, source.len);
    format.wr32(out, format.h.numbers_off, numbers.off);
    format.wr32(out, format.h.numbers_len, numbers.len);
    format.wr32(out, format.h.entry_count, @intCast(entry_count));
    format.wr32(out, format.h.table_count, @intCast(spec.tables.len));
    format.wr32(out, format.h.tables_off, @intCast(tables_off));
    format.wr32(out, format.h.entries_off, @intCast(entries_off));
    format.wr32(out, format.h.index_off, @intCast(index_off));
    format.wr32(out, format.h.index_slots, @intCast(slots));
    format.wr32(out, format.h.links_off, @intCast(links_off));
    format.wr32(out, format.h.links_len, @intCast(links.items.len));
    format.wr32(out, format.h.variants_off, if (plural_count == 0) 0 else @intCast(variants_off));
    format.wr32(out, format.h.variants_count, plural_count);
    format.wr32(out, format.h.pool_off, @intCast(pool_off));
    format.wr32(out, format.h.pool_len, @intCast(pool.bytes.items.len));
    format.wr64(out, format.h.schema_hash, format.schemaHash(spec.tables));
    @memcpy(out[tables_off..][0..tables.len], tables);
    @memcpy(out[entries_off..][0..entries.len], entries);
    @memcpy(out[index_off..][0..index.len], index);
    @memcpy(out[links_off..][0..links.items.len], links.items);
    @memcpy(out[variants_off..][0..variants.len], variants);
    @memcpy(out[pool_off..][0..pool.bytes.items.len], pool.bytes.items);
    format.wr64(out, format.h.content_hash, format.contentHash(out));
    return out;
}

const LinkOrder = struct { spec: []const LinkSpec, tables: []const TableSpec };
