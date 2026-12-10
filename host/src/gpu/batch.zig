const std = @import("std");
const host = @import("../../root.zig");
const draw = host.ui.draw;
const sdl = host.sdl;
const Rect = draw.Rect;
const materials = @import("materials.zig");
const shape2d = @import("shape2d.zig");

pub const Texture = struct {
    handle: *sdl.SDL_GPUTexture,
    width: u32,
    height: u32,
    owner: ?*sdl.SDL_GPUDevice = null,
    mips: bool = false,
    /// Zero for a regular 2D texture, otherwise the number of array layers.
    layers: u32 = 0,
    /// GPU memory the drawer counted for it (profiler); zero for borrowed textures.
    bytes: u64 = 0,
};

pub const Blend = enum {
    straight_alpha,
    premultiplied_alpha,
    additive,
    additive_premultiplied,
    replace,
    /// Subtract source RGB from the target, preserving target alpha.
    reverse_subtract,
    /// Replace only the named channel, preserving other channels and alpha.
    red_only,
    green_only,
    blue_only,
};
/// How a sprite samples its texture when it is not drawn at its source size (`ui.schema.Filter`, so a UI node can name one).
pub const Filter = host.ui.schema.Filter;

/// Repeats a sprite's source over its destination, and scrolls it (`Sprite.tile`).
pub const Tile = struct {
    /// How many times the source appears across `dst` on each axis. 1 (the default) stretches it once, as a plain sprite.
    /// A negative count mirrors the pattern. Zero shows one texel stretched, so a bar can grow from nothing.
    repeat: [2]f32 = .{ 1, 1 },
    /// Scroll, in whole tiles. The pattern moves right and down as it grows, and it wraps, so any value is fine; the
    /// drawer keeps only the fraction so a long scroll stays precise.
    scroll: [2]f32 = .{ 0, 0 },

    /// Whether the sprite is drawn tiled at all.
    pub fn active(t: Tile) bool {
        return t.repeat[0] != 1 or t.repeat[1] != 1 or t.scroll[0] != 0 or t.scroll[1] != 0;
    }

    /// Fraction of a tile, kept in 0 to 1.
    fn wrapped(scroll: f32) f32 {
        return scroll - @floor(scroll);
    }
};

pub const Sprite = struct {
    texture: Texture,
    layer: u16 = 0,
    src: Rect,
    dst: Rect,
    tint: draw.Color,
    /// Straight RGB and an 8-bit mix weight, applied after tint without changing coverage.
    flash: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    /// Premultiplied modes expect both texture RGB and tint RGB premultiplied by their own alpha.
    blend: Blend = .straight_alpha,
    /// Use premultiplied flash math for replacement, subtraction and channel writes.
    /// Alpha and additive blends select their input format through blend.
    premultiplied_input: bool = false,
    filter: ?Filter = null,
    shear: [2]f32 = .{ 0, 0 },
    rotation: f32 = 0,
    scale: [2]f32 = .{ 1, 1 },
    /// The point `rotation` and `scale` turn and stretch the sprite about, as a fraction of `dst`: `.{ 0, 0 }` is its
    /// top left corner, `.{ 0.5, 0.5 }` its centre (the default) and `.{ 0.5, 1 }` the middle of its bottom edge. Values
    /// outside 0 to 1 pivot about a point beside the sprite. That point stays fixed on screen while the sprite turns and
    /// stretches around it. `shear` is not affected.
    pivot: [2]f32 = .{ 0.5, 0.5 },
    /// Repeats `src` across `dst` and scrolls it (docs/host.md, "Tiled sprites"). `src` must be a whole texture, because
    /// the texture's own wrap does the repeating; a region of an atlas fails the frame with `error.InvalidSpriteTile`, as
    /// does a material. A tiled sprite draws `sharp` as `point`.
    tile: Tile = .{},
    /// Round the scaled min corner in target pixels, with ties toward positive infinity.
    /// With rotation or shear, round the destination origin before transforming instead.
    snap: bool = false,
    /// Non-default material (`gpu.Material`); read while the frame is prepared, so it may be a local. Needs a blend
    /// of the alpha family (`straight_alpha`, `premultiplied_alpha`, `additive`, `additive_premultiplied`). The quad
    /// grows by `material.pad` texels and `flash.a` is the per-sprite amount (see docs/host.md, "Sprite materials").
    material: ?*const materials.Material = null,
};

pub const World = union(enum) {
    sprite: Sprite,
    solid: struct { dst: Rect, tint: draw.Color, blend: Blend = .straight_alpha },
    /// A 2D shape (`gpu.Shape`); needs `Drawer.enableShapes`.
    shape: shape2d.Shape,
};

pub const GlyphStyle = extern struct {
    /// Atlas layer or sprite blend/input format in the low 16 bits, paint slot in the high 16 bits.
    layer_and_slot: u32 = 0,
    mode: [3]f32 = @splat(0),
    outline: [4]f32 = @splat(0),
    shadow: [4]f32 = @splat(0),
    offset_and_bold: [3]f32 = @splat(0),
};

pub const Vertex = extern struct {
    xy: [2]f32,
    uv: [2]f32,
    tint: draw.Color,
    glyph: GlyphStyle,
};

/// How a draw run samples its texture, the sprite and glyph filters with and without mips.
pub const Sample = enum {
    sprite_point,
    sprite_linear,
    glyph_point,
    glyph_linear,
    sprite_mip_point,
    sprite_mip_linear,
    sprite_sharp,
    sprite_mip_sharp,

    /// Whether this is one of the `Filter.sharp` samples.
    pub fn isSharp(sample: Sample) bool {
        return sample == .sprite_sharp or sample == .sprite_mip_sharp;
    }

    /// What a sharp sample draws where the sharp pipelines do not reach: the same texture and mips, nearest texel.
    pub fn unsharp(sample: Sample) Sample {
        return switch (sample) {
            .sprite_sharp => .sprite_point,
            .sprite_mip_sharp => .sprite_mip_point,
            else => sample,
        };
    }
};

fn snapPixel(value: f32) f32 {
    return @floor(value + 0.5);
}

/// The two edges of a span scaled about the point `pivot` (a fraction of the span) and rounded to whole pixels at the min edge.
fn snapScaledEdges(origin: f32, size: f32, scale: f32, pivot: f32) [2]f32 {
    const scaled_size = size * scale;
    const extent = @abs(scaled_size);
    const at = if (scaled_size < 0) size * pivot - extent * (1 - pivot) else (size - extent) * pivot;
    const min = snapPixel(origin + at);
    return if (scaled_size < 0) .{ min + extent, min } else .{ min, min + extent };
}

pub const SpritePipeline = enum {
    alpha,
    replace,
    reverse_subtract,
    red_only,
    green_only,
    blue_only,

    fn forBlend(blend: Blend) SpritePipeline {
        return switch (blend) {
            .straight_alpha, .premultiplied_alpha, .additive, .additive_premultiplied => .alpha,
            .replace => .replace,
            .reverse_subtract => .reverse_subtract,
            .red_only => .red_only,
            .green_only => .green_only,
            .blue_only => .blue_only,
        };
    }
};

pub const Clip = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn full(w: u32, h: u32) Clip {
        return .{ .left = 0, .top = 0, .right = @intCast(w), .bottom = @intCast(h) };
    }

    fn edge(value: f32, low: i32, high: i32) i32 {
        if (std.math.isNan(value) or value <= @as(f32, @floatFromInt(low))) return low;
        if (value >= @as(f32, @floatFromInt(high))) return high;
        return @intFromFloat(value);
    }

    fn within(clip: Clip, rect: Rect) Clip {
        const x = edge(rect.x, clip.left, clip.right);
        const y = edge(rect.y, clip.top, clip.bottom);
        return .{
            .left = x,
            .top = y,
            .right = edge(rect.x + rect.w, x, clip.right),
            .bottom = edge(rect.y + rect.h, y, clip.bottom),
        };
    }
};

pub const MovingClip = struct {
    rect: Rect,
    slot: u16,
    parent: u32,
    fixed: Clip,
    resolved: Clip = undefined,
};

pub const Run = struct {
    texture: *sdl.SDL_GPUTexture,
    owner: ?*sdl.SDL_GPUDevice,
    array: bool,
    sample: Sample,
    sprite_pipeline: SpritePipeline,
    straight_only: bool,
    /// Samples with the repeating samplers (`Sprite.tile`).
    wrap: bool = false,
    clip: Clip,
    moving_clip: u32,
    paint_slot: u16,
    /// Index into the drawer's per-frame material table; 0 is the default material.
    material: u16 = 0,
    /// One-based indices into the drawer's per-frame soft-mask table, outermost first; zero is none. Any change is a
    /// run break, like a material.
    mask: draw.MaskRefs = draw.no_masks,
    bounds: [4]f32 = .{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
    first: u32,
    base_vertex: i32,
    count: u32 = 0,
    /// A sprite-layer draw with no vertices: `first` indexes the drawer's sprite draws.
    instanced: bool = false,
    /// An external layer, also vertex-less: `first` indexes the drawer's external draws. Always `instanced` too.
    external: bool = false,
    /// A particle-layer draw, vertex-less: `first` indexes the drawer's particle draws. Always `instanced` too.
    particles: bool = false,
    /// The post composite, vertex-less: `first` indexes the drawer's post draws. Always `instanced` too.
    post: bool = false,
    /// Point lights (quads of the light pass whose fragment shader draws the falloff; no texture is bound).
    light: bool = false,
    /// 2D shapes (`shape2d`): quads whose fragment shader draws a distance field; no texture is bound.
    shape: bool = false,
    /// The multiply of the light target onto the world, vertex-less, at the end of the world pass. Always `instanced` too.
    light_apply: bool = false,
};

pub const Batch = struct {
    vertices: []Vertex,
    runs: []Run,
    used: usize = 0,
    run_count: usize = 0,
    first_run: usize = 0,
    chunk_vertices: usize,
    clips: [257]Clip = undefined,
    moving_stack: [257]u32 = undefined,
    moving_clips: std.ArrayList(MovingClip) = .empty,
    a: std.mem.Allocator,
    depth: usize = 0,
    paint_slot: u16 = 0,
    /// The material the next `quad` or `instancedRun` uses (an index into the drawer's table) and the texels it
    /// needs around each sprite. The drawer sets them around one draw and restores zero.
    material: u16 = 0,
    material_pad: u8 = 0,
    /// The region a material sees for the next `quad` or `piece` (bounds in texels, `x0, y0, x1, y1`), in place of the
    /// sprite's source: the whole node's rectangle in the texels of one cell of it (a nine-slice cell, a glyph), so a
    /// material reads one surface across the node. Null is the source. The drawer sets it around one command.
    region: ?[4]f32 = null,
    /// The soft masks of the next `quad` runs (`Run.mask`); the drawer sets them around one UI command and restores zero.
    mask: draw.MaskRefs = draw.no_masks,
    /// The next `quad` run is a point light (`pointLight` sets and restores it).
    light: bool = false,
    /// The next `quad` run is a 2D shape (`shapeQuad` sets and restores it).
    shape: bool = false,

    pub fn init(a: std.mem.Allocator, max_quads: u32) !Batch {
        const vertices = try a.alloc(Vertex, @as(usize, max_quads) * 4);
        errdefer a.free(vertices);
        return .{ .vertices = vertices, .runs = try a.alloc(Run, max_quads), .chunk_vertices = @as(usize, max_quads) * 4, .a = a };
    }

    pub fn deinit(batch: Batch, a: std.mem.Allocator) void {
        a.free(batch.vertices);
        a.free(batch.runs);
        batch.a.free(batch.moving_clips.allocatedSlice());
    }

    pub fn reset(batch: *Batch, retained_clips: usize) void {
        batch.used = 0;
        batch.run_count = 0;
        batch.moving_clips.items.len = retained_clips;
    }

    pub fn beginPass(batch: *Batch, w: u32, h: u32) void {
        batch.first_run = batch.run_count;
        batch.depth = 0;
        batch.clips[0] = .full(w, h);
        batch.moving_stack[0] = 0;
    }

    pub fn push(batch: *Batch, rect: Rect) !void {
        try batch.pushPaint(rect, 0);
    }

    pub fn pushPaint(batch: *Batch, rect: Rect, slot: u16) !void {
        if (batch.depth + 1 == batch.clips.len) return error.BadScissor;
        const parent = batch.moving_stack[batch.depth];
        const fixed = batch.clips[batch.depth];
        const next = batch.depth + 1;
        if (slot != 0 or parent != 0) {
            try batch.moving_clips.append(batch.a, .{ .rect = rect, .slot = slot, .parent = parent, .fixed = fixed });
            batch.moving_stack[next] = @intCast(batch.moving_clips.items.len);
            batch.clips[next] = fixed;
        } else {
            batch.moving_stack[next] = 0;
            batch.clips[next] = fixed.within(rect);
        }
        batch.depth = next;
    }

    pub fn resolveClips(batch: *Batch, entries: []const draw.PaintEntry) void {
        for (batch.moving_clips.items) |*clip| {
            const parent = if (clip.parent == 0) clip.fixed else batch.moving_clips.items[clip.parent - 1].resolved;
            var rect = clip.rect;
            if (clip.slot != 0) {
                const entry = entries[clip.slot];
                rect.x += entry.x[2];
                rect.y += entry.y[2];
            }
            clip.resolved = parent.within(rect);
        }
    }

    pub fn pop(batch: *Batch) !void {
        if (batch.depth == 0) return error.BadScissor;
        batch.depth -= 1;
    }

    /// What a sprite quad and a fill piece share besides the vertex style: the sample the drawer can really use, the
    /// pipeline, whether the blend is straight, and the clip.
    const Begin = struct { sample: Sample, pipeline: SpritePipeline, straight: bool, clip: Clip };

    /// Null when the clip is empty, so nothing is drawn. `tiled` sprites and runs under a material, a soft mask or a blend
    /// the sharp shaders do not cover draw `sharp` as `point`. `style` is the caller's, filled in place.
    inline fn begin(batch: *Batch, s: *const Sprite, requested: Sample, tiled: bool, style: *GlyphStyle) ?Begin {
        const pipeline = SpritePipeline.forBlend(s.blend);
        const sample = if (tiled or batch.material != 0 or pipeline != .alpha or !std.meta.eql(batch.mask, draw.no_masks)) requested.unsharp() else requested;
        std.debug.assert(!s.premultiplied_input or pipeline != .alpha);
        const clip = batch.clips[batch.depth];
        if (clip.left == clip.right or clip.top == clip.bottom) return null;
        std.debug.assert(batch.used < batch.vertices.len);
        var straight = false;
        switch (sample) {
            .sprite_point, .sprite_linear, .sprite_mip_point, .sprite_mip_linear, .sprite_sharp, .sprite_mip_sharp => {
                straight = s.blend == .straight_alpha;
                // Sprite shaders use the atlas-layer field for blend conversion or premultiplied input (4).
                style.layer_and_slot = switch (s.blend) {
                    .straight_alpha => 1,
                    .additive => 2,
                    .additive_premultiplied => 3,
                    .premultiplied_alpha => 0,
                    else => if (s.premultiplied_input) 4 else 0,
                };
                // Sprites reuse the glyph weight cutoff for the layer and outline for flash.
                style.mode[2] = @floatFromInt(s.layer);
                style.outline = if (s.flash.a == 0) @splat(0) else .{
                    @as(f32, @floatFromInt(s.flash.r)) / 255,
                    @as(f32, @floatFromInt(s.flash.g)) / 255,
                    @as(f32, @floatFromInt(s.flash.b)) / 255,
                    @as(f32, @floatFromInt(s.flash.a)) / 255,
                };
                // A material or sharp shader clamps to the sprite's region (bounds in texels, in the shadow slot, which
                // only glyphs read).
                if (batch.material != 0 and batch.region != null)
                    style.shadow = batch.region.?
                else if (batch.material != 0 or sample.isSharp())
                    style.shadow = .{ @min(s.src.x, s.src.x + s.src.w), @min(s.src.y, s.src.y + s.src.h), @max(s.src.x, s.src.x + s.src.w), @max(s.src.y, s.src.y + s.src.h) };
            },
            // A glyph with a material carries the text node's region in the same slot (`Drawer.uiMaterialGlyph`).
            .glyph_point, .glyph_linear => if (batch.material != 0) {
                style.shadow = batch.region.?;
            },
        }
        style.layer_and_slot |= @as(u32, batch.paint_slot) << 16;
        return .{ .sample = sample, .pipeline = pipeline, .straight = straight, .clip = clip };
    }

    /// Adds one sprite or glyph quad. A material that needs room around the sprite grows the quad, and a tiled sprite uses the repeating samplers.
    pub fn quad(batch: *Batch, sprite: Sprite, requested: Sample, glyph: GlyphStyle, affine: ?draw.Affine) void {
        const tiled = sprite.tile.active();
        var style = glyph;
        const prep = batch.begin(&sprite, requested, tiled, &style) orelse return;
        const sample = prep.sample;
        const clip = prep.clip;
        var s = sprite;
        // A material may need room around the sprite: grow src and dst by the padding.
        if (batch.material != 0 and batch.material_pad != 0) {
            const pad: f32 = @floatFromInt(batch.material_pad);
            const old_dst = s.dst;
            grow(&s.src.x, &s.src.w, &s.dst.x, &s.dst.w, pad);
            grow(&s.src.y, &s.src.h, &s.dst.y, &s.dst.h, pad);
            // The pivot is a fraction of dst: keep it on the same point of the sprite as dst grows about its centre.
            if (s.dst.w != 0) s.pivot[0] = 0.5 + (s.pivot[0] - 0.5) * old_dst.w / s.dst.w;
            if (s.dst.h != 0) s.pivot[1] = 0.5 + (s.pivot[1] - 0.5) * old_dst.h / s.dst.h;
        }
        const pipeline = prep.pipeline;
        const straight = prep.straight;
        const run = batch.nextRun(s.texture, sample, pipeline, straight, tiled, clip, batch.moving_stack[batch.depth]);
        const iw = 1 / @as(f32, @floatFromInt(s.texture.width));
        const ih = 1 / @as(f32, @floatFromInt(s.texture.height));
        const snap_edges = s.snap and s.rotation == 0 and s.shear[0] == 0 and s.shear[1] == 0;
        const snap_origin = s.snap and !snap_edges;
        const left = if (snap_origin) snapPixel(s.dst.x) else s.dst.x;
        const top = if (snap_origin) snapPixel(s.dst.y) else s.dst.y;
        const x = if (snap_edges) snapScaledEdges(left, s.dst.w, s.scale[0], s.pivot[0]) else [2]f32{ left, left + s.dst.w };
        const y = if (snap_edges) snapScaledEdges(top, s.dst.h, s.scale[1], s.pivot[1]) else [2]f32{ top, top + s.dst.h };
        var u = [2]f32{ s.src.x * iw, (s.src.x + s.src.w) * iw };
        var v = [2]f32{ s.src.y * ih, (s.src.y + s.src.h) * ih };
        if (tiled) {
            // The whole texture, so uv 0 to 1 is one tile and the repeating sampler does the rest. Scrolling moves the
            // pattern the way the sign says, so the sampled position moves the other way.
            const du = s.src.w * iw;
            const dv = s.src.h * ih;
            // A mirrored axis (negative repeat) samples backwards, so its scroll flips to keep the pattern moving right and down.
            u[0] -= Tile.wrapped(s.tile.scroll[0]) * du * std.math.sign(s.tile.repeat[0]);
            u[1] = u[0] + du * s.tile.repeat[0];
            v[0] -= Tile.wrapped(s.tile.scroll[1]) * dv * std.math.sign(s.tile.repeat[1]);
            v[1] = v[0] + dv * s.tile.repeat[1];
        }
        const cx = left + s.dst.w * s.pivot[0];
        const cy = top + s.dst.h * s.pivot[1];
        const transformed = !snap_edges and (s.rotation != 0 or s.scale[0] != 1 or s.scale[1] != 1);
        const sin = if (transformed) @sin(s.rotation) else 0;
        const cos = if (transformed) @cos(s.rotation) else 1;
        for (0..2) |iy| for (0..2) |ix| {
            var pos = [2]f32{ x[ix], y[iy] };
            if (transformed) {
                const dx = (pos[0] - cx) * s.scale[0];
                const dy = (pos[1] - cy) * s.scale[1];
                pos = .{ cx + dx * cos - dy * sin, cy + dx * sin + dy * cos };
            }
            pos[0] += s.shear[iy];
            if (affine) |m| pos = m.point(pos[0], pos[1]);
            if (run.paint_slot != 0) {
                run.bounds[0] = @min(run.bounds[0], pos[0]);
                run.bounds[1] = @min(run.bounds[1], pos[1]);
                run.bounds[2] = @max(run.bounds[2], pos[0]);
                run.bounds[3] = @max(run.bounds[3], pos[1]);
            }
            batch.vertices[batch.used] = .{ .xy = pos, .uv = .{ u[ix], v[iy] }, .tint = s.tint, .glyph = style };
            batch.used += 1;
        };
        run.count += 6;
    }

    /// One quad of a filled UI sprite (`ui.fill`): its four corners and the texel of each, in Z order, so a clipped wedge
    /// is not a rectangle. `cell` is the whole unclipped cell: it names the texture, the tint and the source bounds a sharp
    /// sample stays inside. `wrap` samples with the repeating samplers, for a tile whose source runs past the texture.
    pub fn piece(batch: *Batch, cell: Sprite, requested: Sample, affine: ?draw.Affine, p: host.ui.fill.Piece, wrap: bool) void {
        var style: GlyphStyle = .{};
        const prep = batch.begin(&cell, requested, wrap, &style) orelse return;
        const run = batch.nextRun(cell.texture, prep.sample, prep.pipeline, prep.straight, wrap, prep.clip, batch.moving_stack[batch.depth]);
        const iw = 1 / @as(f32, @floatFromInt(cell.texture.width));
        const ih = 1 / @as(f32, @floatFromInt(cell.texture.height));
        for (p.pos, p.src) |xy, texel| {
            const pos = if (affine) |m| m.point(xy[0], xy[1]) else xy;
            if (run.paint_slot != 0) {
                run.bounds[0] = @min(run.bounds[0], pos[0]);
                run.bounds[1] = @min(run.bounds[1], pos[1]);
                run.bounds[2] = @max(run.bounds[2], pos[0]);
                run.bounds[3] = @max(run.bounds[3], pos[1]);
            }
            batch.vertices[batch.used] = .{ .xy = pos, .uv = .{ texel[0] * iw, texel[1] * ih }, .tint = cell.tint, .glyph = style };
            batch.used += 1;
        }
        run.count += 6;
    }

    /// Moves both edges of the source span out by `pad` texels and the destination span by the same distance in its own
    /// scale, keeping the mapping (a negative source width flips it).
    fn grow(sx: *f32, sw: *f32, dx: *f32, dw: *f32, pad: f32) void {
        if (sw.* == 0) return;
        const ratio = dw.* / sw.*;
        const sign: f32 = if (sw.* < 0) -1 else 1;
        sx.* -= sign * pad;
        sw.* += sign * 2 * pad;
        dx.* -= sign * pad * ratio;
        dw.* += sign * 2 * pad * ratio;
    }

    /// Add a vertex-less run for a sprite layer. The caller has checked that the clip is not empty.
    pub fn instancedRun(batch: *Batch, texture: Texture, sample: Sample, straight: bool, draw_index: u32) void {
        std.debug.assert(batch.run_count < batch.runs.len);
        batch.runs[batch.run_count] = .{
            .texture = texture.handle,
            .owner = texture.owner,
            .array = true,
            .sample = if (batch.material != 0) sample.unsharp() else sample,
            .sprite_pipeline = .alpha,
            .straight_only = straight,
            .clip = batch.clips[batch.depth],
            .moving_clip = batch.moving_stack[batch.depth],
            .paint_slot = 0,
            .material = batch.material,
            .mask = batch.mask,
            .first = draw_index,
            .base_vertex = 0,
            .instanced = true,
        };
        batch.run_count += 1;
    }

    /// Add a vertex-less run for a particle layer. The caller has checked that the clip is not empty. Particles have no
    /// sharp shader, so a sharp sample draws nearest.
    pub fn particleRun(batch: *Batch, texture: Texture, sample: Sample, straight: bool, draw_index: u32) void {
        batch.instancedRun(texture, sample.unsharp(), straight, draw_index);
        batch.runs[batch.run_count - 1].particles = true;
    }

    /// Add a vertex-less run that an external layer draws. `texture` is any texture of the device.
    pub fn externalRun(batch: *Batch, texture: Texture, draw_index: u32) void {
        batch.instancedRun(texture, .sprite_point, false, draw_index);
        batch.runs[batch.run_count - 1].external = true;
    }

    /// Add the vertex-less run that draws the post composite. `texture` is any texture of the device.
    pub fn postRun(batch: *Batch, texture: Texture, draw_index: u32) void {
        batch.instancedRun(texture, .sprite_point, false, draw_index);
        batch.runs[batch.run_count - 1].post = true;
    }

    /// Add the vertex-less run that multiplies the light target onto the world. `texture` is any texture of the device.
    pub fn lightApplyRun(batch: *Batch, texture: Texture) void {
        batch.instancedRun(texture, .sprite_point, false, 0);
        batch.runs[batch.run_count - 1].light_apply = true;
    }

    /// One point light as a quad of 2 x `half` pixels around `center`: uv runs 0 to 1 across it, the colour is the tint and
    /// the glyph mode slots carry the intensity and the falloff exponent (light-point.frag). Lights in a row share one run.
    pub fn pointLight(batch: *Batch, solid: Texture, center: [2]f32, half: f32, tint: draw.Color, intensity: f32, falloff: f32) void {
        const clip = batch.clips[batch.depth];
        if (clip.left == clip.right or clip.top == clip.bottom) return;
        std.debug.assert(batch.used < batch.vertices.len);
        batch.light = true;
        defer batch.light = false;
        const run = batch.nextRun(solid, .sprite_linear, .alpha, false, false, clip, 0);
        const style: GlyphStyle = .{ .mode = .{ intensity, falloff, 0 } };
        for (0..2) |iy| for (0..2) |ix| {
            const x: f32 = @floatFromInt(ix);
            const y: f32 = @floatFromInt(iy);
            batch.vertices[batch.used] = .{
                .xy = .{ center[0] + (x * 2 - 1) * half, center[1] + (y * 2 - 1) * half },
                .uv = .{ x, y },
                .tint = tint,
                .glyph = style,
            };
            batch.used += 1;
        };
        run.count += 6;
    }

    /// One 2D shape as a quad (shape2d.zig, shapes/shape.frag): no texture is bound, `solid` is only a handle the run carries.
    /// Shapes in a row share one run. A shape with nothing to draw adds nothing.
    pub fn shapeQuad(batch: *Batch, solid: Texture, s: shape2d.Shape) void {
        const clip = batch.clips[batch.depth];
        if (clip.left == clip.right or clip.top == clip.bottom) return;
        const q = s.quad() orelse return;
        std.debug.assert(batch.used < batch.vertices.len);
        batch.shape = true;
        defer batch.shape = false;
        const run = batch.nextRun(solid, .sprite_linear, .alpha, false, false, clip, batch.moving_stack[batch.depth]);
        const style: GlyphStyle = .{
            .layer_and_slot = q.flags,
            .mode = q.mode,
            .outline = q.outline,
            .shadow = q.shadow,
            .offset_and_bold = q.extra,
        };
        for (0..4) |i| {
            batch.vertices[batch.used] = .{ .xy = q.xy[i], .uv = q.uv[i], .tint = s.color, .glyph = style };
            batch.used += 1;
        }
        run.count += 6;
    }

    fn nextRun(batch: *Batch, texture: Texture, sample: Sample, sprite_pipeline: SpritePipeline, straight: bool, wrap: bool, clip: Clip, moving_clip: u32) *Run {
        const local = batch.used % batch.chunk_vertices;
        const array = texture.layers != 0;
        if (local != 0 and batch.run_count != batch.first_run) {
            const last = &batch.runs[batch.run_count - 1];
            if (!last.instanced and last.texture == texture.handle and last.owner == texture.owner and last.sample == sample and last.sprite_pipeline == sprite_pipeline and last.wrap == wrap and last.material == batch.material and std.meta.eql(last.mask, batch.mask) and last.light == batch.light and last.shape == batch.shape and last.moving_clip == moving_clip and std.meta.eql(last.clip, clip)) {
                // A mixed run keeps its draw boundary and uses shader premultiplication.
                if (last.paint_slot != batch.paint_slot) last.paint_slot = 0;
                last.straight_only = last.straight_only and straight;
                return last;
            }
        }
        const run = &batch.runs[batch.run_count];
        batch.run_count += 1;
        run.* = .{ .texture = texture.handle, .owner = texture.owner, .array = array, .sample = sample, .sprite_pipeline = sprite_pipeline, .straight_only = straight, .wrap = wrap, .clip = clip, .moving_clip = moving_clip, .paint_slot = batch.paint_slot, .material = batch.material, .mask = batch.mask, .light = batch.light, .shape = batch.shape, .first = @intCast(local / 4 * 6), .base_vertex = @intCast(batch.used - local) };
        return run;
    }

    /// Draws a nine-slice, cut to `q.fill` when it has one. Under a material every cell sees the whole nine-slice as its
    /// region (`nodeRegion`), and the padding grows only the outer edges, so the cells still meet.
    pub fn nineSlice(batch: *Batch, q: draw.NineSlice, texture: Texture, sample: Sample) void {
        const sx, const sy = q.sourceEdges();
        const dx, const dy = q.destinationEdges();
        const pad: f32 = @floatFromInt(batch.material_pad);
        batch.material_pad = 0;
        defer {
            batch.material_pad = @intFromFloat(pad);
            batch.region = null;
        }
        // The outer edges are those of the first and last columns and rows that draw (a border of zero leaves one empty).
        const cols = outerCells(sx, dx);
        const rows = outerCells(sy, dy);
        for (0..3) |y| for (0..3) |x| {
            var src: Rect = .{ .x = sx[x], .y = sy[y], .w = sx[x + 1] - sx[x], .h = sy[y + 1] - sy[y] };
            var dst: Rect = .{ .x = dx[x], .y = dy[y], .w = dx[x + 1] - dx[x], .h = dy[y + 1] - dy[y] };
            // A mirrored axis has negative source extents; an empty cell has none.
            if (src.w == 0 or src.h == 0 or dst.w <= 0 or dst.h <= 0) continue;
            if (batch.material != 0) {
                batch.region = nodeRegion(src, dst, q.dst);
                // A fill's pieces take no padding, as a filled sprite's do.
                if (pad != 0 and q.fill == null) {
                    growSides(&src.x, &src.w, &dst.x, &dst.w, pad, x == cols[0], x == cols[1]);
                    growSides(&src.y, &src.h, &dst.y, &dst.h, pad, y == rows[0], y == rows[1]);
                }
            }
            const cell: Sprite = .{ .src = src, .dst = dst, .texture = texture, .tint = q.tint };
            if (q.fill) |f| batch.filled(cell, sample, q.affine, f, q.dst, false) else batch.quad(cell, sample, .{}, q.affine);
        };
    }

    /// The texel bounds `x0, y0, x1, y1` that rectangle `node` covers under the map that takes `dst` to `src`: what a
    /// material sees as the region of one cell of a nine-slice or one glyph of a text, so `(materialTexel() - region.xy) /
    /// (region.zw - region.xy)` runs 0 to 1 across the whole node in every cell. For a plain sprite (`dst` is `node`) it is
    /// the source rectangle.
    pub fn nodeRegion(src: Rect, dst: Rect, node: Rect) [4]f32 {
        const kx = src.w / dst.w;
        const ky = src.h / dst.h;
        const x0 = src.x + (node.x - dst.x) * kx;
        const x1 = src.x + (node.x + node.w - dst.x) * kx;
        const y0 = src.y + (node.y - dst.y) * ky;
        const y1 = src.y + (node.y + node.h - dst.y) * ky;
        return .{ @min(x0, x1), @min(y0, y1), @max(x0, x1), @max(y0, y1) };
    }

    /// The first and last of a nine-slice's three columns (or rows) that have extent in both the source and the destination.
    fn outerCells(src: [4]f32, dst: [4]f32) [2]usize {
        var first: usize = 3;
        var last: usize = 0;
        for (0..3) |i| if (src[i + 1] != src[i] and dst[i + 1] > dst[i]) {
            first = @min(first, i);
            last = i;
        };
        return .{ first, last };
    }

    /// `grow` on the near side, the far side or both, by `pad` texels and the same distance in the destination's scale.
    fn growSides(sx: *f32, sw: *f32, dx: *f32, dw: *f32, pad: f32, near: bool, far: bool) void {
        if (sw.* == 0) return;
        const ratio = dw.* / sw.*;
        const sign: f32 = if (sw.* < 0) -1 else 1;
        if (near) {
            sx.* -= sign * pad;
            sw.* += sign * pad;
            dx.* -= sign * pad * ratio;
            dw.* += sign * pad * ratio;
        }
        if (far) {
            sw.* += sign * pad;
            dw.* += sign * pad * ratio;
        }
    }

    /// A sprite or one cell of a nine-slice cut to `fill`, as `ui.fill.piecesPerCell` pieces. `node` is the whole sprite or
    /// nine-slice rectangle the fill sweeps around.
    pub fn filled(batch: *Batch, cell: Sprite, sample: Sample, affine: ?draw.Affine, fill: draw.Fill, node: Rect, wrap: bool) void {
        var pieces: [host.ui.fill.max_pieces]host.ui.fill.Piece = undefined;
        const out = pieces[0..host.ui.fill.piecesPerCell(fill)];
        host.ui.fill.cell(fill, node, cell.dst, cell.src, out);
        for (out) |p| batch.piece(cell, sample, affine, p, wrap);
    }
};

test "adjacent runs merge and nested clips restore their parent" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var batch = try Batch.init(counter.allocator(), 8);
    defer batch.deinit(counter.allocator());
    const start = counter.allocated_bytes;
    const texture: Texture = .{ .handle = @ptrFromInt(1), .width = 16, .height = 16 };
    const q: Sprite = .{
        .texture = texture,
        .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .dst = .{ .x = 1, .y = 2, .w = 16, .h = 16 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    for (0..10) |_| {
        batch.reset(0);
        batch.beginPass(100, 100);
        batch.quad(q, .sprite_point, .{}, null);
        batch.quad(q, .sprite_point, .{}, null);
        try batch.push(.{ .x = 4.9, .y = 8, .w = 12, .h = 7 });
        try batch.push(.{ .x = 8, .y = 1, .w = 50, .h = 50 });
        batch.quad(q, .sprite_point, .{}, null);
        try batch.pop();
        batch.quad(q, .sprite_point, .{}, null);
        try batch.pop();
        batch.quad(q, .sprite_point, .{}, null);
        try std.testing.expectEqual(4, batch.run_count);
        try std.testing.expectEqual(12, batch.runs[0].count);
        try std.testing.expectEqual(Clip{ .left = 8, .top = 8, .right = 16, .bottom = 15 }, batch.runs[1].clip);
        try std.testing.expectEqual(Clip.full(100, 100), batch.runs[3].clip);
        try std.testing.expectError(error.BadScissor, batch.pop());
    }
    try std.testing.expectEqual(start, counter.allocated_bytes);
}

test "affine nine-slice transforms every corner without rounding the slice edges" {
    var batch = try Batch.init(std.testing.allocator, 9);
    defer batch.deinit(std.testing.allocator);
    batch.beginPass(100, 100);
    const texture: Texture = .{ .handle = @ptrFromInt(1), .width = 12, .height = 12 };
    const tint: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    batch.nineSlice(.{
        .texture = 0,
        .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
        .dst = .{ .x = 10.25, .y = 20.5, .w = 15, .h = 12 },
        .border = 4,
        .dst_border = 3,
        .tint = tint,
        // Counterclockwise turn composed with a nonuniform parent scale.
        .affine = .{ .xx = 0, .xy = 2, .yx = -0.5, .yy = 0, .dx = 2, .dy = 30 },
    }, texture, .sprite_point);
    try std.testing.expectEqual(@as(usize, 36), batch.used);
    const xs = [4]f32{ 10.25, 16.25, 19.25, 25.25 };
    const ys = [4]f32{ 20.5, 22, 31, 32.5 };
    var vertex: usize = 0;
    for (0..3) |y| for (0..3) |x| {
        for (0..2) |iy| for (0..2) |ix| {
            const actual = batch.vertices[vertex].xy;
            try std.testing.expectApproxEqAbs(2 + 2 * ys[y + iy], actual[0], 0.0001);
            try std.testing.expectApproxEqAbs(30 - 0.5 * xs[x + ix], actual[1], 0.0001);
            vertex += 1;
        };
    };
}

test "sharp samples carry the source bounds and fall back to nearest where no sharp shader reaches" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    const texture: Texture = .{ .handle = @ptrFromInt(1), .width = 64, .height = 32 };
    const q: Sprite = .{
        .texture = texture,
        .src = .{ .x = 20, .y = 4, .w = -8, .h = 10 },
        .dst = .{ .x = 1, .y = 2, .w = 16, .h = 16 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    batch.beginPass(100, 100);
    batch.quad(q, .sprite_sharp, .{}, null);
    try std.testing.expectEqual(Sample.sprite_sharp, batch.runs[0].sample);
    // The bounds are the source rectangle in texels whichever way it is flipped.
    try std.testing.expectEqual([4]f32{ 12, 4, 20, 14 }, batch.vertices[0].glyph.shadow);

    batch.quad(q, .sprite_mip_sharp, .{}, null);
    try std.testing.expectEqual(Sample.sprite_mip_sharp, batch.runs[1].sample);

    var replace = q;
    replace.blend = .replace;
    batch.quad(replace, .sprite_sharp, .{}, null);
    try std.testing.expectEqual(Sample.sprite_point, batch.runs[2].sample);
    replace.blend = .red_only;
    batch.quad(replace, .sprite_mip_sharp, .{}, null);
    try std.testing.expectEqual(Sample.sprite_mip_point, batch.runs[3].sample);

    batch.material = 1;
    batch.quad(q, .sprite_sharp, .{}, null);
    batch.material = 0;
    try std.testing.expectEqual(Sample.sprite_point, batch.runs[4].sample);

    batch.mask = draw.no_masks;
    batch.mask[0] = 1;
    batch.quad(q, .sprite_sharp, .{}, null);
    batch.mask = draw.no_masks;
    try std.testing.expectEqual(Sample.sprite_point, batch.runs[5].sample);

    // The non-sharp samples are untouched, and a layer run keeps sharp unless it has a material or is a particle layer.
    batch.quad(q, .sprite_linear, .{}, null);
    try std.testing.expectEqual(Sample.sprite_linear, batch.runs[6].sample);
    batch.instancedRun(texture, .sprite_sharp, false, 0);
    try std.testing.expectEqual(Sample.sprite_sharp, batch.runs[7].sample);
    batch.material = 1;
    batch.instancedRun(texture, .sprite_sharp, false, 1);
    batch.material = 0;
    try std.testing.expectEqual(Sample.sprite_point, batch.runs[8].sample);
    batch.particleRun(texture, .sprite_mip_sharp, false, 0);
    try std.testing.expectEqual(Sample.sprite_mip_point, batch.runs[9].sample);

    // The padding of an earlier material does not grow a later sharp sprite.
    const before = batch.used;
    batch.material = 1;
    batch.material_pad = 3;
    batch.quad(q, .sprite_point, .{}, null);
    batch.material = 0;
    batch.quad(q, .sprite_sharp, .{}, null);
    try std.testing.expectEqual(@as(f32, 20.0 / 64.0), batch.vertices[before + 4].uv[0]);
    try std.testing.expectEqual(@as(f32, 12.0 / 64.0), batch.vertices[before + 5].uv[0]);
    try std.testing.expectEqual([4]f32{ 12, 4, 20, 14 }, batch.vertices[before + 4].glyph.shadow);
}

test "a pivot moves the point a sprite turns and scales about, and the centre pivot is today's quad" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    const base: Sprite = .{
        .texture = .{ .handle = @ptrFromInt(1), .width = 16, .height = 16 },
        .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .dst = .{ .x = 10, .y = 20, .w = 8, .h = 4 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    batch.beginPass(100, 100);
    // Vertices run top left, top right, bottom left, bottom right.
    var turned = base;
    turned.rotation = std.math.pi / 2.0;
    turned.pivot = .{ 0, 0 };
    batch.quad(turned, .sprite_point, .{}, null);
    // A quarter turn about the top left corner: (x, y) -> (10 - (y - 20), 20 + (x - 10)).
    const want = [4][2]f32{ .{ 10, 20 }, .{ 10, 28 }, .{ 6, 20 }, .{ 6, 28 } };
    for (want, batch.vertices[0..4]) |w, v| {
        try std.testing.expectApproxEqAbs(w[0], v.xy[0], 1e-4);
        try std.testing.expectApproxEqAbs(w[1], v.xy[1], 1e-4);
    }

    // The pivot point itself never moves, whatever the scale or turn.
    var bottom = base;
    bottom.rotation = 0.7;
    bottom.scale = .{ 2, 3 };
    bottom.pivot = .{ 0.5, 1 };
    batch.quad(bottom, .sprite_point, .{}, null);
    const bl = batch.vertices[4 + 2].xy;
    const br = batch.vertices[4 + 3].xy;
    const mid = [2]f32{ (bl[0] + br[0]) / 2, (bl[1] + br[1]) / 2 };
    try std.testing.expectApproxEqAbs(@as(f32, 14), mid[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 24), mid[1], 1e-4);

    // The default pivot is the old centre, bit for bit, with and without snapping.
    for ([_]bool{ false, true }) |snap| {
        var a = base;
        a.rotation = 0.3;
        a.scale = .{ -1.5, 2 };
        a.snap = snap;
        var b = a;
        b.pivot = .{ 0.5, 0.5 };
        const first = batch.used;
        batch.quad(a, .sprite_point, .{}, null);
        batch.quad(b, .sprite_point, .{}, null);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(batch.vertices[first .. first + 4]), std.mem.sliceAsBytes(batch.vertices[first + 4 .. first + 8]));
    }

    // Snapped edges scale about the pivot: scale 2 about the bottom right corner grows the quad up and to the left.
    var snapped = base;
    snapped.scale = .{ 2, 2 };
    snapped.pivot = .{ 1, 1 };
    snapped.snap = true;
    const at = batch.used;
    batch.quad(snapped, .sprite_point, .{}, null);
    try std.testing.expectEqual([2]f32{ 2, 16 }, batch.vertices[at].xy);
    try std.testing.expectEqual([2]f32{ 18, 24 }, batch.vertices[at + 3].xy);
}

test "a tile stretches the uv over its repeats, scrolls by the fraction and keeps tiled runs apart" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    const base: Sprite = .{
        .texture = .{ .handle = @ptrFromInt(1), .width = 8, .height = 4 },
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 4 },
        .dst = .{ .x = 0, .y = 0, .w = 32, .h = 16 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    batch.beginPass(100, 100);
    batch.quad(base, .sprite_point, .{}, null);
    try std.testing.expect(!batch.runs[0].wrap);
    try std.testing.expectEqual([2]f32{ 0, 0 }, batch.vertices[0].uv);
    try std.testing.expectEqual([2]f32{ 1, 1 }, batch.vertices[3].uv);

    var tiled = base;
    tiled.tile = .{ .repeat = .{ 3, 2 }, .scroll = .{ 1.25, -0.5 } };
    batch.quad(tiled, .sprite_sharp, .{}, null);
    // A tile is its own run on the repeating sampler, and sharp falls back to nearest.
    try std.testing.expectEqual(@as(usize, 2), batch.run_count);
    try std.testing.expect(batch.runs[1].wrap);
    try std.testing.expectEqual(Sample.sprite_point, batch.runs[1].sample);
    // The pattern moves right and down with the scroll, so the left edge samples a quarter tile earlier: 1.25 wraps to 0.25
    // and -0.5 to 0.5.
    try std.testing.expectApproxEqAbs(@as(f32, -0.25), batch.vertices[4].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.75), batch.vertices[7].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), batch.vertices[4].uv[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), batch.vertices[7].uv[1], 1e-6);

    batch.quad(tiled, .sprite_point, .{}, null);
    try std.testing.expectEqual(@as(usize, 2), batch.run_count);
    try std.testing.expectEqual(@as(u32, 12), batch.runs[1].count);
}

test "a padded material keeps an off-centre pivot on the same point of the sprite" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    const base: Sprite = .{
        .texture = .{ .handle = @ptrFromInt(1), .width = 16, .height = 16 },
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = 10, .y = 20, .w = 8, .h = 8 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .rotation = std.math.pi / 2.0,
        .pivot = .{ 0, 1 },
    };
    batch.beginPass(100, 100);
    batch.material = 1;
    batch.material_pad = 4;
    defer batch.material = 0;
    // A quarter turn about the sprite's bottom left corner (10, 28) sends (x, y) to (38 - y, x + 18). The padded quad is the
    // sprite grown by 4 on each side, (6, 16) to (22, 32), so its corners land at (22, 24) and (6, 40).
    for ([_]bool{ false, true }) |snap| {
        var turned = base;
        turned.snap = snap;
        const at = batch.used;
        batch.quad(turned, .sprite_point, .{}, null);
        try std.testing.expectApproxEqAbs(@as(f32, 22), batch.vertices[at].xy[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 24), batch.vertices[at].xy[1], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 6), batch.vertices[at + 3].xy[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 40), batch.vertices[at + 3].xy[1], 1e-4);
    }
    // Unrotated, snapped and scaled about the corner, the pad grows the quad about the same pivot: scale 2 about (10, 28)
    // puts the grown quad's edges at 10 + (6 - 10) * 2 = 2 and 10 + (22 - 10) * 2 = 34 across.
    var scaled = base;
    scaled.rotation = 0;
    scaled.scale = .{ 2, 2 };
    scaled.snap = true;
    const at = batch.used;
    batch.quad(scaled, .sprite_point, .{}, null);
    try std.testing.expectEqual([2]f32{ 2, 28 + (16 - 28) * 2 }, batch.vertices[at].xy);
    try std.testing.expectEqual([2]f32{ 34, 28 + (32 - 28) * 2 }, batch.vertices[at + 3].xy);
}

test "a mirrored tile scrolls the same way as an unmirrored one" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    const base: Sprite = .{
        .texture = .{ .handle = @ptrFromInt(1), .width = 8, .height = 4 },
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 4 },
        .dst = .{ .x = 0, .y = 0, .w = 32, .h = 16 },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .tile = .{ .repeat = .{ 4, 1 }, .scroll = .{ 0.25, 0 } },
    };
    batch.beginPass(100, 100);
    batch.quad(base, .sprite_point, .{}, null);
    var mirrored = base;
    mirrored.tile.repeat[0] = -4;
    batch.quad(mirrored, .sprite_point, .{}, null);
    // Both patterns move a quarter of a tile to the right: u = 4 * (x / 32 - 1 / 16) plain, and its mirror image.
    try std.testing.expectApproxEqAbs(@as(f32, -0.25), batch.vertices[0].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.75), batch.vertices[3].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), batch.vertices[4].uv[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -3.75), batch.vertices[7].uv[0], 1e-6);
}

test "a filled sprite at amount 1 writes the plain quad, and the other pieces have no area" {
    var batch = try Batch.init(std.testing.allocator, 8);
    defer batch.deinit(std.testing.allocator);
    batch.beginPass(100, 100);
    const texture: Texture = .{ .handle = @ptrFromInt(1), .width = 16, .height = 16 };
    const sprite: Sprite = .{ .texture = texture, .src = .{ .x = 2, .y = 3, .w = 8, .h = 8 }, .dst = .{ .x = 10.5, .y = 20, .w = 30, .h = 24 }, .tint = .{ .r = 9, .g = 8, .b = 7, .a = 255 } };
    batch.quad(sprite, .sprite_point, .{}, null);
    batch.filled(sprite, .sprite_point, null, .{ .amount = 1, .kind = .radial }, sprite.dst, false);
    try std.testing.expectEqual(5 * 4, batch.used);
    try std.testing.expectEqual(1, batch.run_count);
    for (0..4) |i| {
        try std.testing.expectEqual(batch.vertices[i].xy, batch.vertices[4 + i].xy);
        try std.testing.expectEqual(batch.vertices[i].uv, batch.vertices[4 + i].uv);
    }
    // The three pieces after it are points: every corner is the same position.
    for (2..5) |piece| for (1..4) |i| try std.testing.expectEqual(batch.vertices[piece * 4].xy, batch.vertices[piece * 4 + i].xy);
    // The same count at any amount, so a patch never changes the vertex count.
    batch.reset(0);
    batch.beginPass(100, 100);
    batch.filled(sprite, .sprite_point, null, .{ .amount = 0.3, .kind = .radial }, sprite.dst, false);
    try std.testing.expectEqual(4 * 4, batch.used);
    batch.filled(sprite, .sprite_point, null, .{ .amount = 0.3, .kind = .from_start }, sprite.dst, false);
    try std.testing.expectEqual(5 * 4, batch.used);
}

test "a nine-slice under a padded material grows only its outer edges, and every cell sees the whole node" {
    var batch = try Batch.init(std.testing.allocator, 16);
    defer batch.deinit(std.testing.allocator);
    batch.beginPass(100, 100);
    const texture: Texture = .{ .handle = @ptrFromInt(1), .width = 12, .height = 12 };
    // 12 x 12 texels with a 4-texel border drawn over 30 x 30 at (10, 10) with a 4-pixel border: the corners are 1:1.
    const q: draw.NineSlice = .{ .texture = 0, .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 }, .dst = .{ .x = 10, .y = 10, .w = 30, .h = 30 }, .border = 4, .dst_border = 4, .tint = .white, .material = 1 };
    batch.material = 1;
    batch.material_pad = 2;
    batch.nineSlice(q, texture, .sprite_point);
    try std.testing.expectEqual(@as(usize, 9 * 4), batch.used);
    try std.testing.expectEqual(@as(u8, 2), batch.material_pad);
    try std.testing.expectEqual(@as(?[4]f32, null), batch.region);
    var lo: [2]f32 = .{ 100, 100 };
    var hi: [2]f32 = .{ 0, 0 };
    for (batch.vertices[0..batch.used]) |v| for (0..2) |axis| {
        lo[axis] = @min(lo[axis], v.xy[axis]);
        hi[axis] = @max(hi[axis], v.xy[axis]);
    };
    try std.testing.expectEqual([2]f32{ 8, 8 }, lo);
    try std.testing.expectEqual([2]f32{ 42, 42 }, hi);
    // The centre cell (the fifth) keeps its place: 14 to 36 on both axes, and its texels 4 to 8.
    const centre = batch.vertices[4 * 4 ..][0..4];
    try std.testing.expectEqual([2]f32{ 14, 14 }, centre[0].xy);
    try std.testing.expectEqual([2]f32{ 36, 36 }, centre[3].xy);
    // The top left corner grows up and left only: 8 to 14.
    const corner = batch.vertices[0..4];
    try std.testing.expectEqual([2]f32{ 8, 8 }, corner[0].xy);
    try std.testing.expectEqual([2]f32{ 14, 14 }, corner[3].xy);
    // Each cell's region is the node mapped into its own texels: the corner's 1:1 gives the node's 30 pixels as 30 texels
    // from (0, 0); the centre's 4 texels over 22 pixels give 4 + (10 - 14) * 4 / 22 at its near edge.
    try std.testing.expectEqual([4]f32{ 0, 0, 30, 30 }, corner[0].glyph.shadow);
    try std.testing.expectApproxEqAbs(@as(f32, 4 - 4.0 * 4.0 / 22.0), centre[0].glyph.shadow[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 4 + 26.0 * 4.0 / 22.0), centre[0].glyph.shadow[2], 1e-4);

    // A border of zero leaves the outer columns and rows empty: the centre cell is then the outer one and grows.
    const start = batch.used;
    var bare = q;
    bare.border = 0;
    bare.dst_border = 0;
    batch.nineSlice(bare, texture, .sprite_point);
    try std.testing.expectEqual(@as(usize, 4), batch.used - start);
    try std.testing.expectEqual([2]f32{ 10 - 2.0 * 30.0 / 12.0, 10 - 2.0 * 30.0 / 12.0 }, batch.vertices[start].xy);
}
