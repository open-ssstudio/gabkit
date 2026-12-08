//! raylib execution of a GabKit UI display list.
const std = @import("std");
const ui = @import("gk_ui");
const draw = ui.draw;
pub const rl = @import("rl");

pub fn tint(c: draw.Color) rl.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

fn rect(r: draw.Rect) rl.Rectangle {
    return .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
}

/// Which framebuffer `Renderer.execute` draws into. The two differ in orientation, so the scissor maps differently.
pub const Target = enum {
    /// An `Offscreen` between `begin` and `end`: image row 0 at GL y = 0, as MonoGame renders.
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

    fn clipped(parent: IRect, r: draw.Rect) IRect {
        const x0 = boundedEdge(r.x, parent.x0, parent.x1);
        const y0 = boundedEdge(r.y, parent.y0, parent.y1);
        return .{
            .x0 = x0,
            .y0 = y0,
            .x1 = boundedEdge(r.x + r.w, x0, parent.x1),
            .y1 = boundedEdge(r.y + r.h, y0, parent.y1),
        };
    }

    fn boundedEdge(value: f32, low: i32, high: i32) i32 {
        if (std.math.isNan(value) or value <= @as(f32, @floatFromInt(low))) return low;
        if (value >= @as(f32, @floatFromInt(high))) return high;
        return @intFromFloat(value);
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
fn drawSprite(tex: rl.Texture2D, src: draw.Rect, d: rl.Rectangle, c: rl.Color, shear: [2]f32, affine: ?draw.Affine) void {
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
        fn at(u: f32, v: f32, x: f32, y: f32, m: ?draw.Affine) void {
            rl.rlTexCoord2f(u, v);
            const pos = if (m) |map| map.point(x, y) else .{ x, y };
            rl.rlVertex2f(pos[0], pos[1]);
        }
    };
    V.at(ul, vt, x0 + shear[0], y0, affine);
    V.at(ul, vb, x0 + shear[1], y1, affine);
    V.at(ur, vt, x1 + shear[0], y0, affine);
    V.at(ul, vb, x0 + shear[1], y1, affine);
    V.at(ur, vb, x1 + shear[1], y1, affine);
    V.at(ur, vt, x1 + shear[0], y0, affine);
    rl.rlEnd();
    rl.rlSetTexture(0);
}

/// One quad of a filled sprite: the corners are in Z order and draw as the triangles 0-2-1 and 2-3-1, like `drawSprite`.
fn drawPiece(tex: rl.Texture2D, piece: ui.fill.Piece, c: rl.Color, affine: ?draw.Affine) void {
    const iw: f32 = 1.0 / @as(f32, @floatFromInt(tex.width));
    const ih: f32 = 1.0 / @as(f32, @floatFromInt(tex.height));
    rl.rlSetTexture(tex.id);
    rl.rlBegin(rl.RL_TRIANGLES);
    rl.rlColor4ub(c.r, c.g, c.b, c.a);
    for ([_]usize{ 0, 2, 1, 2, 3, 1 }) |i| {
        rl.rlTexCoord2f(piece.src[i][0] * iw, piece.src[i][1] * ih);
        const pos = if (affine) |m| m.point(piece.pos[i][0], piece.pos[i][1]) else piece.pos[i];
        rl.rlVertex2f(pos[0], pos[1]);
    }
    rl.rlEnd();
    rl.rlSetTexture(0);
}

/// A sprite or a nine-slice cell, cut to what `fill` keeps (all of it when null).
fn drawCell(tex: rl.Texture2D, node: draw.Rect, src: draw.Rect, dst: draw.Rect, c: rl.Color, affine: ?draw.Affine, fill: ?draw.Fill) void {
    const f = fill orelse return drawSprite(tex, src, rect(dst), c, .{ 0, 0 }, affine);
    var pieces: [ui.fill.max_pieces]ui.fill.Piece = undefined;
    const out = pieces[0..ui.fill.piecesPerCell(f)];
    ui.fill.cell(f, node, dst, src, out);
    for (out) |piece| drawPiece(tex, piece, c, affine);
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
        rl.InitWindow(16, 16, "gk_ui");
    }
    pub fn close() void {
        rl.CloseWindow();
    }
    pub fn isReady() bool {
        return rl.IsWindowReady();
    }
};

extern fn gk_offscreen_init() bool;
extern fn gk_offscreen_deinit() void;

pub const OffscreenContext = struct {
    headless: bool,

    pub fn open() error{DisplayUnavailable}!OffscreenContext {
        Window.quietLogs();
        if (@import("builtin").os.tag == .linux and gk_offscreen_init()) return .{ .headless = true };
        Window.open();
        if (!Window.isReady()) return error.DisplayUnavailable;
        return .{ .headless = false };
    }

    pub fn close(context: OffscreenContext) void {
        if (@import("builtin").os.tag == .linux and context.headless)
            gk_offscreen_deinit()
        else
            Window.close();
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
        if (!rl.rlFramebufferComplete(t.id)) {
            rl.UnloadRenderTexture(t);
            return error.RenderTargetFailed;
        }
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

const Allocator = std.mem.Allocator;

const Sdf = struct {
    const spread: f32 = 6;
    const Uniform = enum { softness, spread, syntheticBold, outlineWidth, outlineColor, shadowOffset, shadowColor, atlasTexel };
    shader: rl.Shader,
    locations: std.EnumArray(Uniform, c_int),

    fn init() !Sdf {
        const source = @embedFile("shaders/sdf.fs");
        const shader = rl.LoadShaderFromMemory(null, if (rl.rlGetVersion() == rl.RL_OPENGL_ES_20)
            "#version 100\n" ++ source
        else
            "#version 330\n" ++ source);
        if (!rl.IsShaderValid(shader) or rl.GetShaderLocation(shader, "spread") < 0) return error.SdfShaderFailed;
        var state: Sdf = .{ .shader = shader, .locations = undefined };
        for (std.enums.values(Uniform)) |field| state.locations.set(field, rl.GetShaderLocation(shader, @tagName(field)));
        rl.rlEnableShader(shader.id);
        state.uniform(.spread, spread, rl.SHADER_UNIFORM_FLOAT);
        return state;
    }

    fn uniform(s: Sdf, id: Uniform, value: anytype, kind: c_int) void {
        const location = s.locations.get(id);
        if (location >= 0) rl.rlSetUniform(location, &value, kind, 1);
    }

    const Params = struct {
        softness: f32,
        bold: f32,
        outline: f32,
        outline_color: [4]f32,
        shadow: [2]f32,
        shadow_color: [4]f32,
        texel: [2]f32,

        fn init(g: draw.Glyph, texture: rl.Texture2D) Params {
            const factor = g.sdf_texels_per_canvas;
            const softness = std.math.clamp(0.55 * g.sdf_texels_per_device_pixel, 0.01, spread - 0.01);
            return .{
                .softness = softness,
                .bold = g.sdf_bold,
                .outline = if (g.outline) |effect| @min(effect.width * factor, spread - softness) else 0,
                .outline_color = if (g.outline) |effect| rgba(effect.color) else @splat(0),
                .shadow = if (g.shadow) |effect| .{ effect.offset[0] * factor, effect.offset[1] * factor } else @splat(0),
                .shadow_color = if (g.shadow) |effect| rgba(effect.color) else @splat(0),
                .texel = .{ 1 / @as(f32, @floatFromInt(texture.width)), 1 / @as(f32, @floatFromInt(texture.height)) },
            };
        }

        fn rgba(color: draw.Color) [4]f32 {
            return .{ channel(color.r), channel(color.g), channel(color.b), channel(color.a) };
        }

        fn channel(value: u8) f32 {
            return @as(f32, @floatFromInt(value)) / 255;
        }
    };

    fn apply(s: Sdf, p: Params, begin: bool) void {
        if (begin) rl.BeginShaderMode(s.shader) else rl.rlDrawRenderBatchActive();
        rl.rlEnableShader(s.shader.id);
        s.uniform(.softness, p.softness, rl.SHADER_UNIFORM_FLOAT);
        s.uniform(.syntheticBold, p.bold, rl.SHADER_UNIFORM_FLOAT);
        s.uniform(.outlineWidth, p.outline, rl.SHADER_UNIFORM_FLOAT);
        s.uniform(.outlineColor, p.outline_color, rl.SHADER_UNIFORM_VEC4);
        s.uniform(.shadowOffset, p.shadow, rl.SHADER_UNIFORM_VEC2);
        s.uniform(.shadowColor, p.shadow_color, rl.SHADER_UNIFORM_VEC4);
        s.uniform(.atlasTexel, p.texel, rl.SHADER_UNIFORM_VEC2);
    }
};

pub const Renderer = struct {
    a: Allocator,
    textures: []rl.Texture2D = &.{},
    assets: []const ui.uib.Texture = &.{},
    atlases: std.ArrayList(rl.Texture2D) = .empty,
    pixels: std.ArrayList(u8) = .empty,
    sdf: ?Sdf = null,
    linear: bool = false,

    pub fn init(a: Allocator) Renderer {
        return .{ .a = a };
    }

    pub fn deinit(r: *Renderer) void {
        r.clearTextures();
        for (r.atlases.items) |tex| {
            if (tex.id != 0) rl.UnloadTexture(tex);
        }
        r.atlases.deinit(r.a);
        r.pixels.deinit(r.a);
        if (r.sdf) |sdf| rl.UnloadShader(sdf.shader);
    }

    fn clearTextures(r: *Renderer) void {
        for (r.textures[0..r.assets.len]) |tex| {
            if (tex.id != 0) rl.UnloadTexture(tex);
        }
        r.a.free(r.textures);
        r.textures = &.{};
        r.assets = &.{};
    }

    /// Bind the model's texture table at load time; files are loaded as the list first uses them.
    pub fn bind(r: *Renderer, list: draw.CommandList) !void {
        r.clearTextures();
        r.textures = try r.a.alloc(rl.Texture2D, list.textures.len);
        @memset(r.textures, std.mem.zeroes(rl.Texture2D));
        r.assets = list.textures;
    }

    /// After binding the model, store a borrowed runtime texture handle.
    /// Replace the handle when reusing an ID. Pass a zero texture to clear an entry.
    /// Rebinding a different model (`bind`, or `prepare` with a new texture slice) clears every
    /// runtime entry, so set them again afterwards.
    pub fn setTexture(r: *Renderer, id: draw.TextureId, texture: rl.Texture2D) !void {
        if (id < r.assets.len) return error.BadTextureId;
        if (id >= r.textures.len) {
            const old_len = r.textures.len;
            r.textures = try r.a.realloc(r.textures, @as(usize, id) + 1);
            @memset(r.textures[old_len..], std.mem.zeroes(rl.Texture2D));
        }
        r.textures[id] = texture;
    }

    /// Apply an upload batch before drawing. An atlas ID is scoped to this renderer's text engine.
    pub fn upload(r: *Renderer, infos: ui.Frame.AtlasInfos, uploads: []const ui.text_api.Upload) !void {
        for (uploads) |u| {
            if (u.atlas >= r.atlases.items.len) {
                const old = r.atlases.items.len;
                try r.atlases.resize(r.a, @as(usize, u.atlas) + 1);
                @memset(r.atlases.items[old..], std.mem.zeroes(rl.Texture2D));
            }
            const texture = &r.atlases.items[u.atlas];
            const info = infos.get(u.atlas);
            if (info.mode == .sdf and r.sdf == null) r.sdf = try Sdf.init();
            if (texture.id == 0) {
                texture.* = .{
                    .id = rl.rlLoadTexture(null, @intCast(info.w), @intCast(info.h), rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1),
                    .width = @intCast(info.w),
                    .height = @intCast(info.h),
                    .mipmaps = 1,
                    .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8,
                };
                if (texture.id == 0) return error.TextureLoadFailed;
                rl.SetTextureFilter(texture.*, if (info.mode == .sdf) rl.TEXTURE_FILTER_BILINEAR else rl.TEXTURE_FILTER_POINT);
                rl.SetTextureWrap(texture.*, rl.TEXTURE_WRAP_CLAMP);
            }
            try r.pixels.resize(r.a, u.pixels.len * 4);
            for (u.pixels, 0..) |value, i| r.pixels.items[i * 4 ..][0..4].* = if (info.mode == .sdf)
                .{ value, value, value, 255 }
            else
                .{ 255, 255, 255, value };
            rl.UpdateTextureRec(texture.*, .{
                .x = @floatFromInt(u.x),
                .y = @floatFromInt(u.y),
                .width = @floatFromInt(u.w),
                .height = @floatFromInt(u.h),
            }, r.pixels.items.ptr);
        }
    }

    pub fn prepare(r: *Renderer, list: draw.CommandList, base: []const u8) !void {
        if (r.assets.ptr != list.textures.ptr or r.assets.len != list.textures.len) try r.bind(list);
        for (list.commands) |command| {
            const id = switch (command) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (id >= r.textures.len) return error.BadTextureId;
            if (r.textures[id].id != 0) continue;
            if (id >= list.textures.len) return error.BadTextureId;
            const asset = list.textures[id];
            const path = try std.fs.path.joinZ(r.a, &.{ base, asset.path });
            defer r.a.free(path);
            const tex = rl.LoadTexture(path.ptr);
            if (tex.id == 0) {
                std.debug.print("could not load texture {s}\n", .{path});
                return error.TextureLoadFailed;
            }
            rl.SetTextureFilter(tex, if (r.linear) rl.TEXTURE_FILTER_BILINEAR else rl.TEXTURE_FILTER_POINT);
            rl.SetTextureWrap(tex, rl.TEXTURE_WRAP_CLAMP);
            r.textures[id] = tex;
        }
    }

    /// The per-command texture state: a filter other than the renderer's, or a repeating wrap. raylib keeps both on the
    /// texture, so a command that changes them flushes before and after. `sharp` has no raylib form and draws point.
    const Sampler = struct {
        filter: ?c_int,
        restore_filter: c_int,
        repeat: bool,

        fn begin(s: Sampler, tex: rl.Texture2D) void {
            if (s.filter == null and !s.repeat) return;
            rl.rlDrawRenderBatchActive();
            if (s.filter) |f| rl.SetTextureFilter(tex, f);
            if (s.repeat) rl.SetTextureWrap(tex, rl.TEXTURE_WRAP_REPEAT);
        }

        fn end(s: Sampler, tex: rl.Texture2D) void {
            if (s.filter == null and !s.repeat) return;
            rl.rlDrawRenderBatchActive();
            if (s.filter != null) rl.SetTextureFilter(tex, s.restore_filter);
            if (s.repeat) rl.SetTextureWrap(tex, rl.TEXTURE_WRAP_CLAMP);
        }
    };

    fn samplerFor(r: *const Renderer, id: draw.TextureId, filter: ?draw.Filter, repeat: bool) Sampler {
        const default: c_int = if (r.linear) rl.TEXTURE_FILTER_BILINEAR else rl.TEXTURE_FILTER_POINT;
        const wanted: c_int = if (filter) |f| (if (f == .linear) rl.TEXTURE_FILTER_BILINEAR else rl.TEXTURE_FILTER_POINT) else default;
        // A runtime texture keeps whatever filter its owner gave it; only a baked one is known to use the default.
        return .{ .filter = if (wanted != default and id < r.assets.len) wanted else null, .restore_filter = default, .repeat = repeat };
    }

    pub fn execute(r: *const Renderer, list: draw.CommandList, width: u32, height: u32, target: Target) !void {
        const host = HostState.save();
        defer host.restore();
        rl.rlDrawRenderBatchActive();
        rl.rlDisableBackfaceCulling();
        var clips: [257]IRect = undefined;
        var depth: usize = 0;
        clips[0] = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(width), .y1 = @intCast(height) };
        if (host.scissor) {
            const box = host.box;
            const y = if (target == .offscreen) box[1] else rl.rlGetFramebufferHeight() - box[1] - box[3];
            clips[0] = clips[0].intersect(.{ .x0 = box[0], .y0 = y, .x1 = box[0] + box[2], .y1 = y + box[3] });
        }
        var active: ?Sdf.Params = null;
        defer if (active != null) rl.EndShaderMode();
        var linear_bitmap: ?rl.Texture2D = null;
        defer if (linear_bitmap) |texture| setBitmapFilter(texture, rl.TEXTURE_FILTER_POINT);
        for (list.commands) |command| {
            const rotated_bitmap = command == .glyph and command.glyph.mode == .bitmap and (if (command.glyph.affine) |m| !m.snapped else false);
            if (linear_bitmap) |texture| {
                if (!rotated_bitmap or command.glyph.atlas >= r.atlases.items.len or
                    r.atlases.items[command.glyph.atlas].id != texture.id)
                {
                    setBitmapFilter(texture, rl.TEXTURE_FILTER_POINT);
                    linear_bitmap = null;
                }
            }
            if (command != .glyph or command.glyph.mode != .sdf) {
                if (active != null) rl.EndShaderMode();
                active = null;
            }
            switch (command) {
                // The raylib backend does not draw UI particles (the SDL host does).
                .particles => {},
                .quad => |q| {
                    if (q.texture >= r.textures.len or r.textures[q.texture].id == 0) return error.BadTextureId;
                    const tex = r.textures[q.texture];
                    const sampler = r.samplerFor(q.texture, q.filter, q.isTiled());
                    sampler.begin(tex);
                    drawCell(tex, q.dst, q.src, q.dst, tint(q.tint), q.affine, q.fill);
                    sampler.end(tex);
                },
                .solid => |q| {
                    const white: rl.Texture2D = .{ .id = rl.rlGetTextureIdDefault(), .width = 1, .height = 1 };
                    drawSprite(white, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, rect(q.dst), tint(q.tint), .{ 0, 0 }, q.affine);
                },
                .rects => |*fills| {
                    const white: rl.Texture2D = .{ .id = rl.rlGetTextureIdDefault(), .width = 1, .height = 1 };
                    for (0..fills.items.len) |i| if (fills.solid(i)) |q|
                        drawSprite(white, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, rect(q.dst), tint(q.tint), .{ 0, 0 }, q.affine);
                },
                .nine_slice => |q| {
                    if (q.texture >= r.textures.len or r.textures[q.texture].id == 0) return error.BadTextureId;
                    const tex = r.textures[q.texture];
                    const sampler = r.samplerFor(q.texture, q.filter, false);
                    sampler.begin(tex);
                    nineSlice(tex, q);
                    sampler.end(tex);
                },
                .glyph => |g| {
                    if (g.atlas >= r.atlases.items.len or r.atlases.items[g.atlas].id == 0) return error.BadAtlasId;
                    const texture = r.atlases.items[g.atlas];
                    if (g.mode == .sdf) {
                        const sdf = r.sdf orelse return error.SdfShaderFailed;
                        const params = Sdf.Params.init(g, texture);
                        if (active == null or !std.meta.eql(active.?, params)) {
                            sdf.apply(params, active == null);
                            active = params;
                        }
                    }
                    if (rotated_bitmap and linear_bitmap == null) {
                        setBitmapFilter(texture, rl.TEXTURE_FILTER_BILINEAR);
                        linear_bitmap = texture;
                    }
                    drawSprite(texture, g.src, rect(g.dst), tint(g.tint), g.shear, g.affine);
                },
                .scissor_push => |clip| {
                    if (depth + 1 == clips.len) return error.BadScissor;
                    clips[depth + 1] = clips[depth].clipped(clip);
                    depth += 1;
                    clips[depth].apply(target);
                },
                .paint_scissor_push => return error.BadScissor,
                // A 3D view needs the SDL host drawer; this backend draws nothing for it.
                .view3d => {},
                .scissor_pop => {
                    if (depth == 0) return error.BadScissor;
                    depth -= 1;
                    if (depth == 0) host.restoreScissor() else clips[depth].apply(target);
                },
            }
        }
        if (depth != 0) return error.BadScissor;
    }
};

fn setBitmapFilter(texture: rl.Texture2D, filter: c_int) void {
    rl.rlDrawRenderBatchActive();
    rl.SetTextureFilter(texture, filter);
}

fn nineSlice(texture: rl.Texture2D, q: draw.NineSlice) void {
    const sx = [4]f32{ q.src.x, q.src.x + q.border, q.src.x + q.src.w - q.border, q.src.x + q.src.w };
    const sy = [4]f32{ q.src.y, q.src.y + q.border, q.src.y + q.src.h - q.border, q.src.y + q.src.h };
    const dx, const dy = q.destinationEdges();
    for (0..3) |y| for (0..3) |x| {
        const src: draw.Rect = .{ .x = sx[x], .y = sy[y], .w = sx[x + 1] - sx[x], .h = sy[y + 1] - sy[y] };
        const dst: draw.Rect = .{ .x = dx[x], .y = dy[y], .w = dx[x + 1] - dx[x], .h = dy[y + 1] - dy[y] };
        if (src.w <= 0 or src.h <= 0 or dst.w <= 0 or dst.h <= 0) continue;
        drawCell(texture, q.dst, src, dst, tint(q.tint), q.affine, q.fill);
    };
}

pub fn writePng(rgba: []u8, width: u32, height: u32, path: [:0]const u8) !void {
    const img: rl.Image = .{
        .data = rgba.ptr,
        .width = @intCast(width),
        .height = @intCast(height),
        .mipmaps = 1,
        .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8,
    };
    if (!rl.ExportImage(img, path.ptr)) return error.ExportFailed;
}

test "mirrored sprites and nine-slices match horizontally flipped pixels" {
    const a = std.testing.allocator;
    const context = OffscreenContext.open() catch return error.SkipZigTest;
    defer context.close();
    var target = try Offscreen.init(16, 16);
    defer target.deinit();
    const pixels = [_]u8{
        255, 0,  0,  255, 0,  255, 0,   255, 0,   0,   255, 255,
        32,  64, 96, 255, 16, 128, 8,   255, 0,   255, 255, 255,
        8,   64, 32, 255, 96, 8,   128, 255, 128, 32,  255, 255,
    };
    const id = rl.rlLoadTexture(&pixels, 3, 3, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1);
    try std.testing.expect(id != 0);
    const texture: rl.Texture2D = .{ .id = id, .width = 3, .height = 3 };
    defer rl.UnloadTexture(texture);
    rl.SetTextureFilter(texture, rl.TEXTURE_FILTER_POINT);
    var renderer = Renderer.init(a);
    defer renderer.deinit();
    const model: ui.uib.Model = .{
        .documents = &.{.{ .name = "Screen", .kind = .screen, .canvas = .{ 16, 16 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
        .nodes = &.{
            .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{
                .name = "Sprite",
                .anchor = .center,
                .pivot = .{ 0.5, 0.5 },
                .size = .{ .w = .{ .px = 12 }, .h = .{ .px = 12 } },
                .sprite = .{ .tex = "mirror.png" },
            } },
            .{ .end = 3, .component = null, .local = .{
                .name = "Panel",
                .anchor = .center,
                .pivot = .{ 0.5, 0.5 },
                .size = .{ .w = .{ .px = 12 }, .h = .{ .px = 12 } },
                .nine = .{ .tex = "mirror.png", .border = 1, .border_scale = 2.5 },
            } },
        },
        .textures = &.{.{ .path = "mirror.png", .width = 3, .height = 3 }},
    };
    var project: ui.Project = .{ .arena = .init(a), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 16, 16 } });
    defer screen.deinit();
    try renderer.setTexture(0, texture);

    for ([_]ui.tree.Id{ 1, 2 }) |node| {
        try screen.node(1).set(.visible, node == 1);
        try screen.node(2).set(.visible, node == 2);
        const sprite = screen.node(node);
        var reference: [16 * 16 * 4]u8 = undefined;
        for ([_]f32{ 1, -1 }) |sx| {
            try sprite.setPaintTransform(.{ .sx = sx });
            const display = try screen.collect();
            try std.testing.expectEqual(1, display.list.commands.len);
            target.begin(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
            {
                defer target.end();
                try renderer.execute(display.list, 16, 16, .offscreen);
            }
            const actual = try target.readRgba(a);
            defer a.free(actual);
            if (sx > 0) {
                @memcpy(&reference, actual);
                try std.testing.expect(reference[(2 * 16 + 2) * 4] != 0);
            } else {
                for (0..16) |y| for (0..16) |x| {
                    const dst = (y * 16 + x) * 4;
                    const src = (y * 16 + (15 - x)) * 4;
                    std.testing.expectEqualSlices(u8, reference[src..][0..4], actual[dst..][0..4]) catch |err| {
                        std.debug.print("node {d} at ({d}, {d})\n", .{ node, x, y });
                        return err;
                    };
                };
            }
        }
    }
}

test "runtime texture replacement draws through the same raylib texture ID" {
    const context = OffscreenContext.open() catch return error.SkipZigTest;
    defer context.close();
    const a = std.testing.allocator;
    const model: ui.uib.Model = .{
        .textures = &.{},
        .documents = &.{.{
            .name = "Screen",
            .kind = .screen,
            .canvas = .{ 4, 4 },
            .base = null,
            .root = 0,
            .exposes = &.{},
            .states = &.{},
            .behaviors = &.{},
        }},
        .nodes = &.{
            .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
            .{ .end = 2, .component = null, .local = .{ .name = "Icon", .sprite = .{ .tex = "" } } },
        },
    };
    var project: ui.Project = .{ .arena = .init(a), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ 4, 4 } });
    defer screen.deinit();
    var renderer = Renderer.init(a);
    defer renderer.deinit();
    var target = try Offscreen.init(4, 4);
    defer target.deinit();

    const id = try screen.registerTexture("live", 1, 1, null);
    const icon = screen.node(screen.runtime.find("Icon").?);
    try icon.setTexture(id);
    try renderer.bind((try screen.collect()).list);

    const colors = [_][4]u8{ .{ 0, 255, 0, 255 }, .{ 255, 0, 0, 255 } };
    for (&colors, 0..) |*color, i| {
        const handle = rl.rlLoadTexture(color, 1, 1, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1);
        try std.testing.expect(handle != 0);
        const texture: rl.Texture2D = .{ .id = handle, .width = 1, .height = 1, .mipmaps = 1, .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8 };
        defer rl.UnloadTexture(texture);
        if (i != 0) try screen.replaceTexture(id, 1, 1, null);
        try renderer.setTexture(id, texture);
        const frame = try screen.collect();
        try std.testing.expect(!frame.relayout);
        try std.testing.expectEqual(id, frame.list.commands[0].quad.texture);
        try renderer.prepare(frame.list, "");
        target.begin(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
        try renderer.execute(frame.list, 4, 4, .offscreen);
        target.end();
        const pixels = try target.readRgba(a);
        defer a.free(pixels);
        for (0..16) |pixel| try std.testing.expectEqualSlices(u8, color, pixels[pixel * 4 ..][0..4]);
    }
}

fn testTexture(comptime w: usize, comptime h: usize, comptime pixel: fn (usize, usize) [4]u8) rl.Texture2D {
    var data: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        data[(y * w + x) * 4 ..][0..4].* = pixel(x, y);
    };
    const id = rl.rlLoadTexture(&data, w, h, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1);
    const texture: rl.Texture2D = .{ .id = id, .width = w, .height = h, .mipmaps = 1, .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8 };
    rl.SetTextureFilter(texture, rl.TEXTURE_FILTER_POINT);
    rl.SetTextureWrap(texture, rl.TEXTURE_WRAP_CLAMP);
    return texture;
}

/// Bright, so every drawn pixel differs from the black background. The red grows to the right, the green downward, and
/// a white notch marks the top-left corner, so a turned or mirrored copy is easy to tell.
fn gradientPixel(x: usize, y: usize) [4]u8 {
    if (x < 6 and y < 6) return .{ 255, 255, 255, 255 };
    return .{ @intCast(90 + x * 150 / 31), @intCast(90 + y * 150 / 31), 200, 255 };
}

/// A 24 by 24 frame with a 6 pixel border.
fn framePixel(x: usize, y: usize) [4]u8 {
    const edge = x < 6 or y < 6 or x >= 18 or y >= 18;
    return if (edge) .{ 240, 190, 60, 255 } else .{ 60, 120, 220, 255 };
}

fn tilePixel(x: usize, y: usize) [4]u8 {
    const on = (x / 4 + y / 4) % 2 == 0;
    if (x == 0 or y == 0) return .{ 255, 255, 255, 255 };
    return if (on) .{ 230, 80, 80, 255 } else .{ 80, 200, 120, 255 };
}

test "fill, nine-slice fill, tile and paint pivot draw through the raylib renderer" {
    const a = std.testing.allocator;
    const context = OffscreenContext.open() catch return error.SkipZigTest;
    defer context.close();
    const width = 360;
    const height = 240;
    var target = try Offscreen.init(width, height);
    defer target.deinit();
    const gradient = testTexture(32, 32, gradientPixel);
    defer rl.UnloadTexture(gradient);
    const frame = testTexture(24, 24, framePixel);
    defer rl.UnloadTexture(frame);
    const checker = testTexture(16, 16, tilePixel);
    defer rl.UnloadTexture(checker);

    const S = struct {
        fn sprite(name: []const u8, x: f32, y: f32, w: f32, h: f32, tex: []const u8) ui.schema.Node {
            return .{ .name = name, .size = .{ .w = .{ .px = w }, .h = .{ .px = h } }, .offset = .{ x, y }, .sprite = .{ .tex = tex } };
        }
    };
    var list: [16]ui.uib.Node = undefined;
    var n: usize = 0;
    list[n] = .{ .end = 0, .component = null, .local = .{ .name = "Root" } };
    n += 1;
    const amounts = [_]f32{ 0.25, 0.5, 0.75, 1 };
    const names = [_][]const u8{ "R25", "R50", "R75", "R100" };
    for (amounts, names, 0..) |amount, name, i| {
        var node = S.sprite(name, 8 + @as(f32, @floatFromInt(i)) * 72, 8, 64, 64, "g.png");
        node.fill = .{ .amount = amount };
        list[n] = .{ .end = 0, .component = null, .local = node };
        n += 1;
    }
    list[n] = .{ .end = 0, .component = null, .local = S.sprite("Plain", 296, 8, 64, 64, "g.png") };
    n += 1;
    var bar = S.sprite("Bar", 8, 84, 160, 16, "g.png");
    bar.fill = .{ .amount = 0.6, .kind = .from_start };
    list[n] = .{ .end = 0, .component = null, .local = bar };
    n += 1;
    var nine = S.sprite("Nine", 8, 108, 160, 24, "f.png");
    nine.sprite = null;
    nine.nine = .{ .tex = "f.png", .border = 6 };
    nine.fill = .{ .amount = 0.6, .kind = .from_start };
    list[n] = .{ .end = 0, .component = null, .local = nine };
    n += 1;
    var nine_ring = nine;
    nine_ring.name = "NineRing";
    nine_ring.offset = .{ 190, 84 };
    nine_ring.size = .{ .w = .{ .px = 64 }, .h = .{ .px = 64 } };
    nine_ring.fill = .{ .amount = 0.4, .clockwise = false, .start_angle = 90 };
    list[n] = .{ .end = 0, .component = null, .local = nine_ring };
    n += 1;
    for ([_]f32{ 0, 0.25, 0.5 }, 0..) |offset, i| {
        var tile = S.sprite("T", 8 + @as(f32, @floatFromInt(i)) * 90, 150, 80, 40, "t.png");
        tile.name = ([_][]const u8{ "T0", "T1", "T2" })[i];
        tile.tile = .{ .scale = 2, .offset = .{ offset, offset } };
        list[n] = .{ .end = 0, .component = null, .local = tile };
        n += 1;
    }
    var ghost = S.sprite("Ghost", 296, 150, 48, 48, "g.png");
    ghost.alpha = 70;
    list[n] = .{ .end = 0, .component = null, .local = ghost };
    n += 1;
    list[n] = .{ .end = 0, .component = null, .local = S.sprite("Turned", 296, 150, 48, 48, "g.png") };
    n += 1;
    for (list[1..n], 1..) |*node, i| node.end = @intCast(i + 1);
    list[0].end = @intCast(n);

    const model: ui.uib.Model = .{
        .documents = &.{.{ .name = "Screen", .kind = .screen, .canvas = .{ width, height }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
        .nodes = list[0..n],
        .textures = &.{
            .{ .path = "g.png", .width = 32, .height = 32 },
            .{ .path = "f.png", .width = 24, .height = 24 },
            .{ .path = "t.png", .width = 16, .height = 16 },
        },
    };
    var project: ui.Project = .{ .arena = .init(a), .model = model, .content_hash = 0 };
    defer project.deinit();
    var screen = try project.create(a, "Screen", .{ .pixels = .{ width, height } });
    defer screen.deinit();
    var renderer = Renderer.init(a);
    defer renderer.deinit();
    try renderer.setTexture(0, gradient);
    try renderer.setTexture(1, frame);
    try renderer.setTexture(2, checker);
    // Scaled and turned about the bottom-right corner: that corner stays where the ghost's is.
    try screen.node(screen.runtime.find("Turned").?).setPaintTransform(.{ .sx = 1.5, .sy = 1.5, .rotation = 30, .pivot = .{ 1, 1 } });

    const display = try screen.collect();
    target.begin(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    {
        defer target.end();
        try renderer.execute(display.list, width, height, .offscreen);
    }
    const pixels = try target.readRgba(a);
    defer a.free(pixels);
    const at = struct {
        fn get(buf: []const u8, x: usize, y: usize) [4]u8 {
            return buf[(y * width + x) * 4 ..][0..4].*;
        }
    }.get;
    const black = [4]u8{ 0, 0, 0, 255 };

    // A full amount is the unfilled sprite, pixel for pixel.
    for (0..64) |y| for (0..64) |x| {
        try std.testing.expectEqualSlices(u8, &at(pixels, 296 + x, 8 + y), &at(pixels, 224 + x, 8 + y));
    };
    // Half a ring from the top, clockwise: the right half is drawn and the left is not.
    try std.testing.expect(!std.mem.eql(u8, &black, &at(pixels, 80 + 48, 8 + 32)));
    try std.testing.expectEqualSlices(u8, &black, &at(pixels, 80 + 16, 8 + 32));
    // A quarter keeps the top-right quadrant only.
    try std.testing.expect(!std.mem.eql(u8, &black, &at(pixels, 8 + 48, 8 + 16)));
    try std.testing.expectEqualSlices(u8, &black, &at(pixels, 8 + 48, 8 + 48));
    try std.testing.expectEqualSlices(u8, &black, &at(pixels, 8 + 16, 8 + 16));
    // A bar of 0.6 of 160 pixels reaches x = 8 + 96.
    try std.testing.expect(!std.mem.eql(u8, &black, &at(pixels, 8 + 90, 84 + 8)));
    try std.testing.expectEqualSlices(u8, &black, &at(pixels, 8 + 100, 84 + 8));
    // Tiles repeat with a period of 32 pixels (16 texels at 2 pixels), so a scroll of one period is the same picture.
    try std.testing.expectEqualSlices(u8, &at(pixels, 8 + 5, 150 + 5), &at(pixels, 8 + 5 + 32, 150 + 5));
    // The turned copy leaves the ghost's bottom-right corner alone: the pixel just inside it is drawn by both.
    try std.testing.expect(!std.mem.eql(u8, &black, &at(pixels, 296 + 46, 150 + 46)));
    writePng(pixels, width, height, "artifacts/fill-shot.png") catch {};
}
