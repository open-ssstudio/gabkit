//! Hash profiles: a comptime walk over a value's fields into a `Fnv32`/`Fnv64` hasher, plus a comptime field
//! signature and the schema id derived from it. Replaces GabCore's HashProfileGenerator.
//!
//! Encoding (part of the fingerprint contract):
//! - ints little-endian at their width (`usize`/`isize` as 64-bit, odd widths widened to whole bytes), floats as
//!   IEEE bits, bool one byte, enums their integer tag.
//! - optional: one presence byte, then the payload. Arrays: elements only. Slices: u32 length, then elements.
//! - structs: fields in declaration order. Tagged unions: the tag, then the active payload. `void` adds nothing.
//! Pointers other than slices, untagged unions, error unions, opaque and function types are a compile error that
//! names the field path. A type may declare:
//!   `pub const hash_skip = .{"cache"};`                    fields left out of every hash and signature;
//!   `pub const hash_profiles = .{ .state = .{ "a", "b" } };` named field subsets for `hashProfile`.
//! A profile applies to the top-level struct only; nested values are hashed in full (minus their own `hash_skip`).

const std = @import("std");
const root = @import("root.zig");

fn contains(comptime names: anytype, comptime name: []const u8) bool {
    inline for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn requireFields(comptime T: type, comptime names: anytype, comptime what: []const u8) void {
    inline for (names) |n| {
        if (!@hasField(T, n)) @compileError(@typeName(T) ++ ": " ++ what ++ " names unknown field '" ++ n ++ "'");
    }
}

fn skipList(comptime T: type) []const []const u8 {
    if (@hasDecl(T, "hash_skip")) {
        requireFields(T, T.hash_skip, "hash_skip");
        comptime var out: []const []const u8 = &.{};
        inline for (T.hash_skip) |n| out = out ++ [_][]const u8{n};
        return out;
    }
    return &.{};
}

fn profileList(comptime T: type, comptime profile: anytype) []const []const u8 {
    const name = @tagName(profile);
    if (!@hasDecl(T, "hash_profiles") or !@hasField(@TypeOf(T.hash_profiles), name)) {
        @compileError(@typeName(T) ++ ": no hash profile '" ++ name ++ "'");
    }
    const names = @field(T.hash_profiles, name);
    requireFields(T, names, "hash profile '" ++ name ++ "'");
    comptime var out: []const []const u8 = &.{};
    inline for (names) |n| out = out ++ [_][]const u8{n};
    return out;
}

fn included(comptime skip: []const []const u8, comptime only: ?[]const []const u8, comptime name: []const u8) bool {
    if (contains(skip, name)) return false;
    if (only) |o| return contains(o, name);
    return true;
}

fn WideInt(comptime info: std.builtin.Type.Int) type {
    const bits: u16 = switch (info.bits) {
        0 => 8,
        else => (info.bits + 7) / 8 * 8,
    };
    return @Int(info.signedness, bits);
}

fn walk(hasher: anytype, value: anytype, comptime only: ?[]const []const u8, comptime path: []const u8) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .void => {},
        .bool => hasher.boolean(value),
        .int => |info| {
            if (info.bits == 0) return;
            const W = switch (T) {
                usize => u64,
                isize => i64,
                else => WideInt(info),
            };
            hasher.int(@as(W, value));
        },
        .float => hasher.float(value),
        .@"enum" => walk(hasher, @backingInt(value), null, path),
        .optional => if (value) |payload| {
            hasher.boolean(true);
            walk(hasher, payload, null, path ++ ".?");
        } else hasher.boolean(false),
        .array => for (value, 0..) |item, i| {
            _ = i;
            walk(hasher, item, null, path ++ "[]");
        },
        .vector => {
            const arr: [@typeInfo(T).vector.len]@typeInfo(T).vector.child = value;
            for (arr) |item| walk(hasher, item, null, path ++ "[]");
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("hash: unsupported pointer type " ++ @typeName(T) ++ " at " ++ path);
            hasher.int(@as(u32, @intCast(value.len)));
            for (value) |item| walk(hasher, item, null, path ++ "[]");
        },
        .@"struct" => |s| {
            const skip = comptime skipList(T);
            inline for (s.field_names, s.field_attrs) |name, attr| {
                if (comptime !included(skip, only, name)) continue;
                if (attr.@"comptime") continue;
                walk(hasher, @field(value, name), null, path ++ "." ++ name);
            }
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse @compileError("hash: untagged union " ++ @typeName(T) ++ " at " ++ path);
            walk(hasher, @backingInt(@as(Tag, value)), null, path ++ ".tag");
            switch (value) {
                inline else => |payload, tag| walk(hasher, payload, null, path ++ "." ++ @tagName(tag)),
            }
        },
        else => @compileError("hash: unsupported type " ++ @typeName(T) ++ " at " ++ path),
    }
}

/// Hash every non-skipped field of `value` into `hasher` (a `*Fnv32` or `*Fnv64`).
pub fn hashValue(hasher: anytype, value: anytype) void {
    walk(hasher, value, null, @typeName(@TypeOf(value)));
}

/// Hash only the fields of the named profile (`.state`) of a struct, in declaration order.
pub fn hashProfile(comptime profile: anytype, hasher: anytype, value: anytype) void {
    const T = @TypeOf(value);
    if (@typeInfo(T) != .@"struct") @compileError("hashProfile needs a struct, got " ++ @typeName(T));
    walk(hasher, value, comptime profileList(T, profile), @typeName(T));
}

fn intName(comptime info: std.builtin.Type.Int, comptime T: type) []const u8 {
    const W = switch (T) {
        usize => u64,
        isize => i64,
        else => WideInt(info),
    };
    return @typeName(W);
}

fn sig(comptime T: type, comptime only: ?[]const []const u8, comptime path: []const u8) []const u8 {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .void => return "void",
        .bool => return "bool",
        .int => |info| return intName(info, T),
        .float => return @typeName(T),
        .@"enum" => |e| {
            comptime var s: []const u8 = "enum(" ++ @typeName(e.tag_type) ++ "){";
            inline for (e.field_names, e.field_values, 0..) |name, value, i| {
                s = s ++ (if (i > 0) "," else "") ++ name ++ std.fmt.comptimePrint("={d}", .{value});
            }
            return s ++ "}";
        },
        .optional => |o| return "?" ++ sig(o.child, null, path ++ ".?"),
        .array => |a| return std.fmt.comptimePrint("[{d}]", .{a.len}) ++ sig(a.child, null, path ++ "[]"),
        .vector => |v| return std.fmt.comptimePrint("@Vector({d},", .{v.len}) ++ sig(v.child, null, path ++ "[]") ++ ")",
        .pointer => |p| {
            if (p.size != .slice) @compileError("signature: unsupported pointer type " ++ @typeName(T) ++ " at " ++ path);
            return "[]" ++ sig(p.child, null, path ++ "[]");
        },
        .@"struct" => |s| {
            const skip = comptime skipList(T);
            comptime var out: []const u8 = "{";
            comptime var first = true;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (comptime !included(skip, only, name)) continue;
                if (attr.@"comptime") continue;
                out = out ++ (if (first) "" else ";") ++ name ++ ":" ++ sig(FT, null, path ++ "." ++ name);
                first = false;
            }
            return out ++ "}";
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse @compileError("signature: untagged union " ++ @typeName(T) ++ " at " ++ path);
            comptime var out: []const u8 = "union(" ++ sig(Tag, null, path) ++ "){";
            inline for (u.field_names, u.field_types, 0..) |name, FT, i| {
                out = out ++ (if (i > 0) ";" else "") ++ name ++ ":" ++ sig(FT, null, path ++ "." ++ name);
            }
            return out ++ "}";
        },
        else => @compileError("signature: unsupported type " ++ @typeName(T) ++ " at " ++ path),
    }
}

/// Comptime field signature of `T`, e.g. `{hp:f32;tags:[]u8}`. Skipped fields are left out, so the signature
/// describes exactly what `hashValue` consumes.
pub fn signature(comptime T: type) []const u8 {
    return comptime sig(T, null, @typeName(T));
}

/// Signature restricted to a named profile.
pub fn signatureProfile(comptime T: type, comptime profile: anytype) []const u8 {
    return comptime sig(T, profileList(T, profile), @typeName(T));
}

pub fn schemaIdOf(comptime T: type) u64 {
    return comptime root.schemaId(signature(T));
}

pub fn schemaIdProfile(comptime T: type, comptime profile: anytype) u64 {
    return comptime root.schemaId(signatureProfile(T, profile));
}

const testing = std.testing;
const Fnv32 = @import("fnv.zig").Fnv32;

const Kind = enum(u8) { a, b, c };
const Shape = union(enum) { circle: f32, rect: struct { w: u16, h: u16 }, none };
const Unit = struct {
    id: u32,
    hp: f32,
    alive: bool,
    kind: Kind,
    nick: ?u8,
    tags: []const u8,
    pos: [2]i16,
    shape: Shape,
    cache: u64 = 0,
    note: []const u8 = "",

    pub const hash_skip = .{ "cache", "note" };
    pub const hash_profiles = .{ .state = .{ "hp", "alive" }, .ident = .{"id"} };
};

fn sample() Unit {
    return .{
        .id = 7,
        .hp = 1.5,
        .alive = true,
        .kind = .b,
        .nick = null,
        .tags = "xy",
        .pos = .{ 1, -1 },
        .shape = .{ .rect = .{ .w = 2, .h = 3 } },
    };
}

test "hashValue encodes fields in declaration order" {
    var h: Fnv32 = .{};
    hashValue(&h, sample());

    var e: Fnv32 = .{};
    e.int(@as(u32, 7));
    e.float(@as(f32, 1.5));
    e.boolean(true);
    e.int(@as(u8, 1));
    e.boolean(false);
    e.int(@as(u32, 2));
    e.bytes("xy");
    e.int(@as(i16, 1));
    e.int(@as(i16, -1));
    e.int(@as(u8, 1));
    e.int(@as(u16, 2));
    e.int(@as(u16, 3));
    try testing.expectEqual(e.final(), h.final());
}

test "hash_skip fields do not affect the hash" {
    var a = sample();
    var b = sample();
    a.cache = 1;
    b.cache = 99;
    b.note = "ignored";
    var ha: Fnv32 = .{};
    var hb: Fnv32 = .{};
    hashValue(&ha, a);
    hashValue(&hb, b);
    try testing.expectEqual(ha.final(), hb.final());
    b.id = 8;
    var hc: Fnv32 = .{};
    hashValue(&hc, b);
    try testing.expect(ha.final() != hc.final());
}

test "profiles hash only their subset" {
    var a = sample();
    var b = sample();
    b.id = 100;
    b.tags = "zzzz";
    var ha: Fnv32 = .{};
    var hb: Fnv32 = .{};
    hashProfile(.state, &ha, a);
    hashProfile(.state, &hb, b);
    try testing.expectEqual(ha.final(), hb.final());
    b.hp = 2;
    var hc: Fnv32 = .{};
    hashProfile(.state, &hc, b);
    try testing.expect(ha.final() != hc.final());

    var e: Fnv32 = .{};
    e.float(@as(f32, 1.5));
    e.boolean(true);
    try testing.expectEqual(e.final(), ha.final());
    a.id = 1;
}

test "tagged unions hash tag then payload" {
    const s1: Shape = .{ .circle = 1.0 };
    const s2: Shape = .none;
    var h1: Fnv32 = .{};
    var h2: Fnv32 = .{};
    hashValue(&h1, s1);
    hashValue(&h2, s2);
    try testing.expect(h1.final() != h2.final());
    var e: Fnv32 = .{};
    e.int(@as(u8, 2));
    try testing.expectEqual(e.final(), h2.final());
}

test "slices are length framed" {
    const P = struct { a: []const u8, b: []const u8 };
    var h1: Fnv32 = .{};
    var h2: Fnv32 = .{};
    hashValue(&h1, P{ .a = "ab", .b = "c" });
    hashValue(&h2, P{ .a = "a", .b = "bc" });
    try testing.expect(h1.final() != h2.final());
}

test "signature lists fields recursively and skips hash_skip" {
    const S = struct { hp: f32, tags: []const u8, pos: [2]i16, k: Kind, o: ?u8, n: usize };
    try testing.expectEqualStrings(
        "{hp:f32;tags:[]u8;pos:[2]i16;k:enum(u8){a=0,b=1,c=2};o:?u8;n:u64}",
        signature(S),
    );
    try testing.expectEqualStrings(
        "{id:u32;hp:f32;alive:bool;kind:enum(u8){a=0,b=1,c=2};nick:?u8;tags:[]u8;pos:[2]i16;shape:union(enum(u2){circle=0,rect=1,none=2}){circle:f32;rect:{w:u16;h:u16};none:void}}",
        signature(Unit),
    );
    try testing.expectEqualStrings("{hp:f32;alive:bool}", signatureProfile(Unit, .state));
}

test "schema id tracks the signature" {
    const A = struct { hp: f32, atk: f32 };
    const B = struct { hp: f32, atk: f64 };
    const A2 = struct { atk: f32, hp: f32 };
    try testing.expectEqual(root.schemaId("{hp:f32;atk:f32}"), comptime schemaIdOf(A));
    try testing.expect(schemaIdOf(A) != schemaIdOf(B));
    try testing.expect(schemaIdOf(A) != schemaIdOf(A2));
    try testing.expect(schemaIdProfile(Unit, .state) != schemaIdProfile(Unit, .ident));
}

test "works with Fnv64 and odd-width ints" {
    const S = struct { a: u3, b: i12 };
    var h: root.Fnv64 = .{};
    hashValue(&h, S{ .a = 5, .b = -2 });
    var e: root.Fnv64 = .{};
    e.int(@as(u8, 5));
    e.int(@as(i16, -2));
    try testing.expectEqual(e.final(), h.final());
}
