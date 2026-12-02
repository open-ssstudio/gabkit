//! `diff`: the differing leaf values of two Worlds of the same type, bounded and allocation-free. Compared exactly as
//! the world hash reads them (`snapshot.hash`): two Worlds with equal hashes have no differences, and the converse
//! holds except for what the hash leaves out (runtime capacity, container layout, spawn counters, the contents of free
//! rows). It costs about one hash: a plain-data row or struct is compared as bytes or values first, and nothing is
//! formatted or walked into for equal values.
//!
//! Paths follow the World path syntax (`path.zig`, docs/world.md "Paths"):
//!   - struct fields and flag bits `battle.wave`, `flags.burning`; array and vector elements `grid[4].cost`;
//!   - an optional is transparent (`note`); null against present is one difference at its path (`null` / `present`);
//!   - a union reads through its active variant (`mode.chase`); different tags are one difference at the union's path;
//!   - a row of a table or list is `units#12.pos.x`: the slot index of a table, the element index of a list;
//!   - a row live in one World and free in the other is one difference at `units#12` (`live` / `free`); a slot whose
//!     generation differs is `units#12.gen`; `units.len` is the slots used (a table) or the length (a list);
//!     `units.free` is the first place the two free lists (the reuse order) part.
//!
//! `skip` holds paths not to compare, with everything under them. A skip path S matches a node when S equals the
//! node's path or is a prefix of it up to a `.`, `[` or `#` boundary, in any of these spellings:
//!   - the restore report's (`schema.Report`, `PathList`): it starts with the World type's short name, writes a row
//!     as its type (`W.units.Unit.hp`), every array or vector element as `[]` and an optional's payload as `.?`;
//!   - the same without the World name, rows, `[]` and `.?` (`units.hp`, `grid.cost`): that field of every row or
//!     element;
//!   - the diff path itself (`units#12.hp`, `grid[4].cost`).

const std = @import("std");
const registry = @import("registry.zig");
const codec = @import("codec.zig");

/// A fixed text: `n` bytes and a length. A longer value is cut at `n` bytes.
pub fn Text(comptime n: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = n;

        buf: [n]u8 = @splat(0),
        len: std.math.IntFittingRange(0, n) = 0,

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        /// Replace the content with `s`, cut at `n` bytes.
        pub fn set(self: *Self, s: []const u8) void {
            const m = @min(s.len, n);
            @memcpy(self.buf[0..m], s[0..m]);
            self.len = @intCast(m);
        }

        /// Replace the content with the formatted text, cut at `n` bytes.
        pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) void {
            var w = std.Io.Writer.fixed(&self.buf);
            w.print(fmt, args) catch {}; // a full buffer is the cut
            self.len = @intCast(@min(w.end, n));
        }

        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }
    };
}

pub const Difference = struct {
    /// The path (see the file comment), cut at 160 bytes.
    path: Text(160) = .{},
    /// The two values, `a` and `b` of the call, cut at 48 bytes.
    a: Text(48) = .{},
    b: Text(48) = .{},
};

/// The cap callers use for `out`.
pub const max_differences = 32;

/// List the differing leaf values of the Worlds `a` and `b` point to (same type, const is fine) in field order, at most
/// `out.len` of them (the walk stops when `out` is full), skipping the paths in `skip` (see the file comment). Returns
/// the filled prefix of `out`. No allocation, no I/O.
pub fn diff(a: anytype, b: @TypeOf(a), skip: []const []const u8, out: []Difference) []const Difference {
    const World = @typeInfo(@TypeOf(a)).pointer.child;
    comptime registry.validate(World);
    var c: Ctx = .{ .out = out, .skip = skip };
    node(World, &c, comptime registry.shortName(@typeName(World)), "", a, b);
    return out[0..c.n];
}

const path_cap = 160;

const Ctx = struct {
    out: []Difference,
    skip: []const []const u8,
    n: usize = 0,
    path: [path_cap]u8 = undefined,
    plen: usize = 0,

    fn full(c: *const Ctx) bool {
        return c.n >= c.out.len;
    }

    /// Append `.name` (just `name` at the root); returns the length to `pop` back to.
    fn pushName(c: *Ctx, comptime name: []const u8) usize {
        const old = c.plen;
        if (old > 0) c.append(".");
        c.append(name);
        return old;
    }

    fn pushIndex(c: *Ctx, comptime open: u8, i: usize) usize {
        const old = c.plen;
        var tmp: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{c}{d}" ++ (if (open == '[') "]" else ""), .{ open, i }) catch unreachable;
        c.append(s);
        return old;
    }

    fn append(c: *Ctx, s: []const u8) void {
        const m = @min(s.len, path_cap - c.plen);
        @memcpy(c.path[c.plen..][0..m], s[0..m]);
        c.plen += m;
    }

    fn pop(c: *Ctx, old: usize) void {
        c.plen = old;
    }

    /// Whether `rp` (report spelling), `xp` (without the World name, rows, `[]` and `.?`) or the current diff path
    /// is, or lies under, a path of `skip`.
    fn skipped(c: *const Ctx, comptime rp: []const u8, comptime xp: []const u8) bool {
        for (c.skip) |s| {
            if (under(s, rp) or under(s, xp) or under(s, c.path[0..c.plen])) return true;
        }
        return false;
    }

    fn add(c: *Ctx) *Difference {
        const d = &c.out[c.n];
        d.* = .{};
        d.path.set(c.path[0..c.plen]);
        c.n += 1;
        return d;
    }

    /// One difference at the current path with two literal values.
    fn words(c: *Ctx, a: []const u8, b: []const u8) void {
        if (c.full()) return;
        const d = c.add();
        d.a.set(a);
        d.b.set(b);
    }

    /// One difference at `<current path>.<name>` with two numbers, unless skipped.
    fn number(c: *Ctx, comptime name: []const u8, comptime rp: []const u8, comptime xp: []const u8, a: u64, b: u64) void {
        if (c.full()) return;
        const old = c.pushName(name);
        defer c.pop(old);
        if (c.skipped(rp ++ "." ++ name, xp ++ "." ++ name)) return;
        const d = c.add();
        d.a.print("{d}", .{a});
        d.b.print("{d}", .{b});
    }
};

fn under(s: []const u8, p: []const u8) bool {
    if (s.len == 0 or s.len > p.len or !std.mem.startsWith(u8, p, s)) return false;
    return s.len == p.len or p[s.len] == '.' or p[s.len] == '[' or p[s.len] == '#';
}

fn join(comptime path: []const u8, comptime name: []const u8) []const u8 {
    return if (path.len == 0) name else path ++ "." ++ name;
}

// -- equality: the hash's, without the encoding ----------------------------------------------------------------

/// Whether `a` and `b` (a type without containers) encode to the same bytes: padding is not compared, floats compare
/// by bits, text by content.
fn same(comptime T: type, a: *const T, b: *const T) bool {
    if (comptime codec.rawSize(T) != null) return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
    switch (comptime registry.tagOf(T)) {
        .void => return true,
        .bool, .int, .@"enum" => return a.* == b.*,
        .float => return @as(@Int(.unsigned, @typeInfo(T).float.bits), @bitCast(a.*)) == @as(@Int(.unsigned, @typeInfo(T).float.bits), @bitCast(b.*)),
        .text => return std.mem.eql(u8, a.slice(), b.slice()),
        .vector => {
            const va: [@typeInfo(T).vector.len]@typeInfo(T).vector.child = a.*;
            const vb: [@typeInfo(T).vector.len]@typeInfo(T).vector.child = b.*;
            return same(@TypeOf(va), &va, &vb);
        },
        .array => {
            for (a, b) |*x, *y| if (!same(@typeInfo(T).array.child, x, y)) return false;
            return true;
        },
        .flags => return @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(a.*)) == @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(b.*)),
        .optional => {
            const pa = if (a.*) |*p| p else return b.* == null;
            const pb = if (b.*) |*p| p else return false;
            return same(@typeInfo(T).optional.child, pa, pb);
        },
        .@"struct" => {
            const s = @typeInfo(T).@"struct";
            if (comptime s.layout == .@"packed") {
                const U = @Int(.unsigned, @bitSizeOf(T));
                return @as(U, @bitCast(a.*)) == @as(U, @bitCast(b.*));
            }
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                if (!same(FT, &@field(a.*, name), &@field(b.*, name))) return false;
            }
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
            switch (a.*) {
                inline else => |*pa, tag| return same(@TypeOf(pa.*), pa, &@field(b.*, @tagName(tag))),
            }
        },
        .id => return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b)),
        .table, .list => unreachable,
    }
}

// -- values ----------------------------------------------------------------------------------------------------

fn fmtValue(comptime T: type, v: *const T, out: anytype) void {
    switch (comptime registry.tagOf(T)) {
        .bool => out.set(if (v.*) "true" else "false"),
        .int => out.print("{d}", .{v.*}),
        .float => out.print("{d}", .{v.*}),
        .@"enum" => if (std.enums.tagName(T, v.*)) |name| out.set(name) else out.print("{d}", .{@intFromEnum(v.*)}),
        .id => if (v.index == std.math.maxInt(u32)) out.set("none") else out.print("{d}@{d}", .{ v.index, v.generation }),
        .text => out.set(v.slice()),
        else => out.set("?"),
    }
}

// -- the walk ----------------------------------------------------------------------------------------------------

/// `rp`: the node's path in the restore report's spelling; `xp`: without the World name, rows, `[]` and `.?`.
fn node(comptime T: type, c: *Ctx, comptime rp: []const u8, comptime xp: []const u8, a: *const T, b: *const T) void {
    if (c.full()) return;
    if (comptime !registry.hasContainer(T)) if (same(T, a, b)) return;
    if (c.skipped(rp, xp)) return;
    switch (comptime registry.tagOf(T)) {
        .void => {},
        .bool, .int, .float, .@"enum", .id, .text => {
            const d = c.add();
            fmtValue(T, a, &d.a);
            fmtValue(T, b, &d.b);
        },
        .flags => inline for (@typeInfo(T).@"struct".field_names) |name| {
            if (comptime name[0] == '_') continue;
            if (@field(a.*, name) != @field(b.*, name)) {
                const old = c.pushName(name);
                defer c.pop(old);
                if (!c.skipped(join(rp, name), join(xp, name))) c.words(if (@field(a.*, name)) "true" else "false", if (@field(b.*, name)) "true" else "false");
            }
        },
        .vector => {
            const vi = @typeInfo(T).vector;
            const va: [vi.len]vi.child = a.*;
            const vb: [vi.len]vi.child = b.*;
            elements(vi.child, vi.len, c, rp, xp, &va, &vb);
        },
        .array => {
            const ai = @typeInfo(T).array;
            elements(ai.child, ai.len, c, rp, xp, a, b);
        },
        .optional => {
            const Child = @typeInfo(T).optional.child;
            if (a.* != null and b.* != null) return node(Child, c, rp ++ ".?", xp, &a.*.?, &b.*.?);
            if (a.* == null and b.* == null) return;
            c.words(if (a.* == null) "null" else "present", if (b.* == null) "null" else "present");
        },
        .@"struct" => {
            const s = @typeInfo(T).@"struct";
            if (comptime s.layout == .@"packed") {
                inline for (s.field_names, s.field_types) |name, FT| {
                    const va: FT = @field(a.*, name);
                    const vb: FT = @field(b.*, name);
                    const old = c.pushName(name);
                    defer c.pop(old);
                    node(FT, c, join(rp, name), join(xp, name), &va, &vb);
                }
                return;
            }
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime attr.@"comptime") continue;
                const old = c.pushName(name);
                defer c.pop(old);
                node(FT, c, join(rp, name), join(xp, name), &@field(a.*, name), &@field(b.*, name));
                if (c.full()) return;
            }
        },
        .@"union" => {
            const ta = std.meta.activeTag(a.*);
            if (ta != std.meta.activeTag(b.*)) return c.words(@tagName(ta), @tagName(std.meta.activeTag(b.*)));
            switch (a.*) {
                inline else => |*pa, tag| {
                    const old = c.pushName(@tagName(tag));
                    defer c.pop(old);
                    node(@TypeOf(pa.*), c, rp ++ "." ++ @tagName(tag), xp ++ "." ++ @tagName(tag), pa, &@field(b.*, @tagName(tag)));
                },
            }
        },
        .table => table(T, c, rp, xp, a, b),
        .list => list(T, c, rp, xp, a, b),
    }
}

fn elements(comptime Child: type, comptime n: usize, c: *Ctx, comptime rp: []const u8, comptime xp: []const u8, a: *const [n]Child, b: *const [n]Child) void {
    for (a, b, 0..) |*x, *y, i| {
        if (comptime !registry.hasContainer(Child)) if (same(Child, x, y)) continue;
        const old = c.pushIndex('[', i);
        defer c.pop(old);
        node(Child, c, rp ++ "[]", xp, x, y);
        if (c.full()) return;
    }
}

// -- containers --------------------------------------------------------------------------------------------------

/// Whether row `i` of the containers `a` and `b` holds the same values.
fn rowSame(comptime C: type, a: *const C, b: *const C, i: usize) bool {
    const T = C.Item;
    if (comptime C.layout == .rows) {
        return same(T, a.store.rowPtr(i), b.store.rowPtr(i));
    } else {
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FT| {
            if (!same(FT, a.store.ptr(name, i), b.store.ptr(name, i))) return false;
        }
        return true;
    }
}

/// The differences inside row `i` (the path already ends in its `#i`).
fn rowNode(comptime C: type, c: *Ctx, comptime rp: []const u8, comptime xp: []const u8, a: *const C, b: *const C, i: usize) void {
    const T = C.Item;
    const row_rp = rp ++ "." ++ comptime registry.shortName(@typeName(T));
    if (comptime C.layout == .rows) {
        node(T, c, row_rp, xp, a.store.rowPtr(i), b.store.rowPtr(i));
    } else {
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FT| {
            const old = c.pushName(name);
            defer c.pop(old);
            node(FT, c, row_rp ++ "." ++ name, join(xp, name), a.store.ptr(name, i), b.store.ptr(name, i));
            if (c.full()) return;
        }
    }
}

fn list(comptime C: type, c: *Ctx, comptime rp: []const u8, comptime xp: []const u8, a: *const C, b: *const C) void {
    if (a.n != b.n) c.number("len", rp, xp, a.n, b.n);
    const m = @min(a.n, b.n);
    var i: usize = 0;
    while (i < m) : (i += 1) {
        if (rowSame(C, a, b, i)) continue;
        if (c.full()) return;
        const old = c.pushIndex('#', i);
        defer c.pop(old);
        rowNode(C, c, rp, xp, a, b, i);
    }
}

fn table(comptime C: type, c: *Ctx, comptime rp: []const u8, comptime xp: []const u8, a: *const C, b: *const C) void {
    const none = C.Id.none.index;
    if (a.len != b.len) c.number("len", rp, xp, a.len, b.len);
    const nmin: usize = @min(a.len, b.len);
    const nmax: usize = @max(a.len, b.len);
    const ga = a.generations();
    const gb = b.generations();
    // With equal generations only a slot live in either World can differ; otherwise every slot is looked at.
    const gens_equal = std.mem.eql(u32, ga[0..nmin], gb[0..nmin]);
    const words_n = (nmax + 63) / 64;
    var w: usize = 0;
    while (w < words_n) : (w += 1) {
        const wa = a.aliveWord(w);
        const wb = b.aliveWord(w);
        var m: u64 = if (gens_equal) wa | wb else blk: {
            const left = nmax - w * 64;
            break :blk if (left >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(left)) - 1;
        };
        while (m != 0) {
            const bit: u6 = @intCast(@ctz(m));
            m &= m - 1;
            if (c.full()) return;
            const slot = w * 64 + bit;
            const live_a = (wa >> bit) & 1 != 0;
            const live_b = (wb >> bit) & 1 != 0;
            const gen_differs = slot < nmin and ga[slot] != gb[slot];
            if (live_a == live_b and !gen_differs and (!live_a or rowSame(C, a, b, slot))) continue;
            const old = c.pushIndex('#', slot);
            defer c.pop(old);
            if (live_a != live_b) {
                if (!c.skipped(rp ++ "." ++ comptime registry.shortName(@typeName(C.Item)), xp)) c.words(if (live_a) "live" else "free", if (live_b) "live" else "free");
                continue;
            }
            if (gen_differs) c.number("gen", rp ++ "." ++ comptime registry.shortName(@typeName(C.Item)), xp, ga[slot], gb[slot]);
            if (live_a and !rowSame(C, a, b, slot)) rowNode(C, c, rp, xp, a, b, slot);
        }
    }
    if (c.full()) return;
    // The reuse order of the free slots (the hash reads it): the first place the two lists part.
    var fa = a.free_head;
    var fb = b.free_head;
    var steps: usize = 0;
    while (fa == fb and fa != none and steps <= nmax) : (steps += 1) {
        fa = a.nextFree(fa);
        fb = b.nextFree(fb);
    }
    if (fa != fb) {
        const old = c.pushName("free");
        defer c.pop(old);
        if (c.skipped(rp ++ ".free", xp ++ ".free")) return;
        const d = c.add();
        if (fa == none) d.a.set("end") else d.a.print("#{d}", .{fa});
        if (fb == none) d.b.set("end") else d.b.print("#{d}", .{fb});
    }
}
