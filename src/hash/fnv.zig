//! FNV-1a with explicit value encoding, so a fingerprint never depends on host endianness or struct padding.
//! Encoding: integers and enums little-endian at their declared width, bool one byte (0/1), floats as their IEEE
//! bits, byte slices raw and unframed (use `bytesFramed` when two adjacent strings could collide).

const std = @import("std");

pub fn Hasher(comptime Inner: type) type {
    return struct {
        inner: Inner = Inner.init(),

        const Self = @This();
        pub const Hash = @typeInfo(@TypeOf(Inner.final)).@"fn".return_type.?;

        pub fn bytes(self: *Self, b: []const u8) void {
            self.inner.update(b);
        }

        /// Length (u32 LE) then bytes.
        pub fn bytesFramed(self: *Self, b: []const u8) void {
            self.int(@as(u32, @intCast(b.len)));
            self.inner.update(b);
        }

        pub fn int(self: *Self, x: anytype) void {
            const T = @TypeOf(x);
            const info = @typeInfo(T).int;
            const U = @Int(.unsigned, info.bits);
            var buf: [@divExact(info.bits, 8)]u8 = undefined;
            std.mem.writeInt(U, &buf, @bitCast(x), .little);
            self.inner.update(&buf);
        }

        pub fn boolean(self: *Self, x: bool) void {
            self.inner.update(&.{@intFromBool(x)});
        }

        pub fn float(self: *Self, x: anytype) void {
            const T = @TypeOf(x);
            self.int(@as(@Int(.unsigned, @typeInfo(T).float.bits), @bitCast(x)));
        }

        pub fn enumValue(self: *Self, x: anytype) void {
            self.int(@backingInt(x));
        }

        pub fn final(self: *Self) Hash {
            return self.inner.final();
        }
    };
}

pub const Fnv32 = Hasher(std.hash.Fnv1a_32);
pub const Fnv64 = Hasher(std.hash.Fnv1a_64);

pub fn fnv32(b: []const u8) u32 {
    return std.hash.Fnv1a_32.hash(b);
}

pub fn fnv64(b: []const u8) u64 {
    return std.hash.Fnv1a_64.hash(b);
}

test "standard FNV-1a vectors" {
    try std.testing.expectEqual(@as(u32, 0x811c9dc5), fnv32(""));
    try std.testing.expectEqual(@as(u32, 0xe40c292c), fnv32("a"));
    try std.testing.expectEqual(@as(u64, 0xcbf29ce484222325), fnv64(""));
    try std.testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), fnv64("a"));
}

test "value encoding is little-endian and width-exact" {
    var a: Fnv32 = .{};
    a.int(@as(i32, 1));
    try std.testing.expectEqual(fnv32(&.{ 1, 0, 0, 0 }), a.final());

    var b: Fnv64 = .{};
    b.boolean(true);
    b.int(@as(u16, 0x0102));
    b.float(@as(f32, 1.0));
    try std.testing.expectEqual(fnv64(&.{ 1, 2, 1, 0, 0, 0x80, 0x3f }), b.final());
}
