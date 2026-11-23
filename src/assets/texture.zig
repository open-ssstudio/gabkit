//! Texture asset payload: a 16-byte `GKTX` header followed by the encoded image file the drawer loads directly
//! (`Drawer.loadImage` for PNG and JPEG, `Drawer.loadImageArray` with one page for `.astc`).
//!
//! | Offset | Type | Field |
//! |---:|---|---|
//! | 0 | byte[4] | Magic `GKTX` |
//! | 4 | u8 | Version, 1 |
//! | 5 | u8 | Image format: 0 PNG, 1 JPEG, 2 ASTC |
//! | 6 | u8 | Flags: bit 0 mips, bit 1 premultiplied alpha, bit 2 nearest filter |
//! | 7 | u8 | Reserved, 0 |
//! | 8 | u16 | Width in pixels, 0 when unknown (JPEG) |
//! | 10 | u16 | Height in pixels, 0 when unknown (JPEG) |
//! | 12 | u32 | Reserved, 0 |

const std = @import("std");

pub const magic = "GKTX".*;
pub const version: u8 = 1;
pub const header_len = 16;

pub const Format = enum(u8) { png = 0, jpeg = 1, astc = 2 };

pub const flag_mips: u8 = 1;
pub const flag_premultiplied: u8 = 2;
pub const flag_nearest: u8 = 4;

pub const Error = error{ Truncated, BadMagic, UnsupportedVersion, BadFormat, BadFlags, BadReserved };

pub const Header = struct {
    format: Format,
    mips: bool = false,
    premultiplied: bool = false,
    nearest: bool = false,
    width: u16 = 0,
    height: u16 = 0,

    pub fn bytes(h: Header) [header_len]u8 {
        var out: [header_len]u8 = @splat(0);
        out[0..4].* = magic;
        out[4] = version;
        out[5] = @intFromEnum(h.format);
        out[6] = (if (h.mips) flag_mips else 0) | (if (h.premultiplied) flag_premultiplied else 0) | (if (h.nearest) flag_nearest else 0);
        std.mem.writeInt(u16, out[8..10], h.width, .little);
        std.mem.writeInt(u16, out[10..12], h.height, .little);
        return out;
    }
};

pub const Texture = struct {
    header: Header,
    /// The image file bytes (a whole PNG, JPEG or `.astc` file), a slice of the payload.
    image: []const u8,
};

pub fn parse(payload: []const u8) Error!Texture {
    if (payload.len < header_len) return error.Truncated;
    if (!std.mem.eql(u8, payload[0..4], &magic)) return error.BadMagic;
    if (payload[4] != version) return error.UnsupportedVersion;
    const format = std.enums.fromInt(Format, payload[5]) orelse return error.BadFormat;
    if (payload[6] & ~(flag_mips | flag_premultiplied | flag_nearest) != 0) return error.BadFlags;
    if (payload[7] != 0 or std.mem.readInt(u32, payload[12..16], .little) != 0) return error.BadReserved;
    return .{
        .header = .{
            .format = format,
            .mips = payload[6] & flag_mips != 0,
            .premultiplied = payload[6] & flag_premultiplied != 0,
            .nearest = payload[6] & flag_nearest != 0,
            .width = std.mem.readInt(u16, payload[8..10], .little),
            .height = std.mem.readInt(u16, payload[10..12], .little),
        },
        .image = payload[header_len..],
    };
}

test "header round trip and corruption" {
    const h: Header = .{ .format = .astc, .mips = false, .premultiplied = true, .nearest = true, .width = 64, .height = 32 };
    var buf: [header_len + 3]u8 = undefined;
    buf[0..header_len].* = h.bytes();
    buf[header_len..].* = "abc".*;
    const t = try parse(&buf);
    try std.testing.expectEqualDeep(h, t.header);
    try std.testing.expectEqualStrings("abc", t.image);
    try std.testing.expectError(error.Truncated, parse(buf[0 .. header_len - 1]));
    var bad = buf;
    bad[5] = 9;
    try std.testing.expectError(error.BadFormat, parse(&bad));
    bad = buf;
    bad[6] = 0x80;
    try std.testing.expectError(error.BadFlags, parse(&bad));
    bad = buf;
    bad[13] = 1;
    try std.testing.expectError(error.BadReserved, parse(&bad));
}
