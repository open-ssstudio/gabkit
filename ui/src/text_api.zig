//! Contract between the GabKit UI runtime (layout, emit) and a text engine. U2 lays out and emits against it with an
//! interim BMFont engine; U3 implements it with the shaped SDF engine (docs/ui-stack.md §5). Changing this file is a
//! cross-milestone decision: both sides must agree.
//!
//! Units: canvas pixels unless stated. `Request.scale` is device pixels per canvas pixel; an engine uses it only
//! to pick raster detail (bitmap mode) and SDF spread, never to change the measured canvas size.

const std = @import("std");
pub const gum_style = @import("gum_style.zig");
pub const rich = @import("text/rich.zig");
pub const rich_wire = @import("text/rich_wire.zig");
pub const rich_compare = @import("text/rich_compare.zig");
pub const caret = @import("text/caret.zig");

pub const Error = error{ OutOfMemory, UnknownStyle, FontLoad, InvalidAttributes };

/// Index into the engine's style table, resolved once per distinct style name (`schema.Text.style`).
pub const StyleId = u32;

pub const Direction = enum { ltr, rtl };
pub const HAlign = enum { start, center, end };
pub const Wrap = enum { none, word };

pub const Request = struct {
    style: StyleId,
    /// UTF-8; already resolved from a localization key by the caller.
    text: []const u8,
    /// Width available for wrapping; null = one unbounded line per explicit newline.
    max_width: ?f32,
    wrap: Wrap = .word,
    /// 0 = unlimited. Lines beyond it are dropped (the engine may ellipsize the last line; say so in Metrics).
    max_lines: u32 = 0,
    halign: HAlign = .start,
    /// Line height multiplier over the style's natural line height.
    line_height: f32 = 1,
    /// Device pixels per canvas pixel.
    scale: f32 = 1,
    /// BCP 47 language tag of the text, "" = the interface language. Drives font fallback and line breaking.
    lang: []const u8 = "",
    /// Attributes for text, indexed by Unicode codepoint. Storage is borrowed for layout().
    rich: ?Attributes = null,
    /// Direction for paragraphs without a strong character. Null uses the engine's default.
    direction: ?Direction = null,
    /// Reduce the base em and all rich sizes to fit this canvas width. Requires wrap = .none.
    /// Alignment and line truncation still use max_width.
    shrink: ?Shrink = null,
    /// Allow this request to use a layout slot reserved for changing labels.
    use_reserved_layout: bool = false,
    /// Select a class explicitly or provide a lower-bound byte hint for automatic selection.
    reserve_layout: ?ReserveLayout = null,
};

pub const ReserveLayout = union(enum) {
    storage_bytes: usize,
    class: usize,
};

pub const Shrink = struct {
    width: f32,
    min_scale: f32,
};

pub const Tint = [4]u8;
pub const white: Tint = .{ 255, 255, 255, 255 };

pub const RichStyle = struct {
    /// Overrides Request.style. The catalog entry supplies the font chain, features and raster mode.
    font_style: ?StyleId = null,
    tint: Tint = white,
    size: f32 = 1,
    link: u16 = 0,
    fx: u16 = 0,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    nobr: bool = false,
};

pub const StyleRun = struct { cp_start: u32, cp_end: u32, style_id: u32 };
pub const IconAlign = enum(u8) { baseline, center, cap };
pub const Icon = struct {
    id: u32,
    advance: f32 = 1,
    width: f32 = 1,
    height: f32 = 1,
    /// Horizontal offset from the pen and vertical offset up from the chosen alignment, in em.
    bearing: [2]f32 = .{ 0, 0 },
    align_to: IconAlign = .baseline,
    inherit_tint: bool = true,
};
pub const Object = struct { cp: u32, icon: Icon };
pub const Attributes = struct {
    /// Sorted, disjoint, nonempty runs. Gaps use the base style.
    runs: []const StyleRun = &.{},
    styles: []const RichStyle = &.{},
    /// Sorted by codepoint, one entry per attributed U+FFFC.
    objects: []const Object = &.{},
};

pub const Metrics = struct {
    /// Size of the laid-out block (advance-based width of the widest line, line count × line height).
    w: f32,
    h: f32,
    /// Distance from the block top to the first baseline.
    baseline: f32,
    lines: u32,
    truncated: bool = false,
};

/// Opaque handle owned by the engine; valid until `release`.
pub const LayoutId = enum(u32) { _ };

pub const Layout = struct {
    id: LayoutId,
    metrics: Metrics,
    /// Effective direction of the first paragraph, if supplied by the engine.
    direction: ?Direction = null,
    /// Scaled base style size in canvas pixels, or zero if the engine does not supply it.
    em: f32 = 0,
    /// Uniform SDF raster em in atlas texels. Zero leaves the scale to each quad's rectangles.
    sdf_base: f32 = 0,
};

pub const Line = struct {
    width: f32,
    /// Signed offset from the offered width and the line's advance. The glyph and link
    /// coordinates include its positive part. A host may apply the negative part for overflow.
    inset: f32,
    bottom: f32,
    direction: Direction,
    /// Exclusive ends in the glyph and link cell slices. Empty lines repeat the previous ends.
    glyph_end: usize,
    link_end: usize,
};

pub fn lineInset(spare: f32, direction: Direction, alignment: HAlign) f32 {
    return switch (alignment) {
        .start => if (direction == .ltr) 0 else spare,
        .center => spare / 2,
        .end => if (direction == .ltr) spare else 0,
    };
}

pub const sdf_px = 48;
pub const GlyphMode = enum(u8) { bitmap, sdf };
pub const GlyphKind = enum(u8) { glyph, icon, underline, strike };

/// One glyph quad. `dst` is relative to the text block's top-left, before the node's paint transform; the
/// runtime offsets, snaps and tints it. `src` is in atlas texels.
pub const Glyph = struct {
    atlas: u16,
    mode: GlyphMode,
    src: Rect,
    dst: Rect,
};

/// One entry per quad in an attributed layout. Plain layouts have an empty side array.
pub const RichGlyph = struct {
    kind: GlyphKind = .glyph,
    /// Zero is the base style, other values are one plus the index into Attributes.styles.
    style: u32 = 0,
    link: u16 = 0,
    fx: u16 = 0,
    cluster: u32 = 0,
    order: u32 = 0,
    tint: Tint = white,
    icon: u32 = 0,
    inherit_tint: bool = true,
    /// Em fraction for synthetic SDF weight, and horizontal shear per vertical unit.
    bold: f32 = 0,
    slant: f32 = 0,
    /// Effective em size and baseline in layout-local canvas pixels.
    em: f32 = 0,
    baseline: f32 = 0,
};

/// Advance cell of a linked glyph or object in layout-local canvas coordinates.
pub const LinkCell = struct { left: f32, right: f32, top: f32, bottom: f32, link: u16 };

pub const Rect = extern struct { x: f32, y: f32, w: f32, h: f32 };

/// Pixels to write into an atlas page before drawing this frame's glyphs. `pixels` is `w * h` bytes, one channel
/// (coverage for bitmap pages, distance for SDF pages), row-major, valid until the next `takeUploads`.
pub const Upload = struct {
    atlas: u16,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    pixels: []const u8,
};

/// Atlas page description, for a host creating the texture the first time it sees `atlas`.
pub const AtlasInfo = struct { w: u32, h: u32, mode: GlyphMode };

pub const Engine = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        style: *const fn (ptr: *anyopaque, name: []const u8) Error!StyleId,
        layout: *const fn (ptr: *anyopaque, req: *const Request) Error!Layout,
        glyphs: *const fn (ptr: *anyopaque, id: LayoutId) []const Glyph,
        richGlyphs: ?*const fn (ptr: *anyopaque, id: LayoutId) []const RichGlyph = null,
        lines: ?*const fn (ptr: *anyopaque, id: LayoutId) []const Line = null,
        linkCells: ?*const fn (ptr: *anyopaque, id: LayoutId) []const LinkCell = null,
        caretStops: ?*const fn (ptr: *anyopaque, req: *const Request, out: []caret.Stop) Error![]const caret.Stop = null,
        release: *const fn (ptr: *anyopaque, id: LayoutId) void,
        atlasInfo: *const fn (ptr: *anyopaque, atlas: u16) AtlasInfo,
        /// Uploads produced since the last call, in order. The host applies them before drawing.
        takeUploads: *const fn (ptr: *anyopaque) []const Upload,
    };

    pub fn style(e: Engine, name: []const u8) Error!StyleId {
        return e.vtable.style(e.ptr, name);
    }
    pub fn layout(e: Engine, req: *const Request) Error!Layout {
        return e.vtable.layout(e.ptr, req);
    }
    pub fn glyphs(e: Engine, id: LayoutId) []const Glyph {
        return e.vtable.glyphs(e.ptr, id);
    }
    pub fn richGlyphs(e: Engine, id: LayoutId) []const RichGlyph {
        const get = e.vtable.richGlyphs orelse return &.{};
        return get(e.ptr, id);
    }
    pub fn lines(e: Engine, id: LayoutId) []const Line {
        const get = e.vtable.lines orelse return &.{};
        return get(e.ptr, id);
    }
    /// Hit a linked advance cell over the full line height, including linked whitespace. Returns zero without cells.
    pub fn linkAt(e: Engine, id: LayoutId, x: f32, y: f32) u16 {
        return hitLinkCells(e.linkCells(id), x, y);
    }
    pub fn linkCells(e: Engine, id: LayoutId) []const LinkCell {
        const get = e.vtable.linkCells orelse return &.{};
        return get(e.ptr, id);
    }
    /// Caret stops of a plain-text request, laid out exactly as `layout` would, written to `out` without a retained layout.
    /// Ordered by byte offset with at most one stop per offset; `out` needs `req.text.len + 1` entries or this returns
    /// `error.OutOfMemory`. Rich text, `shrink` and `max_lines` give `error.InvalidAttributes`, as does an engine
    /// without caret support. Resolve points and rectangles with the functions in `caret`.
    pub fn caretStops(e: Engine, req: *const Request, out: []caret.Stop) Error![]const caret.Stop {
        const get = e.vtable.caretStops orelse return error.InvalidAttributes;
        return get(e.ptr, req, out);
    }
    pub fn release(e: Engine, id: LayoutId) void {
        e.vtable.release(e.ptr, id);
    }
    pub fn atlasInfo(e: Engine, atlas: u16) AtlasInfo {
        return e.vtable.atlasInfo(e.ptr, atlas);
    }
    pub fn takeUploads(e: Engine) []const Upload {
        return e.vtable.takeUploads(e.ptr);
    }
};

fn hitLinkCells(cells: []const LinkCell, x: f32, y: f32) u16 {
    var i = cells.len;
    while (i > 0) {
        i -= 1;
        const cell = cells[i];
        if (x >= cell.left and x < cell.right and y >= cell.top and y < cell.bottom) return cell.link;
    }
    return 0;
}

test {
    std.testing.refAllDecls(@This());
}
