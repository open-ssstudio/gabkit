//! Writes a locale blob. Used by the baker and by tests; the runtime never allocates. The output is deterministic:
//! the same spec always produces the same bytes.

const std = @import("std");
const format = @import("layout.zig");
const markup_mod = @import("markup.zig");
const numfmt = @import("gk_numfmt");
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
    tables: []const TableSpec,
    links: []const LinkSpec = &.{},
};

pub const Error = error{ OutOfMemory, TooLarge, UnknownLinkTable, BadNumberSymbols };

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
    for (spec.tables) |t| {
        entry_count += t.entries.len;
        for (t.entries) |en| {
            if (markup_mod.hasSpec(en.markup)) uses_numbers = true;
        }
    }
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
            const mask = markup_mod.argMask(en.markup);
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
            format.wr32(rec, format.e.variants, 0);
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
    const pool_off = std.mem.alignForward(usize, links_off + links.items.len, 8);
    const total = pool_off + pool.bytes.items.len;
    if (total > std.math.maxInt(u32)) return error.TooLarge;

    const out = try a.alloc(u8, total);
    @memset(out, 0);
    @memcpy(out[0..4], &format.magic);
    format.wr16(out, format.h.version, format.version);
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
    format.wr32(out, format.h.variants_off, 0);
    format.wr32(out, format.h.variants_count, 0);
    format.wr32(out, format.h.pool_off, @intCast(pool_off));
    format.wr32(out, format.h.pool_len, @intCast(pool.bytes.items.len));
    format.wr64(out, format.h.schema_hash, format.schemaHash(spec.tables));
    @memcpy(out[tables_off..][0..tables.len], tables);
    @memcpy(out[entries_off..][0..entries.len], entries);
    @memcpy(out[index_off..][0..index.len], index);
    @memcpy(out[links_off..][0..links.items.len], links.items);
    @memcpy(out[pool_off..][0..pool.bytes.items.len], pool.bytes.items);
    format.wr64(out, format.h.content_hash, format.contentHash(out));
    return out;
}

const LinkOrder = struct { spec: []const LinkSpec, tables: []const TableSpec };
