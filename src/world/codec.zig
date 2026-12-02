//! The value encoding of a world image and of the world hash, and the converting reader used by migration.
//!
//! Encoding (little-endian, independent of padding and struct field order in memory): integers at their width rounded
//! up to whole bytes (`usize` as 64 bits); floats as IEEE bits; bool one byte; enums their integer tag; vectors and
//! arrays their elements; optionals a presence byte then the payload; structs their fields in declaration order; tagged
//! unions the tag then the active payload; text a u32 length then the bytes. Containers write their own stream.

const std = @import("std");
const builtin = @import("builtin");
const registry = @import("registry.zig");
const schema = @import("schema.zig");
const memory = @import("memory.zig");
const Xxh3 = @import("xxh3.zig").Xxh3;

const Node = schema.Node;
const Allocator = std.mem.Allocator;

pub const Error = error{ BadImage, TypeChanged, OutOfRange, UnknownVariant, CapacityExceeded, RestoreBudgetExceeded, OutOfMemory };

/// The default restore budget: the most bytes a restore may give the runtime-capacity containers of the World it
/// builds, summed over all of them (`snapshot.RestoreOptions.max_container_bytes`).
pub const default_max_container_bytes: usize = 512 << 20;

fn Wide(comptime T: type) type {
    return switch (T) {
        usize => u64,
        isize => i64,
        else => blk: {
            const i = @typeInfo(T).int;
            break :blk @Int(i.signedness, (i.bits + 7) / 8 * 8);
        },
    };
}

/// Where encoded bytes go: counted, copied into a buffer (overflow is detected by `pos > buf.len`), or hashed.
pub const Sink = struct {
    mode: Mode,
    buf: []u8 = &.{},
    pos: usize = 0,
    h: Xxh3 = undefined,
    /// Hash mode gathers small writes here so XxHash3 sees few, long updates (the result is the same).
    hbuf: [hash_block]u8 = undefined,
    hlen: usize = 0,
    /// A section length did not fit the image's u32 length field.
    too_large: bool = false,

    const hash_block = 4096;

    /// `hash_direct` feeds every write straight to the hasher; it exists to check `hash` against.
    pub const Mode = enum { count, buffer, hash, hash_direct };

    pub fn counting() Sink {
        return .{ .mode = .count };
    }

    pub fn toBuffer(buf: []u8) Sink {
        return .{ .mode = .buffer, .buf = buf };
    }

    pub fn hashing() Sink {
        return .{ .mode = .hash, .h = Xxh3.init() };
    }

    pub fn hashingDirect() Sink {
        return .{ .mode = .hash_direct, .h = Xxh3.init() };
    }

    pub fn finishHash(s: *Sink) u64 {
        if (s.hlen != 0) {
            s.h.update(s.hbuf[0..s.hlen]);
            s.hlen = 0;
        }
        return s.h.final();
    }

    /// The hot path of every small field: copy into `hbuf` while it fits (a comptime-known length compiles to
    /// straight-line moves); everything else is the out-of-line `hashSlow`.
    inline fn hashBytes(s: *Sink, b: []const u8) void {
        if (b.len <= hash_block - s.hlen) {
            @memcpy(s.hbuf[s.hlen..][0..b.len], b);
            s.hlen += b.len;
        } else s.hashSlow(b);
    }

    /// `b` does not fit in what is left of `hbuf`: hand the gathered bytes over, then `b` itself when it is a whole
    /// block or more, else start the next block with it.
    noinline fn hashSlow(s: *Sink, b: []const u8) void {
        if (s.hlen != 0) {
            s.h.update(s.hbuf[0..s.hlen]);
            s.hlen = 0;
        }
        if (b.len >= hash_block) return s.h.update(b);
        @memcpy(s.hbuf[0..b.len], b);
        s.hlen = b.len;
    }

    /// The u32 length of the bytes written since `start`; sets `too_large` when it does not fit.
    pub fn lenSince(s: *Sink, start: usize) u32 {
        return std.math.cast(u32, s.pos - start) orelse {
            s.too_large = true;
            return 0;
        };
    }

    /// A length as u32; sets `too_large` when it does not fit.
    pub fn len32(s: *Sink, n: usize) u32 {
        return std.math.cast(u32, n) orelse {
            s.too_large = true;
            return 0;
        };
    }

    pub fn overflowed(s: *const Sink) bool {
        return s.mode == .buffer and s.pos > s.buf.len;
    }

    pub inline fn bytes(s: *Sink, b: []const u8) void {
        switch (s.mode) {
            .count => {},
            .buffer => if (s.pos + b.len <= s.buf.len) @memcpy(s.buf[s.pos..][0..b.len], b),
            .hash => s.hashBytes(b),
            .hash_direct => s.h.update(b),
        }
        s.pos += b.len;
    }

    pub inline fn byte(s: *Sink, b: u8) void {
        s.bytes(&.{b});
    }

    pub inline fn int(s: *Sink, x: anytype) void {
        const W = Wide(@TypeOf(x));
        const n = @divExact(@bitSizeOf(W), 8);
        if (n == 0) return;
        var tmp: [n]u8 = undefined;
        std.mem.writeInt(W, &tmp, x, .little);
        s.bytes(&tmp);
    }

    pub inline fn w32(s: *Sink, x: u32) void {
        s.int(x);
    }

    /// A value that belongs to the snapshot but not to the world hash (container capacity).
    pub inline fn meta32(s: *Sink, x: u32) void {
        if (s.mode != .hash and s.mode != .hash_direct) s.int(x);
    }

    pub fn float(s: *Sink, x: anytype) void {
        const T = @TypeOf(x);
        s.int(@as(@Int(.unsigned, @typeInfo(T).float.bits), @bitCast(x)));
    }

    /// Reserve a u32 and return its position, to be filled by `patch32`.
    pub fn reserve32(s: *Sink) usize {
        const at = s.pos;
        s.w32(0);
        return at;
    }

    pub fn patch32(s: *Sink, at: usize, x: u32) void {
        if (s.mode == .buffer and at + 4 <= s.buf.len) std.mem.writeInt(u32, s.buf[at..][0..4], x, .little);
    }
};

pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn bytes(r: *Reader, n: usize) error{BadImage}![]const u8 {
        if (n > r.data.len - r.pos) return error.BadImage;
        const out = r.data[r.pos..][0..n];
        r.pos += n;
        return out;
    }

    pub inline fn int(r: *Reader, comptime W: type) error{BadImage}!W {
        const n = @divExact(@bitSizeOf(W), 8);
        if (n == 0) return 0;
        const b = try r.bytes(n);
        return std.mem.readInt(W, b[0..n], .little);
    }

    pub inline fn r32(r: *Reader) error{BadImage}!u32 {
        return r.int(u32);
    }

    pub fn remaining(r: *const Reader) usize {
        return r.data.len - r.pos;
    }
};

const little = builtin.cpu.arch.endian() == .little;

/// The encoded size of `T` when its memory image is its encoding (so one memcpy moves it), else null.
pub fn rawSize(comptime T: type) ?usize {
    return comptime blk: {
        if (!little) break :blk null;
        switch (@typeInfo(T)) {
            .int => |i| break :blk if (T != usize and T != isize and (i.bits == 8 or i.bits == 16 or i.bits == 32 or i.bits == 64)) i.bits / 8 else null,
            .float => break :blk @sizeOf(T),
            .vector => |v| {
                const e = rawSize(v.child) orelse break :blk null;
                break :blk if (@sizeOf(T) == e * v.len) e * v.len else null;
            },
            .array => |a| {
                const e = rawSize(a.child) orelse break :blk null;
                break :blk if (@sizeOf(T) == e * a.len) e * a.len else null;
            },
            .@"struct" => |s| {
                if (s.layout == .@"packed" or registry.isContainer(T) or registry.isText(T)) break :blk null;
                var acc: usize = 0;
                for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                    if (attr.@"comptime") continue;
                    const e = rawSize(FT) orelse break :blk null;
                    if (@offsetOf(T, name) != acc) break :blk null;
                    acc += e;
                }
                break :blk if (acc == @sizeOf(T)) acc else null;
            },
            else => break :blk null,
        }
    };
}

fn useRaw(comptime T: type) bool {
    return !@inComptime() and comptime rawSize(T) != null;
}

/// The raw value of a bool, exhaustive enum or tagged union that is not a legal value of `T` (a bool byte other than 0
/// or 1, an enum value or union tag no field declares), or null when it is legal. Other types are always legal. A fixed
/// array past its game-side length holds such garbage when its slots were left `undefined` (0xaa in Debug).
pub fn invalidValue(comptime T: type, v: *const T) ?u64 {
    switch (@typeInfo(T)) {
        .bool => {
            const b = std.mem.asBytes(v)[0];
            return if (b > 1) b else null;
        },
        .@"enum" => |e| {
            if (e.mode == .nonexhaustive) return null;
            const raw: e.tag_type = @backingInt(v.*);
            return if (std.enums.fromInt(T, raw) == null) rawBits(raw) else null;
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse return null;
            return invalidValue(Tag, &@as(Tag, v.*));
        },
        else => return null,
    }
}

fn rawBits(raw: anytype) u64 {
    const U = @Int(.unsigned, @typeInfo(@TypeOf(raw)).int.bits);
    return @as(U, @bitCast(raw));
}

/// Safety builds panic on a value `invalidValue` rejects; the check is compiled out otherwise.
pub inline fn assertValid(comptime T: type, v: *const T) void {
    if (comptime !std.debug.runtime_safety) return;
    if (comptime !(@typeInfo(T) == .bool or @typeInfo(T) == .@"enum" or @typeInfo(T) == .@"union")) return;
    if (invalidValue(T, v)) |raw| invalidPanic(T, raw);
}

fn invalidPanic(comptime T: type, raw: u64) noreturn {
    @branchHint(.cold);
    const what = switch (@typeInfo(T)) {
        .bool => "byte 0x{x} in a bool",
        .@"union" => "tag 0x{x} in union " ++ @typeName(T),
        else => "value 0x{x} in enum " ++ @typeName(T),
    };
    std.debug.panic(
        "gk_world: invalid " ++ what ++ "; undefined memory in the World? A fixed array is written in full, so initialise every slot (or use ListOf/TableOf)",
        .{raw},
    );
}

pub fn write(s: *Sink, comptime T: type, v: *const T) void {
    assertValid(T, v);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => s.byte(@intFromBool(v.*)),
        .int => s.int(v.*),
        .float => s.float(v.*),
        .@"enum" => s.int(@backingInt(v.*)),
        .vector => |vi| {
            const arr: [vi.len]vi.child = v.*;
            for (&arr) |*e| write(s, vi.child, e);
        },
        .array => |a| {
            if (comptime useRaw(T)) return s.bytes(std.mem.asBytes(v));
            for (v) |*e| write(s, a.child, e);
        },
        .optional => |o| if (v.*) |*p| {
            s.byte(1);
            write(s, o.child, p);
        } else s.byte(0),
        .@"struct" => |st| {
            if (comptime registry.isContainer(T)) return v.writeImage(s);
            if (comptime registry.isText(T)) {
                const sl = v.slice();
                s.w32(s.len32(sl.len));
                return s.bytes(sl);
            }
            if (comptime useRaw(T)) return s.bytes(std.mem.asBytes(v));
            inline for (st.field_names, st.field_types, st.field_attrs) |name, FT, attr| {
                if (attr.@"comptime") continue;
                if (comptime st.layout == .@"packed") {
                    const copy: FT = @field(v.*, name);
                    write(s, FT, &copy);
                } else write(s, FT, &@field(v.*, name));
            }
        },
        .@"union" => |u| {
            s.int(@backingInt(@as(u.tag_type.?, v.*)));
            switch (v.*) {
                inline else => |*payload| write(s, @TypeOf(payload.*), payload),
            }
        },
        else => @compileError("codec: unsupported type " ++ @typeName(T)),
    }
}

/// Read a value encoded by `write` for the same type. Containers cannot be read here (use `convertInto`).
pub fn readInto(comptime T: type, r: *Reader, out: *T) error{BadImage}!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = switch (try r.int(u8)) {
            0 => false,
            1 => true,
            else => return error.BadImage,
        },
        .int => out.* = std.math.cast(T, try r.int(Wide(T))) orelse return error.BadImage,
        .float => |f| out.* = @bitCast(try r.int(@Int(.unsigned, f.bits))),
        .@"enum" => |e| {
            const raw = std.math.cast(e.tag_type, try r.int(Wide(e.tag_type))) orelse return error.BadImage;
            out.* = if (e.mode == .exhaustive)
                std.enums.fromInt(T, raw) orelse return error.BadImage
            else
                @enumFromInt(raw);
        },
        .vector => |vi| {
            var arr: [vi.len]vi.child = undefined;
            for (&arr) |*e| try readInto(vi.child, r, e);
            out.* = arr;
        },
        .array => |a| {
            if (comptime useRaw(T)) {
                const b = try r.bytes(@sizeOf(T));
                @memcpy(std.mem.asBytes(out), b);
                return;
            }
            for (out) |*e| try readInto(a.child, r, e);
        },
        .optional => |o| switch (try r.int(u8)) {
            0 => out.* = null,
            1 => {
                var p: o.child = undefined;
                try readInto(o.child, r, &p);
                out.* = p;
            },
            else => return error.BadImage,
        },
        .@"struct" => |st| {
            if (comptime registry.isContainer(T)) @compileError("codec: a container cannot be read without a node");
            if (comptime registry.isText(T)) {
                const len = try r.r32();
                const b = try r.bytes(len);
                out.set(b) catch return error.BadImage;
                return;
            }
            if (comptime useRaw(T)) {
                const b = try r.bytes(@sizeOf(T));
                @memcpy(std.mem.asBytes(out), b);
                return;
            }
            inline for (st.field_names, st.field_types, st.field_attrs) |name, FT, attr| {
                if (attr.@"comptime") continue;
                if (comptime st.layout == .@"packed") {
                    var tmp: FT = undefined;
                    try readInto(FT, r, &tmp);
                    @field(out.*, name) = tmp;
                } else try readInto(FT, r, &@field(out.*, name));
            }
        },
        .@"union" => |u| {
            const Tag = u.tag_type.?;
            const TagInt = @typeInfo(Tag).@"enum".tag_type;
            const raw = std.math.cast(TagInt, try r.int(Wide(TagInt))) orelse return error.BadImage;
            const tag = std.enums.fromInt(Tag, raw) orelse return error.BadImage;
            inline for (u.field_names, u.field_types) |name, FT| {
                if (tag == @field(Tag, name)) {
                    var p: FT = undefined;
                    try readInto(FT, r, &p);
                    out.* = @unionInit(T, name, p);
                    return;
                }
            }
            return error.BadImage;
        },
        else => @compileError("codec: unsupported type " ++ @typeName(T)),
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Conversion

/// What a field that cannot migrate does (`snapshot.RestoreOptions.on_field_error`).
pub const OnFieldError = enum { fail, default };

pub const Ctx = struct {
    gpa: Allocator,
    report: *schema.Report,
    on_field_error: OnFieldError = .fail,
    /// Container bytes this restore may still allocate (see `charge`).
    budget: u64 = default_max_container_bytes,
    /// Under `.default`, the entry values of members over 256 bytes, saved as a stack (nested members push above their
    /// parent's), so a restore allocates for them once, at the deepest nesting. The owner frees it (`deinit`).
    saved: std.ArrayList(u8) = .empty,

    pub fn deinit(c: *Ctx) void {
        c.saved.deinit(c.gpa);
    }

    /// Take `bytes` of container storage from the budget before allocating it; `RestoreBudgetExceeded` when it does
    /// not fit. Every container read from the image is charged at its saved capacity; storage started like the live
    /// World for a container the image lacks is not.
    pub fn charge(c: *Ctx, comptime path: []const u8, bytes: u64) Error!void {
        if (bytes > c.budget) return c.fail(path, error.RestoreBudgetExceeded);
        c.budget -= bytes;
    }

    pub fn fail(c: *Ctx, comptime path: []const u8, err: Error) Error {
        if (c.report.failed_len == 0) {
            const n = @min(path.len, c.report.failed.len);
            @memcpy(c.report.failed[0..n], path[0..n]);
            c.report.failed_len = n;
        }
        return err;
    }
};

pub fn defaultOf(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .void => {},
        .@"struct" => .{},
        .int, .float => 0,
        .bool => false,
        .@"enum" => |e| if (e.field_values.len == 0) @enumFromInt(0) else @enumFromInt(e.field_values[0]),
        .optional => null,
        .vector => @splat(0),
        .array => |a| @splat(defaultOf(a.child)),
        .@"union" => |u| @unionInit(T, u.field_names[0], defaultOf(u.field_types[0])),
        else => @compileError("no default for " ++ @typeName(T)),
    };
}

fn oldName(comptime T: type, comptime field: []const u8) ?[]const u8 {
    if (@hasDecl(T, "renamed") and @hasField(@TypeOf(T.renamed), field)) return @field(T.renamed, field);
    return null;
}

fn joinPath(buf: []u8, a: []const u8, b: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}.{s}", .{ a, b }) catch a;
}

/// Resolve `node` against the target type once: the exact-match flag, field slots, and report entries.
pub fn prepare(comptime T: type, node: *Node, ctx: *Ctx, comptime path: []const u8) void {
    node.resolved = true;
    const unchanged = std.mem.eql(u8, node.text, comptime registry.signature(T));
    node.same = (!comptime registry.hasContainer(T)) and unchanged;
    if (node.same) return;
    const info = @typeInfo(T);
    if (info == .optional and node.kind != .optional) {
        // A field made optional: the image holds the plain payload, resolved against the payload type.
        ctx.report.converted.add(path);
        return prepare(info.optional.child, node, ctx, path ++ ".?");
    }
    if (info != .@"struct" or comptime registry.isContainer(T) or registry.isText(T)) {
        // A container-holding array, optional or union is never `same` (containers are read through `convertInto`), but
        // an identical signature means nothing in it changed.
        if (comptime !registry.isContainer(T)) {
            if (!unchanged) ctx.report.converted.add(path);
        }
        return;
    }
    if (node.kind != .@"struct") return;
    const names = info.@"struct".field_names;
    const attrs = info.@"struct".field_attrs;
    var claimed: [names.len]bool = @splat(false);
    var tmp: [192]u8 = undefined;
    for (node.members) |*m| {
        var found = false;
        inline for (names, 0..) |tn, fi| {
            if (!attrs[fi].@"comptime" and !found and !claimed[fi] and std.mem.eql(u8, tn, m.name)) {
                m.slot = fi;
                claimed[fi] = true;
                found = true;
            }
        }
        if (!found) inline for (names, 0..) |tn, fi| {
            if (!attrs[fi].@"comptime" and !found and !claimed[fi]) {
                if (comptime oldName(T, tn)) |old| if (std.mem.eql(u8, old, m.name)) {
                    m.slot = fi;
                    claimed[fi] = true;
                    found = true;
                    ctx.report.renamed.addPair(joinPath(&tmp, path, m.name), tn);
                };
            }
        };
        if (!found) ctx.report.dropped.add(joinPath(&tmp, path, m.name));
    }
    inline for (names, 0..) |tn, fi| {
        if (!attrs[fi].@"comptime" and !claimed[fi]) ctx.report.added.add(joinPath(&tmp, path, tn));
    }
}

/// Whether `node` can be read with `readInto` (after `prepare`).
pub fn isSame(comptime T: type, node: *Node, ctx: *Ctx, comptime path: []const u8) bool {
    if (!node.resolved) prepare(T, node, ctx, path);
    return node.same;
}

/// Read an integer of the image's wire width, checked against its declared width (`u29` holds 0..2^29-1).
fn readSrcInt(node: *const Node, r: *Reader) error{BadImage}!i128 {
    const nb: usize = node.bits / 8;
    if (nb == 0) return 0; // `u0`
    const b = try r.bytes(nb);
    var u: u64 = 0;
    for (b, 0..) |x, k| u |= @as(u64, x) << @intCast(k * 8);
    if (!node.signed) {
        if (node.declared < 64 and (u >> @intCast(node.declared)) != 0) return error.BadImage;
        return u;
    }
    const shift: u6 = @intCast(64 - node.bits);
    const sv: i64 = (@as(i64, @bitCast(u << shift))) >> shift;
    if (node.declared < node.bits) {
        const lim: i64 = @as(i64, 1) << @intCast(node.declared - 1);
        if (sv < -lim or sv >= lim) return error.BadImage;
    }
    return sv;
}

fn readSrcFloat(node: *const Node, r: *Reader) error{BadImage}!f64 {
    return switch (node.bits) {
        16 => @floatCast(@as(f16, @bitCast(try r.int(u16)))),
        32 => @floatCast(@as(f32, @bitCast(try r.int(u32)))),
        64 => @bitCast(try r.int(u64)),
        else => error.BadImage,
    };
}

/// Fail unless `count` values of `node` can still fit in what is left of the image. A count of always-empty values
/// fits trivially.
pub fn fits(node: *const Node, count: u64, r: *const Reader) error{BadImage}!void {
    const need = std.math.mul(u64, count, node.min_size) catch return error.BadImage;
    if (need > r.remaining()) return error.BadImage;
}

/// Skip one encoded value described by `node`, validating it as a read would: a dropped field must be as well formed
/// as a kept one. Counts are checked against the remaining bytes first, so a damaged image fails fast and a count of
/// empty values costs nothing. `gpa` holds a dropped table's free-slot set while it is checked.
pub fn skip(node: *const Node, r: *Reader, gpa: Allocator) error{ BadImage, OutOfMemory }!void {
    switch (node.kind) {
        .void => {},
        .int => _ = try readSrcInt(node, r),
        .float => _ = try r.bytes(node.bits / 8),
        .@"enum" => {
            const v = try readSrcInt(node, r);
            // A non-exhaustive enum holds any value of its width.
            if (!node.open) for (node.members) |m| {
                if (m.value == v) break;
            } else return error.BadImage;
        },
        .bool => if ((try r.int(u8)) > 1) return error.BadImage,
        .optional => switch (try r.int(u8)) {
            0 => {},
            1 => try skip(node.child.?, r, gpa),
            else => return error.BadImage,
        },
        .array, .vector => {
            const child = node.child.?;
            if (child.min_size == 0) return;
            try fits(child, node.len, r);
            for (0..node.len) |_| try skip(child, r, gpa);
        },
        .@"struct" => for (node.members) |m| try skip(m.node.?, r, gpa),
        .@"union" => {
            const tag = try readSrcInt(node.child.?, r);
            for (node.members) |m| if (m.value == tag) return skip(m.node.?, r, gpa);
            return error.BadImage;
        },
        .text => {
            const len = try r.r32();
            if (len > node.len) return error.BadImage;
            _ = try r.bytes(len);
        },
        .list => {
            const cap = try r.r32();
            const len = try r.r32();
            if (len > cap) return error.BadImage;
            const child = node.child.?;
            if (child.min_size == 0) return;
            try fits(child, len, r);
            for (0..len) |_| try skip(child, r, gpa);
        },
        .table => {
            const cap = try r.r32();
            const len = try r.r32();
            const free = try r.r32();
            if (free > len or len > cap) return error.BadImage;
            if (@as(u64, free) * 4 + @as(u64, len) * 4 > r.remaining()) return error.BadImage;
            // A slot listed twice in the free list is damage, as in a kept table. The count was checked against the
            // image above, so the set is at most a bit per 4 image bytes.
            if (free > 0) {
                var seen = try std.bit_set.Dynamic.initEmpty(gpa, len);
                defer seen.deinit(gpa);
                for (0..free) |_| {
                    const f = try r.r32();
                    if (f >= len or seen.isSet(f)) return error.BadImage;
                    seen.set(f);
                }
            }
            for (0..len) |_| if ((try r.r32()) == 0) return error.BadImage; // generations start at 1
            const child = node.child.?;
            if (child.min_size == 0) return;
            try fits(child, len - free, r);
            for (0..len - free) |_| try skip(child, r, gpa);
        },
    }
}

fn kindOfContainer(comptime T: type) schema.Kind {
    return if (registry.isTable(T)) .table else .list;
}

fn isMigrationError(err: Error) bool {
    return switch (err) {
        error.TypeChanged, error.OutOfRange, error.UnknownVariant, error.CapacityExceeded => true,
        error.BadImage, error.RestoreBudgetExceeded, error.OutOfMemory => false,
    };
}

/// Member `name` of `out` (path `fpath`), read through image member `m`. Under `on_field_error = .default` a field that
/// cannot migrate gets back the value it held on entry (the enclosing value's default for it: `hero: Stats = .{ .hp =
/// 100 }` resets `hero.hp` to 100, an array element to the array's element default), its image bytes are skipped, and it
/// is listed once in `report.reset`. Each instance is converted on its own: one array element that does not fit resets
/// only that element. The entry value is copied first, on the heap when it is large.
fn convertMember(comptime T: type, comptime name: []const u8, comptime fpath: []const u8, m: *schema.Member, r: *Reader, ctx: *Ctx, out: *T) Error!void {
    const FT = @FieldType(T, name);
    const is_packed = comptime @typeInfo(T).@"struct".layout == .@"packed";
    if (ctx.on_field_error == .fail) {
        if (comptime is_packed) {
            var tmp: FT = @field(out.*, name);
            try convertInto(FT, m.node.?, r, ctx, &tmp, fpath);
            @field(out.*, name) = tmp;
        } else try convertInto(FT, m.node.?, r, ctx, &@field(out.*, name), fpath);
        return;
    }
    const big = comptime !is_packed and @sizeOf(FT) > 256;
    var small: if (big) void else FT = undefined;
    _ = &small; // unused when `big`
    // A big entry lives in `ctx.saved` at `at`; nested members may grow (move) that buffer, so it is addressed by offset.
    const at = ctx.saved.items.len;
    if (comptime big) {
        if (comptime registry.hasContainer(FT)) memory.assertUnstarted(&@field(out.*, name));
        try ctx.saved.appendSlice(ctx.gpa, std.mem.asBytes(&@field(out.*, name)));
    } else if (comptime is_packed) small = @field(out.*, name) else {
        // Byte copies: a Debug build copies an aggregate through a stack temporary.
        @memcpy(std.mem.asBytes(&small), std.mem.asBytes(&@field(out.*, name)));
    }
    defer if (comptime big) ctx.saved.shrinkRetainingCapacity(at);
    const start = r.pos;
    const result: Error!void = if (comptime is_packed) blk: {
        var tmp: FT = small;
        convertInto(FT, m.node.?, r, ctx, &tmp, fpath) catch |e| break :blk e;
        @field(out.*, name) = tmp;
        break :blk {};
    } else convertInto(FT, m.node.?, r, ctx, &@field(out.*, name), fpath);
    result catch |err| {
        if (!isMigrationError(err)) return err;
        r.pos = start;
        try skip(m.node.?, r, ctx.gpa);
        // A failed read leaves this member's node partly resolved or of another kind; `reset` tells `memory.startLacking`
        // (see `Member.reset`). It is per member, not per instance: instances read before or after keep their storage.
        m.reset = true;
        if (comptime registry.hasContainer(FT)) {
            // The entry value is part of the unstarted scratch World, so it owns no storage; the failed read may have
            // allocated some.
            if (comptime !big) memory.assertUnstarted(&small);
            memory.releaseRuntime(ctx.gpa, &@field(out.*, name));
        }
        const entry: []const u8 = if (comptime big) ctx.saved.items[at..][0..@sizeOf(FT)] else std.mem.asBytes(&small);
        if (comptime is_packed) @field(out.*, name) = small else @memcpy(std.mem.asBytes(&@field(out.*, name)), entry);
        if (!ctx.report.reset.contains(fpath)) ctx.report.reset.add(fpath);
        ctx.report.failed_len = 0;
    };
}

/// Read one value described by `node` into `out` as type `T`, converting where the image differs from `T`.
/// `out` holds the field default on entry, which keeps whatever the image does not provide.
pub fn convertInto(comptime T: type, node: *Node, r: *Reader, ctx: *Ctx, out: *T, comptime path: []const u8) Error!void {
    if (!node.resolved) prepare(T, node, ctx, path);
    // A `?X` target over a plain `X` node is resolved against `X` (see `prepare`), so `same` says nothing about `?X`.
    if (comptime !registry.hasContainer(T)) {
        if (node.same and (@typeInfo(T) != .optional or node.kind == .optional)) return readInto(T, r, out);
    }
    switch (@typeInfo(T)) {
        .void => if (node.kind != .void) return ctx.fail(path, error.TypeChanged),
        .bool => {
            if (node.kind != .bool) return ctx.fail(path, error.TypeChanged);
            out.* = switch (try r.int(u8)) {
                0 => false,
                1 => true,
                else => return error.BadImage,
            };
        },
        .int => {
            const v: i128 = switch (node.kind) {
                .int => try readSrcInt(node, r),
                .float => blk: {
                    const f = try readSrcFloat(node, r);
                    if (!std.math.isFinite(f) or f != @trunc(f) or @abs(f) > 1e30) return ctx.fail(path, error.OutOfRange);
                    break :blk @as(i128, @intFromFloat(f));
                },
                else => return ctx.fail(path, error.TypeChanged),
            };
            out.* = std.math.cast(T, v) orelse return ctx.fail(path, error.OutOfRange);
        },
        .float => {
            const f: f64 = switch (node.kind) {
                .float => try readSrcFloat(node, r),
                .int => @floatFromInt(try readSrcInt(node, r)),
                else => return ctx.fail(path, error.TypeChanged),
            };
            if (std.math.isFinite(f) and @abs(f) > std.math.floatMax(T)) return ctx.fail(path, error.OutOfRange);
            out.* = @floatCast(f);
        },
        .@"enum" => |e| {
            if (node.kind != .@"enum") return ctx.fail(path, error.TypeChanged);
            const v = try readSrcInt(node, r);
            // A named value maps by name.
            for (node.members) |m| if (m.value == v) {
                out.* = std.meta.stringToEnum(T, m.name) orelse return ctx.fail(path ++ "." ++ "?", error.UnknownVariant);
                return;
            };
            // An unnamed value is valid only in a non-exhaustive image enum, and maps by raw value.
            if (!node.open) return error.BadImage;
            const raw = std.math.cast(e.tag_type, v) orelse return ctx.fail(path, error.OutOfRange);
            out.* = if (e.mode == .exhaustive)
                std.enums.fromInt(T, raw) orelse return ctx.fail(path ++ "." ++ "?", error.UnknownVariant)
            else
                @enumFromInt(raw);
        },
        .vector => |vi| {
            if (node.kind != .vector or node.len != vi.len) return ctx.fail(path, error.TypeChanged);
            var arr: [vi.len]vi.child = out.*;
            for (&arr) |*e| try convertInto(vi.child, node.child.?, r, ctx, e, path ++ "[]");
            out.* = arr;
        },
        .array => |a| {
            if (node.kind != .array) return ctx.fail(path, error.TypeChanged);
            if (node.len > a.len) return ctx.fail(path, error.TypeChanged);
            for (out[0..@min(node.len, a.len)]) |*e| try convertInto(a.child, node.child.?, r, ctx, e, path ++ "[]");
        },
        .optional => |o| {
            var payload_node = node;
            if (node.kind == .optional) {
                switch (try r.int(u8)) {
                    0 => {
                        out.* = null;
                        return;
                    },
                    1 => payload_node = node.child.?,
                    else => return error.BadImage,
                }
            }
            // The payload starts from `out`'s value, so a field the image lacks keeps the World's default with or
            // without containers. `out` is part of the scratch World and optionals are never started like the live
            // World, so its runtime containers own no storage: releasing `p` on failure frees only what it started.
            const owns = comptime registry.hasContainer(o.child);
            if (owns) if (out.*) |*cur| memory.assertUnstarted(cur);
            var p: o.child = out.* orelse defaultOf(o.child);
            errdefer if (owns) memory.releaseRuntime(ctx.gpa, &p);
            try convertInto(o.child, payload_node, r, ctx, &p, path ++ ".?");
            out.* = p;
        },
        .@"struct" => |st| {
            if (comptime registry.isContainer(T)) {
                if (node.kind != comptime kindOfContainer(T)) return ctx.fail(path, error.TypeChanged);
                return out.readImage(ctx, r, node, path);
            }
            if (comptime registry.isText(T)) {
                if (node.kind != .text or node.len > T.capacity) return ctx.fail(path, error.TypeChanged);
                const len = try r.r32();
                if (len > node.len) return error.BadImage; // longer than the image's own text(N)
                const b = try r.bytes(len);
                out.set(b) catch return error.BadImage; // the image's own capacity bounds the text
                return;
            }
            if (node.kind != .@"struct") return ctx.fail(path, error.TypeChanged);
            for (node.members) |*m| {
                if (m.slot == schema.no_slot) {
                    try skip(m.node.?, r, ctx.gpa);
                    continue;
                }
                inline for (st.field_names, st.field_attrs, 0..) |name, attr, fi| {
                    if (comptime !attr.@"comptime") {
                        if (m.slot == fi) try convertMember(T, name, path ++ "." ++ name, m, r, ctx, out);
                    }
                }
            }
        },
        .@"union" => |u| {
            if (node.kind != .@"union") return ctx.fail(path, error.TypeChanged);
            const tag = try readSrcInt(node.child.?, r);
            for (node.members) |m| if (m.value == tag) {
                inline for (u.field_names, u.field_types) |name, FT| {
                    if (std.mem.eql(u8, name, m.name)) {
                        var p: FT = defaultOf(FT);
                        errdefer if (comptime registry.hasContainer(FT)) memory.releaseRuntime(ctx.gpa, &p);
                        try convertInto(FT, m.node.?, r, ctx, &p, path ++ "." ++ name);
                        if (comptime registry.hasContainer(T)) memory.releaseRuntime(ctx.gpa, out);
                        out.* = @unionInit(T, name, p);
                        return;
                    }
                }
                return ctx.fail(path ++ "." ++ "?", error.UnknownVariant);
            };
            return error.BadImage;
        },
        else => @compileError("codec: unsupported type " ++ @typeName(T)),
    }
}
