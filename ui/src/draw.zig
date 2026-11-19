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

/// Maps unsnapped, node-relative destination vertices (in pixels) to device pixels.
pub const Affine = struct {
    xx: f32,
    xy: f32,
    yx: f32,
    yy: f32,
    dx: f32,
    dy: f32,

    pub fn point(m: Affine, x: f32, y: f32) [2]f32 {
        return .{ x * m.xx + y * m.xy + m.dx, x * m.yx + y * m.yy + m.dy };
    }
};

pub const Solid = struct { dst: Rect, tint: Color, affine: ?Affine = null };
pub const Quad = struct { texture: TextureId, src: Rect, dst: Rect, tint: Color, affine: ?Affine = null };
pub const NineSlice = struct {
    texture: TextureId,
    src: Rect,
    dst: Rect,
    border: f32,
    dst_border: f32,
    tint: Color,
    affine: ?Affine = null,

    pub fn destinationEdges(q: NineSlice) [2][4]f32 {
        // Keep the same device border width when the local axes stretch by different amounts.
        const stretch = if (q.affine) |m| .{ @sqrt(m.xx * m.xx + m.yx * m.yx), @sqrt(m.xy * m.xy + m.yy * m.yy) } else .{ 1, 1 };
        return .{
            sliceEdges(q.dst.x, q.dst.w, q.dst_border / stretch[0], q.affine == null),
            sliceEdges(q.dst.y, q.dst.h, q.dst_border / stretch[1], q.affine == null),
        };
    }
};

fn sliceEdges(start: f32, extent: f32, border: f32, snapped: bool) [4]f32 {
    const inset = @min(extent / 2, border);
    const near = start + inset;
    const far = start + extent - inset;
    return .{ start, if (snapped) @floor(near + 0.5) else near, if (snapped) @floor(far + 0.5) else far, start + extent };
}

pub const Glyph = struct {
    atlas: u16,
    mode: text.GlyphMode,
    src: Rect,
    dst: Rect,
    tint: Color,
    affine: ?Affine = null,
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
    /// Baked assets. The host adds runtime registrations to its own table at their returned IDs.
    textures: []const @import("uib.zig").Texture,
    commands: []const Command,
};
