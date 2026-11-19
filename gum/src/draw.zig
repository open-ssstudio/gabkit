//! The renderer contract. Gum core lays out the tree and emits a flat command list in paint order; a renderer
//! (raylib, or any other) only draws textured quads, 9-slices and scissor rectangles. Text arrives as glyph
//! quads from BMFont page textures, so a renderer needs no font logic.
//!
//! Coordinates are canvas pixels, origin top-left, y down. Source rectangles are texture pixels.

pub const Color = extern struct { r: u8, g: u8, b: u8, a: u8 };

pub const Rect = extern struct { x: f32, y: f32, w: f32, h: f32 };

/// Index into `CommandList.textures`. The renderer loads each path once (relative to the Gum project directory).
pub const TextureId = u32;

pub const Quad = struct {
    texture: TextureId,
    src: Rect,
    dst: Rect,
    tint: Color,
    /// Vertical scale for a text glyph, 0 for other quads. A non-uniform paint transform can give `dst` a
    /// different horizontal scale. Gum's `SpriteRenderer` uses the scale for snapping decisions, and recovering
    /// it from `dst / src` can introduce rounding.
    glyph_scale: f32 = 0,
};

/// Gum NineSlice with one border on all four sides (the kit's rule). `border` is in source texture pixels;
/// `dst_border` is the drawn corner size in canvas pixels (Gum's BorderScale applied).
pub const NineSlice = struct {
    texture: TextureId,
    src: Rect,
    border: f32,
    dst_border: f32,
    dst: Rect,
    tint: Color,
};

pub const Command = union(enum) {
    quad: Quad,
    nine_slice: NineSlice,
    /// Intersects with the current scissor and pushes the result.
    scissor_push: Rect,
    scissor_pop,
};

pub const CommandList = struct {
    /// Texture paths, relative to the project directory, indexed by `TextureId`.
    textures: []const []const u8,
    commands: []const Command,
};
