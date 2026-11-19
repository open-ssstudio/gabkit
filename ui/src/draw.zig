//! Renderer-neutral commands in device pixels, except source rectangles in texture texels.
const std = @import("std");
const text = @import("gk_ui_text_api");

pub const Rect = text.Rect;
pub const TextureId = u32;

pub const Color = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub fn parse(hex: []const u8, alpha: u8) ?Color {
        if (hex.len != 7 or hex[0] != '#') return null;
        for (hex[1..]) |digit| if (!std.ascii.isHex(digit)) return null;
        const rgb = std.fmt.parseInt(u24, hex[1..], 16) catch return null;
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb), .a = alpha };
    }
};

pub const Solid = struct { dst: Rect, tint: Color };
pub const Quad = struct { texture: TextureId, src: Rect, dst: Rect, tint: Color };
pub const NineSlice = struct { texture: TextureId, src: Rect, dst: Rect, border: f32, dst_border: f32, tint: Color };

pub const Glyph = struct {
    atlas: u16,
    mode: text.GlyphMode,
    src: Rect,
    dst: Rect,
    tint: Color,
    /// Outline width is in canvas pixels.
    outline: ?Outline = null,
    shadow: ?struct { offset: [2]f32, color: Color } = null,
    /// SDF weight in atlas texels and horizontal device-pixel shifts at the top and bottom edges.
    sdf_bold: f32 = 0,
    shear: [2]f32 = .{ 0, 0 },
    sdf_texels_per_canvas: f32 = 1,
    sdf_texels_per_device_pixel: f32 = 1,

    pub const Outline = struct { width: f32, color: Color };
};

pub const Command = union(enum) {
    quad: Quad,
    solid: Solid,
    nine_slice: NineSlice,
    glyph: Glyph,
    scissor_push: Rect,
    scissor_pop,
};

pub const CommandList = struct {
    textures: []const @import("uib.zig").Texture,
    commands: []const Command,
};
