//! Contract between the GabKit UI runtime (layout, emit) and a text engine. U2 lays out and emits against it with an
//! interim BMFont engine; U3 implements it with the shaped SDF engine (docs/ui-stack.md §5). Changing this file is a
//! cross-milestone decision: both sides must agree.
//!
//! Units: canvas pixels unless stated. `Request.scale` is device pixels per canvas pixel; an engine uses it only
//! to pick raster detail (bitmap mode) and SDF spread, never to change the measured canvas size.

const std = @import("std");

pub const Error = error{ OutOfMemory, UnknownStyle, FontLoad };

/// Index into the engine's style table, resolved once per distinct style name (`schema.Text.style`).
pub const StyleId = u32;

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

pub const Layout = struct { id: LayoutId, metrics: Metrics };

pub const GlyphMode = enum(u8) { bitmap, sdf };

/// One glyph quad. `dst` is relative to the text block's top-left, before the node's paint transform; the
/// runtime offsets, snaps and tints it. `src` is in atlas texels.
pub const Glyph = struct {
    atlas: u16,
    mode: GlyphMode,
    src: Rect,
    dst: Rect,
};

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

test {
    std.testing.refAllDecls(@This());
}
