//! raylib backend for the gk_gum draw list (src/draw.zig): textured quads, 9-slices, scissor push/pop.
//!
//! Matching Gum's MonoGame output (the reference renderer):
//! - Blend: Gum's `Renderer.NormalBlendState` is `BlendState.NonPremultiplied` (src*a + dst*(1-a)), which is raylib's
//!   default `RL_BLEND_ALPHA`. Nothing to configure.
//! - Filter: Gum samples with Point or Linear per project (`<TextureFilter>` in the .gumx; resss02 uses Point), always
//!   clamped. `Options.filter` selects it; the default is nearest.
//! - Snapping: Gum's SpriteRenderer.Draw (SideSnapping, zoom 1) rounds each side of every sprite to a whole pixel and
//!   hands SpriteBatch `scale = roundedSize / sourceSize`; SpriteBatch then draws `sourceSize * scale` in f32. We do the
//!   same per quad (`snapDst`) and per 9-slice piece (`drawPiece`), including the f32 round trip, because it decides which texel a
//!   pixel centre on an exact texel boundary picks when a sprite is minified.
//! - Orientation: MonoGame renders with image row 0 at GL y = 0 (it flips y in the vertex shader). `Offscreen.begin`
//!   installs that projection and `readRgba` reads rows as stored. raylib's default (row 0 at the top of GL space)
//!   mirrors where a pixel centre sits against a texel boundary and flips every tied pick on minified sprites.
//! - Texture coordinates: `drawSprite` computes u = x * (1 / texWidth) like SpriteBatch, not x / texWidth like
//!   `DrawTexturePro`; the last float bit decides the same ties.
//! - NineSlice: nine sprite pieces (`drawSprite`). raylib's `DrawTextureNPatch` draws corners at source size, which is
//!   wrong whenever `dst_border != border` (Gum's BorderScale), so it is not used. The layout follows NineSlice.cs and
//!   NineSliceBorders.ComputeAxis per axis (see `nineSlice`), mirroring mono/GabKit.Mono/GumDrawer.cs.
//! - Scissor: Gum sets an integer scissor rectangle, so rectangles are rounded to whole pixels, then intersected.

const std = @import("std");
const rl = @import("rl");
const draw = @import("gk_gum").draw;

pub const Filter = enum { nearest, bilinear };

pub const Options = struct {
    filter: Filter = .nearest,
};

pub const Error = error{ TextureLoadFailed, BadTextureId, OutOfMemory };

pub fn tint(c: draw.Color) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

fn rect(r: draw.Rect) rl.Rectangle {
    return .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

/// Which framebuffer `Renderer.execute` draws into. The two differ in orientation, so the scissor maps differently.
pub const Target = enum {
    /// An `Offscreen` between `begin` and `end`: image row 0 at GL y = 0, as MonoGame renders (bit-exact with Gum).
    offscreen,
    /// The window's framebuffer inside the host's `BeginDrawing`: raylib's usual orientation (row 0 at the top of GL
    /// space), canvas anchored at the top-left. Tied minification picks may differ from Gum's by a texel.
    window,
};

// Plain GL state queries, exported by libGL (which raylib already links); rlgl has no getters for these.
extern "c" fn glIsEnabled(cap: c_uint) u8;
extern "c" fn glGetIntegerv(pname: c_uint, data: [*]c_int) void;
const GL_CULL_FACE = 0x0B44;
const GL_SCISSOR_BOX = 0x0C10;
const GL_SCISSOR_TEST = 0x0C11;

/// The GL state `execute` changes, captured so the host gets it back untouched.
pub const HostState = struct {
    cull: bool,
    scissor: bool,
    box: [4]c_int,

    pub fn save() HostState {
        var s: HostState = .{ .cull = glIsEnabled(GL_CULL_FACE) != 0, .scissor = glIsEnabled(GL_SCISSOR_TEST) != 0, .box = undefined };
        glGetIntegerv(GL_SCISSOR_BOX, &s.box);
        return s;
    }

    /// Restores the scissor only (used when our scissor stack empties inside `execute`). Flushes queued geometry first.
    pub fn restoreScissor(s: HostState) void {
        rl.rlDrawRenderBatchActive();
        rl.rlScissor(s.box[0], s.box[1], s.box[2], s.box[3]);
        if (s.scissor) rl.rlEnableScissorTest() else rl.rlDisableScissorTest();
    }

    fn restore(s: HostState) void {
        s.restoreScissor();
        if (s.cull) rl.rlEnableBackfaceCulling() else rl.rlDisableBackfaceCulling();
    }
};

const IRect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    fn intersect(a: IRect, b: IRect) IRect {
        const x0 = @max(a.x0, b.x0);
        const y0 = @max(a.y0, b.y0);
        return .{ .x0 = x0, .y0 = y0, .x1 = @max(x0, @min(a.x1, b.x1)), .y1 = @max(y0, @min(a.y1, b.y1)) };
    }

    fn fromRect(r: draw.Rect) IRect {
        const x0: i32 = @intFromFloat(@round(r.x));
        const y0: i32 = @intFromFloat(@round(r.y));
        return .{ .x0 = x0, .y0 = y0, .x1 = @intFromFloat(@round(r.x + r.w)), .y1 = @intFromFloat(@round(r.y + r.h)) };
    }

    /// Not BeginScissorMode, which assumes raylib's own orientation and would also leave the host's scissor behind.
    fn apply(r: IRect, target: Target) void {
        rl.rlDrawRenderBatchActive();
        rl.rlEnableScissorTest();
        const y = switch (target) {
            .offscreen => r.y0,
            .window => rl.rlGetFramebufferHeight() - r.y1,
        };
        rl.rlScissor(r.x0, y, r.x1 - r.x0, r.y1 - r.y0);
    }
};

/// Draws one axis-aligned textured rectangle the way MonoGame's SpriteBatch submits it: texture coordinates are
/// `pixel * (1 / textureSize)` (raylib's DrawTexturePro divides instead, which differs in the last float bit) and the
/// the quad is drawn as two triangles. On a minified sprite a pixel centre often lands exactly on a texel boundary, and
/// which texel the GPU picks there depends on the last bit of the interpolated coordinate.
fn drawSprite(tex: rl.Texture2D, src: draw.Rect, d: rl.Rectangle, c: rl.Color) void {
    const iw: f32 = 1.0 / @as(f32, @floatFromInt(tex.width));
    const ih: f32 = 1.0 / @as(f32, @floatFromInt(tex.height));
    const ul = src.x * iw;
    const ur = (src.x + src.w) * iw;
    const vt = src.y * ih;
    const vb = (src.y + src.h) * ih;
    const x0 = d.x;
    const y0 = d.y;
    const x1 = d.x + d.width;
    const y1 = d.y + d.height;
    rl.rlSetTexture(tex.id);
    rl.rlBegin(rl.RL_TRIANGLES);
    rl.rlColor4ub(c.r, c.g, c.b, c.a);
    const V = struct {
        fn at(u: f32, v: f32, x: f32, y: f32) void {
            rl.rlTexCoord2f(u, v);
            rl.rlVertex2f(x, y);
        }
    };
    V.at(ul, vt, x0, y0);
    V.at(ul, vb, x0, y1);
    V.at(ur, vt, x1, y0);
    V.at(ul, vb, x0, y1);
    V.at(ur, vb, x1, y1);
    V.at(ur, vt, x1, y0);
    rl.rlEnd();
    rl.rlSetTexture(0);
}

/// Gum SpriteRenderer.Draw side snapping at zoom 1 (MathFunctions.RoundToInt = round half away from zero).
fn snapDst(d: draw.Rect, src_w: f32, src_h: f32) rl.Rectangle {
    const x0 = @round(d.x);
    const y0 = @round(d.y);
    const rw = @round(d.x + d.w) - x0;
    const rh = @round(d.y + d.h) - y0;
    const sx: f32 = rw / src_w;
    const sy: f32 = rh / src_h;
    return .{ .x = x0, .y = y0, .width = src_w * sx, .height = src_h * sy };
}

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    project_dir: []const u8,
    options: Options,
    /// Keyed by the path string in the command list (owned copies); a texture is loaded once per path.
    cache: std.StringHashMapUnmanaged(rl.Texture2D) = .empty,
    scissors: std.ArrayList(IRect) = .empty,
    /// TextureId -> texture of the list being executed; reused across calls.
    resolved: std.ArrayList(?rl.Texture2D) = .empty,

    /// `project_dir` is the directory texture paths are relative to (the Gum project directory). The window/GL
    /// context must exist before `execute` (see `Window`).
    pub fn init(gpa: std.mem.Allocator, project_dir: []const u8, options: Options) Error!Renderer {
        return .{ .gpa = gpa, .project_dir = try gpa.dupe(u8, project_dir), .options = options };
    }

    /// Unload textures while the GL context is still alive.
    pub fn deinit(r: *Renderer) void {
        var it = r.cache.iterator();
        while (it.next()) |e| {
            rl.UnloadTexture(e.value_ptr.*);
            r.gpa.free(e.key_ptr.*);
        }
        r.cache.deinit(r.gpa);
        r.scissors.deinit(r.gpa);
        r.resolved.deinit(r.gpa);
        r.gpa.free(r.project_dir);
        r.* = undefined;
    }

    fn load(r: *Renderer, rel: []const u8) Error!rl.Texture2D {
        if (r.cache.get(rel)) |t| return t;
        const full = try std.fs.path.joinZ(r.gpa, &.{ r.project_dir, rel });
        defer r.gpa.free(full);
        const tex = rl.LoadTexture(full.ptr);
        if (tex.id == 0) return error.TextureLoadFailed;
        rl.SetTextureFilter(tex, switch (r.options.filter) {
            .nearest => rl.TEXTURE_FILTER_POINT,
            .bilinear => rl.TEXTURE_FILTER_BILINEAR,
        });
        rl.SetTextureWrap(tex, rl.TEXTURE_WRAP_CLAMP);
        const key = try r.gpa.dupe(u8, rel);
        errdefer r.gpa.free(key);
        try r.cache.put(r.gpa, key, tex);
        return tex;
    }

    fn texture(r: *Renderer, list: draw.CommandList, id: draw.TextureId) Error!rl.Texture2D {
        if (id >= list.textures.len) return error.BadTextureId;
        if (r.resolved.items[id]) |t| return t;
        const t = try r.load(list.textures[id]);
        r.resolved.items[id] = t;
        return t;
    }

    /// Draws `list` into the current framebuffer: an `Offscreen` between `begin` and `end` (`.offscreen`) or the window
    /// inside the host's `BeginDrawing` (`.window`). `canvas_w/h` bound the scissor stack. Backface culling and the
    /// scissor are changed while drawing and restored before returning (the host's own scissor, if any, is also
    /// restored whenever the list's scissor stack empties); queued geometry is flushed.
    pub fn execute(r: *Renderer, list: draw.CommandList, canvas_w: u32, canvas_h: u32, target: Target) Error!void {
        r.resolved.clearRetainingCapacity();
        try r.resolved.appendNTimes(r.gpa, null, list.textures.len);
        r.scissors.clearRetainingCapacity();
        rl.rlDrawRenderBatchActive(); // the host's earlier draws keep the host's state
        const host = HostState.save();
        rl.rlDisableBackfaceCulling(); // drawSprite's triangle winding is not raylib's
        defer {
            r.scissors.clearRetainingCapacity();
            rl.rlDrawRenderBatchActive();
            host.restore();
        }
        const canvas: IRect = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(canvas_w), .y1 = @intCast(canvas_h) };
        for (list.commands) |cmd| switch (cmd) {
            .quad => |q| {
                const tex = try r.texture(list, q.texture);
                drawSprite(tex, q.src, snapDst(q.dst, q.src.w, q.src.h), tint(q.tint));
            },
            .nine_slice => |n| try r.nineSlice(try r.texture(list, n.texture), n),
            .scissor_push => |s| {
                const parent = if (r.scissors.items.len > 0) r.scissors.items[r.scissors.items.len - 1] else canvas;
                const next = parent.intersect(IRect.fromRect(s));
                try r.scissors.append(r.gpa, next);
                next.apply(target);
            },
            .scissor_pop => {
                std.debug.assert(r.scissors.items.len > 0);
                _ = r.scissors.pop();
                if (r.scissors.getLastOrNull()) |top| top.apply(target) else host.restoreScissor();
            },
        };
    }

    /// Gum's NineSlice (RefreshSourceRectangles, NineSliceBorders.ComputeAxis, Render) in f32, like GumDrawer.NineSlice.
    /// Per axis, a length under two scaled borders shrinks the destination border to `length * scale / sum` and the source
    /// border to `min(full, round(length / sum))` (the axes shrink independently); the middle is `max(0, length - b - b)`
    /// and the far pieces sit at `b + middle`. A bottom row of an odd-height nine-slice no taller than two full borders
    /// takes one source row less.
    fn nineSlice(r: *Renderer, tex: rl.Texture2D, n: draw.NineSlice) Error!void {
        _ = r;
        const c = tint(n.tint);
        const s = n.src;
        const d = n.dst;
        const full: i32 = @intFromFloat(@round(n.border));
        const used_w: i32 = @intFromFloat(@round(s.w));
        const used_h: i32 = @intFromFloat(@round(s.h));
        const scale: f32 = n.dst_border / n.border;
        const ax = axis(full, scale, n.dst_border, d.w);
        const ay = axis(full, scale, n.dst_border, d.h);
        var sb_bottom = ay.src;
        if (d.h <= @as(f32, @floatFromInt(full * 2)) and @mod(d.h, 2) == 1) sb_bottom -= 1;

        const mid_w = @max(0, d.w - ax.dst - ax.dst);
        const mid_h = @max(0, d.h - ay.dst - ay.dst);
        const dx = [3]f32{ d.x, d.x + ax.dst, d.x + (ax.dst + mid_w) };
        const dy = [3]f32{ d.y, d.y + ay.dst, d.y + (ay.dst + mid_h) };
        const dw = [3]f32{ ax.dst, mid_w, ax.dst };
        const dh = [3]f32{ ay.dst, mid_h, ay.dst };
        const fw: f32 = @floatFromInt(full);
        const uw: f32 = @floatFromInt(used_w);
        const uh: f32 = @floatFromInt(used_h);
        const sbx: f32 = @floatFromInt(ax.src);
        const sby: f32 = @floatFromInt(ay.src);
        const sbb: f32 = @floatFromInt(sb_bottom);
        const sx = [3]f32{ s.x, s.x + sbx, s.x + uw - sbx };
        const sy = [3]f32{ s.y, s.y + sby, s.y + uh - sbb };
        const sw = [3]f32{ sbx, uw - fw * 2, sbx };
        const sh = [3]f32{ sby, uh - fw * 2, sbb };
        for (0..3) |j| for (0..3) |i| {
            if (dw[i] <= 0 or dh[j] <= 0 or sw[i] <= 0 or sh[j] <= 0) continue;
            drawPiece(tex, sx[i], sy[j], sw[i], sh[j], dx[i], dy[j], dw[i], dh[j], c);
        };
    }
};

const Axis = struct { dst: f32, src: i32 };

/// NineSliceBorders.ComputeAxis for equal near and far scales: destination border and shared source border.
fn axis(full: i32, scale: f32, dst_border: f32, length_in: f32) Axis {
    const sum: f32 = scale + scale;
    const length = @max(0, length_in);
    const f: f32 = @floatFromInt(full);
    const dest = if (f * sum > length) length * scale / sum else dst_border;
    const src: i32 = @min(full, @as(i32, @intFromFloat(@round(length / sum))));
    return .{ .dst = dest, .src = src };
}

/// One sprite through Gum's two stages (GumDrawer.Sprite): Sprite.Render turns the destination size into a scale
/// (`w / (ratio * textureWidth)`, ratio = sourceWidth / textureWidth), then SpriteRenderer.Draw rounds both sides to
/// whole pixels and hands SpriteBatch `scale = roundedSize / sourceSize`.
fn drawPiece(tex: rl.Texture2D, sx: f32, sy: f32, sw: f32, sh: f32, px: f32, py: f32, w: f32, h: f32, c: rl.Color) void {
    if (sw <= 0 or sh <= 0) return;
    const isw = @round(sw);
    const ish = @round(sh);
    const tw: f32 = @floatFromInt(tex.width);
    const th: f32 = @floatFromInt(tex.height);
    const ratio_w: f32 = isw / tw;
    const ratio_h: f32 = ish / th;
    const scale_x: f32 = w / (ratio_w * tw);
    const scale_y: f32 = h / (ratio_h * th);
    const x = @round(px);
    const y = @round(py);
    const rw = @round(px + isw * scale_x) - x;
    const rh = @round(py + ish * scale_y) - y;
    const kx: f32 = rw / isw;
    const ky: f32 = rh / ish;
    drawSprite(tex, .{ .x = @round(sx), .y = @round(sy), .w = isw, .h = ish }, .{ .x = x, .y = y, .width = isw * kx, .height = ish * ky }, c);
}

/// A hidden window, which exists only to own the GL context. Open before creating textures or render targets.
pub const Window = struct {
    /// raylib logs every file load at INFO; keep only errors. Callable before the window exists.
    pub fn quietLogs() void {
        rl.SetTraceLogLevel(rl.LOG_ERROR);
    }
    pub fn open() void {
        quietLogs();
        rl.SetConfigFlags(rl.FLAG_WINDOW_HIDDEN);
        rl.InitWindow(16, 16, "gk_gum");
    }
    pub fn close() void {
        rl.CloseWindow();
    }
    pub fn isReady() bool {
        return rl.IsWindowReady();
    }
};

/// RGBA render target in MonoGame's orientation (image row 0 at GL y = 0), so `readRgba` copies rows as stored.
/// Draw into it with `Renderer.execute(..., .offscreen)` between `begin` and `end`.
pub const Offscreen = struct {
    target: rl.RenderTexture2D,
    width: u32,
    height: u32,

    pub fn init(width: u32, height: u32) error{RenderTargetFailed}!Offscreen {
        const t = rl.LoadRenderTexture(@intCast(width), @intCast(height));
        if (t.id == 0) return error.RenderTargetFailed;
        return .{ .target = t, .width = width, .height = height };
    }

    pub fn deinit(o: *Offscreen) void {
        rl.UnloadRenderTexture(o.target);
    }

    /// Starts drawing and clears to an opaque `background`.
    pub fn begin(o: *Offscreen, background: draw.Color) void {
        rl.BeginTextureMode(o.target);
        // MonoGame renders to a target with image row 0 at GL y = 0 (it flips y in the vertex shader), unlike raylib's
        // default of row 0 at the top of GL space. The raster position of a pixel centre relative to a texel boundary
        // is mirrored between the two, so match MonoGame's, or tied minification picks differ.
        rl.rlMatrixMode(rl.RL_PROJECTION);
        rl.rlLoadIdentity();
        rl.rlOrtho(0, @floatFromInt(o.width), 0, @floatFromInt(o.height), 0, 1);
        rl.rlMatrixMode(rl.RL_MODELVIEW);
        rl.ClearBackground(tint(background));
    }

    pub fn end(o: *Offscreen) void {
        _ = o;
        rl.EndTextureMode();
    }

    /// Top-down RGBA8 pixels, `width * height * 4` bytes, owned by the caller.
    pub fn readRgba(o: *Offscreen, gpa: std.mem.Allocator) ![]u8 {
        var img = rl.LoadImageFromTexture(o.target.texture);
        defer rl.UnloadImage(img);
        if (img.data == null) return error.ReadbackFailed;
        rl.ImageFormat(&img, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8);
        const stride = o.width * 4;
        const out = try gpa.alloc(u8, stride * o.height);
        const src: [*]const u8 = @ptrCast(img.data.?);
        for (0..o.height) |y| {
            @memcpy(out[y * stride ..][0..stride], src[y * stride ..][0..stride]);
        }
        return out;
    }
};

/// Renders a list to a PNG file: window must be open. Convenience over Offscreen + readRgba + ExportImage.
pub fn renderToPng(
    gpa: std.mem.Allocator,
    r: *Renderer,
    list: draw.CommandList,
    width: u32,
    height: u32,
    background: draw.Color,
    path: [:0]const u8,
) !void {
    var off = try Offscreen.init(width, height);
    defer off.deinit();
    off.begin(background);
    r.execute(list, width, height, .offscreen) catch |e| {
        off.end();
        return e;
    };
    off.end();
    const px = try off.readRgba(gpa);
    defer gpa.free(px);
    flattenToOpaque(px);
    try writePng(px, width, height, path);
}

/// Forces alpha to 255, as gumcli's screenshot does for a requested background (ScreenshotAlphaFlattener.cs): blending
/// translucent content over the opaque clear colour leaves partial alpha in the target, which Gum's PNG then discards.
pub fn flattenToOpaque(rgba: []u8) void {
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) rgba[i] = 255;
}

pub fn writePng(rgba: []u8, width: u32, height: u32, path: [:0]const u8) error{ExportFailed}!void {
    const img: rl.Image = .{
        .data = rgba.ptr,
        .width = @intCast(width),
        .height = @intCast(height),
        .mipmaps = 1,
        .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8,
    };
    if (!rl.ExportImage(img, path.ptr)) return error.ExportFailed;
}

pub fn parseColor(hex: []const u8) ?draw.Color {
    if (hex.len != 6 and hex.len != 8) return null;
    const v = std.fmt.parseInt(u32, hex, 16) catch return null;
    if (hex.len == 6) return .{ .r = @intCast(v >> 16), .g = @intCast((v >> 8) & 255), .b = @intCast(v & 255), .a = 255 };
    return .{ .r = @intCast(v >> 24), .g = @intCast((v >> 16) & 255), .b = @intCast((v >> 8) & 255), .a = @intCast(v & 255) };
}
