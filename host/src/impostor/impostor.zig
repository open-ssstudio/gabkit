//! Impostor crowds (GKIT-107, docs/impostors.md): a horde of far-away enemies drawn as one upright, alpha-tested
//! quad each instead of a skinned or VAT mesh. The quad shows a cell of an atlas baked from the model at the game's camera pitch (8 or more
//! facings, a few frames of each clip; `zig build impostor-bake`), writes depth, is lit once per enemy in the vertex stage (the hemisphere
//! ambient, the sun and the scene's clustered point lights) and, optionally, shaped per pixel by the baked normal map. A soft blob on the
//! ground stands for the shadow.
//!
//! It is an environment effect (`gpu.hooks3d`): list `ImpostorEffect.effect(&settings)` in `Scene3d.effects` and leave the enemies out of
//! `Scene3d.vat_instances` to switch it on, the other way round to switch it off; nothing else changes. Both draw inside the scene's main
//! pass (`draw_in_pass_opaque`). The enemies travel as 32-byte records in the renderer's effect storage buffer (`PayloadWriter.storage`), which
//! the renderer uploads before the pass; one instanced draw shows the shadows and one the sprites.
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const hooks = gpu.hooks3d;
const layout = @import("gk_impostor_layout");


/// One enemy as the game states it.
pub const Impostor = struct {
    /// The feet, in the world.
    position: [3]f32,
    /// The yaw of the unit's forward axis: forward is (sin heading, 0, cos heading), as `Quat.fromAxisAngle(unit_y, heading)` turns +z.
    heading: f32,
    /// The clip's clock in seconds (looping clips wrap, one-shots hold their last frame), and the baked clip's index.
    time: f32,
    clip: u8,
    /// Relative to the size the atlas was baked at.
    scale: f32 = 1,
    /// Multiplies the albedo, 0 to 1: a status that lasts (frozen, poisoned).
    tint: [3]f32 = .{ 1, 1, 1 },
    /// The colour flash of a hit: the lit enemy is mixed toward `flash[0..3]` (linear colour) by `flash[3]`, 0 to 1. Zero amount is no flash.
    flash: [4]f32 = .{ 1, 1, 1, 0 },
};

/// The manifest types (docs/formats/impostor.md), shared with the baker and the generated module.
pub const Layout = layout.Layout;
pub const TextureKind = layout.TextureKind;
pub const Clip = layout.Clip;
pub const Texture = layout.Texture;
pub const max_clips = layout.max_clips;

/// One texture of the set as the game holds it: a PNG file as the baker wrote it, or raw RGBA8 of the layout's size.
pub const Image = struct {
    kind: TextureKind,
    data: []const u8,
    encoded: bool = true,
};

/// A baked set: its manifest and the textures the manifest lists. The colour, normal and emission textures are used; a kind this version does not draw (depth) may be passed and is ignored.
pub const Atlas = struct {
    layout: Layout,
    images: []const Image,
};

/// How tall a unit standing at `position` looks on the screen, in pixels, with the camera `camera` drawing into a target `viewport_height`
/// pixels tall (the world target's, `Drawer.worldPixels`, not the window). `height` is the unit's height in metres: `Layout.top` times its
/// scale. It is 0 when the unit is behind a perspective camera. A game compares it with `useCard` to pick the model or the card. It is meant for tilted
/// cameras, where the distance changes a unit's size; a top-down camera shows every unit at the same size, so it always gets cards.
pub fn screenHeight(camera: host.scene3d.Camera, viewport_height: f32, position: [3]f32, height: f32) f32 {
    const vp: host.scene3d.Viewport = .{ .width = viewport_height, .height = viewport_height };
    const feet = camera.project(host.scene3d.Vec3.init(position[0], position[1], position[2]), vp) orelse return 0;
    const head = camera.project(host.scene3d.Vec3.init(position[0], position[1] + height, position[2]), vp) orelse return 0;
    return @abs(feet.y - head.y);
}

/// When a unit changes between its model and its card (`useCard`).
pub const CardSwitch = struct {
    /// A unit shorter than this many pixels is drawn as a card.
    below_px: f32 = 48,
    /// Half the width of the dead zone round `below_px`: a model becomes a card below `below_px - margin_px`, and a card becomes a model
    /// again above `below_px + margin_px`, so a unit near the line does not flicker between the two.
    margin_px: f32 = 8,
};

/// Whether a unit `px` pixels tall (`screenHeight`) is a card. `was_card` is what the game chose for it last frame, and the game keeps it
/// (a bool on the unit): the answer only changes when `px` leaves the dead zone. A pure function.
pub fn useCard(px: f32, was_card: bool, settings: CardSwitch) bool {
    return if (was_card) px < settings.below_px + settings.margin_px else px < settings.below_px - settings.margin_px;
}

/// What one scene asks for. Give `ImpostorEffect.effect` a pointer to it and list the result in `Scene3d.effects`. The pointer must stay valid
/// until `Drawer.render` has returned.
pub const Impostors3d = struct {
    /// The enemies to draw this frame. The effect skips the ones outside the camera's view.
    instances: []const Impostor,
    /// Per pixel normal-map lighting (a second texture fetch and the lighting maths in the fragment) instead of one flat light per enemy.
    normal_map: bool = true,
    /// Scales the tint of the flat lighting, which lights a camera-facing card and so reads brighter than the shaded model; 0.65 matches the demo's day scene.
    flat_gain: f32 = 0.65,
    /// Blends the two facings an enemy lies between, by how near it is to each, instead of snapping to the nearest one: a turning enemy
    /// no longer jumps from cell to cell. It reads the colour and normal textures twice, so it costs a little more per card pixel. A fast
    /// turn shows a faint double image. Needs a set baked with enough directions (8 or more) to look right.
    blend_directions: bool = false,
    /// Draws the soft blob on the ground under each enemy.
    shadow: bool = true,
    /// How dark the blob is at its centre, 0 to 1.
    shadow_strength: f32 = 0.5,
    /// The blob's radius in metres, at scale 1.
    shadow_radius: f32 = 0.5,
    /// Pushes the quad toward the camera, so the feet clear the ground (metres; an orthographic camera shows no difference).
    depth_bias: f32 = 0.3,
};

/// What the effect did in the frame `ImpostorEffect.stats` is asked about.
pub const Stats = struct {
    /// Scenes that listed the effect.
    scenes: u32 = 0,
    /// Enemies the game gave, before the view test.
    submitted: u32 = 0,
    /// Enemies that were inside the view and went to the GPU.
    drawn: u32 = 0,
    /// Instanced draws recorded: one for the sprites and one for the shadows of each scene.
    draws: u32 = 0,
    /// Bytes of enemy records sent to the GPU.
    bytes: u32 = 0,
};

const Frame = extern struct {
    view_proj: [16]f32,
    back: [4]f32,
    eye: [4]f32,
    sun_dir: [4]f32,
    sun_color: [4]f32,
    sky: [4]f32,
    ground: [4]f32,
    quad: [4]f32,
    sprite: [4]f32,
    look: [4]f32,
    blob: [4]f32,
    box: [4]f32,
    lit_info: [4]u32,
    grid: [4]f32,
    depth_map: [4]f32,
    view_z: [4]f32,
    screen: [4]f32,
    clips: [max_clips][4]f32,
    cfog: hooks.ClassicFog,
};

const Shade = extern struct { right: [4]f32, up: [4]f32, back: [4]f32, sun_dir: [4]f32, sun_color: [4]f32, sky: [4]f32, ground: [4]f32, misc: [4]f32 };

/// `clip_tint`: the clip in the low byte, then the tint as three bytes. `flash`: the flash colour as three bytes, then its amount.
const Record = extern struct { pos: [3]f32, scale: f32, heading: f32, time: f32, clip_tint: u32, flash: u32 };

/// The scene's record in the payload: the frame block (view projection, box and light grid are filled at draw) and the shading block. The `count`
/// records sit in the frame's effect storage (`PayloadWriter.storage`) from `first` on, counted in 16-byte units.
const Header = extern struct { frame: Frame, shade: Shade, count: u32, normal_map: u32, shadow: u32, first: u32 };

fn byte(v: f32) u32 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

/// Whether a sphere touches the view frustum of `m` (column-major view-projection): its four side planes, and for a perspective camera the plane
/// through the eye. Near and far are not tested: the card is a flat picture that the depth test handles.
pub fn sphereVisible(m: [16]f32, c: [3]f32, radius: f32) bool {
    const w = [4]f32{ m[3], m[7], m[11], m[15] };
    inline for (.{ .{ 0, 1.0 }, .{ 0, -1.0 }, .{ 1, 1.0 }, .{ 1, -1.0 }, .{ 3, 0.0 } }) |side| {
        const row = [4]f32{ m[side[0]], m[4 + side[0]], m[8 + side[0]], m[12 + side[0]] };
        const k: f32 = side[1];
        // The plane is w + k * row; the eye plane (k = 0) is w alone.
        const pl = [4]f32{ w[0] + k * row[0], w[1] + k * row[1], w[2] + k * row[2], w[3] + k * row[3] };
        const len = @sqrt(pl[0] * pl[0] + pl[1] * pl[1] + pl[2] * pl[2]);
        // An orthographic camera's w is the constant 1: that plane has no direction and cuts nothing.
        if (len > 1e-9 and (pl[0] * c[0] + pl[1] * c[1] + pl[2] * c[2] + pl[3]) / len < -radius) return false;
    }
    return true;
}

const PipeSet = struct {
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    sprite: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    blob: ?*sdl.SDL_GPUGraphicsPipeline = null,

    fn release(set: *PipeSet, device: hooks.Device) void {
        for (set.sprite) |p| if (p) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        if (set.blob) |x| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, x);
        set.* = .{};
    }
};

/// Draws baked impostor sets as a scene effect. Make one with `init`, list `effect(&settings)` in `Scene3d.effects` each frame, and
/// `deinit` it after `Drawer.wait`.
pub const ImpostorEffect = struct {
    drawer: *gpu.Drawer,
    color: gpu.Texture,
    /// Absent for a set baked without normals: it is then lit once per enemy.
    normal: ?gpu.Texture,
    /// Absent for a set without glowing parts. The glow is added after the lighting, so it stays bright at night.
    emission: ?gpu.Texture,
    layout: Layout,
    clips: [max_clips][4]f32,
    device: ?hooks.Device = null,
    sampler: ?*sdl.SDL_GPUSampler = null,
    dummy: ?*sdl.SDL_GPUBuffer = null,
    sets: [3]PipeSet = @splat(.{}),
    counted: u64 = 0,
    counts: Stats = .{},

    /// Uploads the textures. `atlas`'s slices are copied by the upload and may be freed after; its manifest is kept by value, so the clip and
    /// texture lists it points to (a generated module's constants) must outlive the effect.
    pub fn init(drawer: *gpu.Drawer, atlas: Atlas) !ImpostorEffect {
        const l = atlas.layout;
        layout.validate(l) catch return error.BadImpostorLayout;
        var clips: [max_clips][4]f32 = @splat(.{ 0, 1, 1, 0 });
        for (l.clips, 0..) |c, i| clips[i] = .{ @floatFromInt(c.first_frame), @floatFromInt(c.frames), c.fps, if (c.loop) 1 else 0 };
        var color: ?gpu.Texture = null;
        errdefer if (color) |t| drawer.releaseTexture(t);
        var normal: ?gpu.Texture = null;
        errdefer if (normal) |t| drawer.releaseTexture(t);
        var emission: ?gpu.Texture = null;
        errdefer if (emission) |t| drawer.releaseTexture(t);
        for (atlas.images) |img| {
            const slot: *?gpu.Texture = switch (img.kind) {
                .color => &color,
                .normal => &normal,
                .emission => &emission,
                else => continue,
            };
            if (slot.* != null) continue;
            slot.* = if (img.encoded) try drawer.loadImage(img.data, .{}) else try drawer.loadRgba(img.data, l.width, l.height, l.width * 4);
        }
        return .{ .drawer = drawer, .color = color orelse return error.MissingColorTexture, .normal = normal, .emission = emission, .layout = l, .clips = clips };
    }

    /// Wait for the drawer first (`Drawer.wait`): frames in flight may still use the objects.
    pub fn deinit(r: *ImpostorEffect) void {
        r.drawer.releaseTexture(r.color);
        if (r.normal) |t| r.drawer.releaseTexture(t);
        if (r.emission) |t| r.drawer.releaseTexture(t);
        if (r.device) |d| {
            for (&r.sets) |*set| set.release(d);
            if (r.sampler) |s| sdl.SDL_ReleaseGPUSampler(d.handle, s);
            if (r.dummy) |b| sdl.SDL_ReleaseGPUBuffer(d.handle, b);
        }
        r.* = undefined;
    }

    /// The entry for `Scene3d.effects`. `settings` is read when the frame is rendered, so it must stay valid until then.
    pub fn effect(r: *ImpostorEffect, settings: *const Impostors3d) gpu.SceneEffect3d {
        return .{ .owner = r, .settings = settings, .tag = hooks.typeTag(Impostors3d), .vtable = &vtable };
    }

    /// Builds the pipelines for the formats built so far, now, so no frame creates one. Frame boundary only.
    pub fn prepare(r: *ImpostorEffect) !void {
        try r.drawer.prepareSceneEffect(r, ensure, .{ 0, 0 });
    }

    /// The counts of the frame the drawer rendered last. They are all zero when the effect was not used in that frame.
    pub fn stats(r: *const ImpostorEffect, drawer: *const gpu.Drawer) Stats {
        return if (r.counted == drawer.scene3dStats().frame) r.counts else .{};
    }

    const vtable: hooks.VTable = .{ .tag = hooks.typeTag(Impostors3d), .accept = accept, .ensure = ensure, .draw = draw, .draw_in_pass_opaque = drawInPass };

    fn accept(owner: *anyopaque, settings: *const anyopaque, p: *const hooks.SceneParams, out: hooks.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        const r: *ImpostorEffect = @ptrCast(@alignCast(owner));
        const s: *const Impostors3d = @ptrCast(@alignCast(settings));
        const a = &r.layout;
        if (s.instances.len == 0) return null;
        var h: Header = std.mem.zeroes(Header);
        const f = &h.frame;
        const fwd = p.forward;
        f.back = .{ -fwd[0], -fwd[1], -fwd[2], if (p.ortho) 1 else 0 };
        f.eye = .{ p.position[0], p.position[1], p.position[2], 0 };
        f.sun_dir = p.scene.sun_dir;
        f.sun_color = p.scene.sun_color;
        f.sky = p.scene.sky;
        f.ground = p.scene.ground;
        f.quad = .{ a.half_width, a.bottom, a.top, s.depth_bias };
        f.sprite = .{ @floatFromInt(a.directions), @floatFromInt(a.columns), @as(f32, @floatFromInt(a.cell[0])) / @as(f32, @floatFromInt(a.width)), @as(f32, @floatFromInt(a.cell[1])) / @as(f32, @floatFromInt(a.height)) };
        f.look = .{ if (r.emission != null) 1 else 0, a.light_height, if (p.scene.misc[0] > 0.5) 1.0 / 2.2 else 1.0, 0 };
        f.blob = .{ s.shadow_radius, s.shadow_strength, 0.02, if (s.blend_directions) 1 else 0 };
        f.view_z = p.view_z;
        f.clips = r.clips;
        // The camera's axes in the world: right is horizontal, view up completes them.
        const rx = -fwd[2];
        const rz = fwd[0];
        const rl = @max(@sqrt(rx * rx + rz * rz), 1e-6);
        const right = [3]f32{ rx / rl, 0, rz / rl };
        const up = [3]f32{ right[1] * fwd[2] - right[2] * fwd[1], right[2] * fwd[0] - right[0] * fwd[2], right[0] * fwd[1] - right[1] * fwd[0] };
        h.shade = .{
            .right = .{ right[0], right[1], right[2], 0 },
            .up = .{ up[0], up[1], up[2], 0 },
            .back = f.back,
            .sun_dir = p.scene.sun_dir,
            .sun_color = p.scene.sun_color,
            .sky = p.scene.sky,
            .ground = p.scene.ground,
            .misc = .{ p.scene.misc[0], 0, 0, 0 },
        };
        h.normal_map = @intFromBool(s.normal_map and r.normal != null);
        h.shadow = @intFromBool(s.shadow);
        // The records go to the frame's effect storage, culled against the frustum with a margin of the card's size.
        const store = out.storage.?;
        const base = store.items.len;
        h.first = @intCast(base / 16);
        try store.ensureUnusedCapacity(out.a, s.instances.len * @sizeOf(Record));
        store.items.len = base + s.instances.len * @sizeOf(Record);
        const records: []Record = @alignCast(std.mem.bytesAsSlice(Record, store.items[base..]));
        const m = p.view_proj;
        // The card's bounding sphere at scale 1: its centre height and radius, with the shadow disc inside it (a shadow reaches `shadow_radius` around the feet).
        const mid = (a.bottom + a.top) * 0.5;
        const reach = @max(@sqrt(a.half_width * a.half_width + (a.top - a.bottom) * (a.top - a.bottom) * 0.25), s.shadow_radius + @abs(mid));
        var n: usize = 0;
        for (s.instances) |sp| {
            if (!sphereVisible(m, .{ sp.position[0], sp.position[1] + mid * sp.scale, sp.position[2] }, reach * sp.scale)) continue;
            const g: f32 = if (h.normal_map != 0) 1 else s.flat_gain;
            const t = [3]f32{ sp.tint[0] * g, sp.tint[1] * g, sp.tint[2] * g };
            const pack = (byte(t[2]) << 24) | (byte(t[1]) << 16) | (byte(t[0]) << 8) | @min(sp.clip, max_clips - 1);
            const flash = if (sp.flash[3] > 0) (byte(sp.flash[3]) << 24) | (byte(sp.flash[2]) << 16) | (byte(sp.flash[1]) << 8) | byte(sp.flash[0]) else 0;
            records[n] = .{ .pos = sp.position, .scale = sp.scale, .heading = sp.heading, .time = sp.time, .clip_tint = pack, .flash = flash };
            n += 1;
        }
        h.count = @intCast(n);
        store.items.len = base + n * @sizeOf(Record);
        try out.put(h);
        const c = r.count(p.frame);
        c.scenes += 1;
        c.submitted += @intCast(s.instances.len);
        c.drawn += @intCast(n);
        return .{};
    }

    fn count(r: *ImpostorEffect, frame: u64) *Stats {
        if (r.counted != frame) {
            r.counted = frame;
            r.counts = .{};
        }
        return &r.counts;
    }

    fn ensure(owner: *anyopaque, p: *const hooks.EnsureParams) gpu.hook.Error!void {
        const r: *ImpostorEffect = @ptrCast(@alignCast(owner));
        const device = p.device;
        if (r.device) |d| std.debug.assert(d.handle == device.handle);
        r.device = device;
        hooks.Guard.pipelineCreation();
        if (r.sampler == null) {
            r.sampler = sdl.SDL_CreateGPUSampler(device.handle, &.{
                .min_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mag_filter = sdl.SDL_GPU_FILTER_LINEAR,
                .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
                .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            }) orelse return error.SamplerCreation;
        }
        if (r.dummy == null) {
            // Bound where the scene has no light buffer: the vertex shader declares one and never reads it then.
            r.dummy = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, .size = 256 }) orelse return error.BufferCreation;
        }
        for (&r.sets, p.formats) |*set, format| try ensureSlot(device, set, format);
    }

    fn ensureSlot(device: hooks.Device, set: *PipeSet, format: sdl.SDL_GPUTextureFormat) !void {
        if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return;
        if (set.format != format) {
            set.release(device);
            set.* = .{ .format = format };
        }
        const names = [2]struct { vs: [2][]const u8, fs: [2][]const u8, samplers: u32, uniforms: u32 }{
            .{ .vs = shaders.impostor_vertex, .fs = shaders.impostor, .samplers = 2, .uniforms = 0 },
            .{ .vs = shaders.impostor_normal_vertex, .fs = shaders.impostor_normal, .samplers = 3, .uniforms = 1 },
        };
        for (names, 0..) |n, i| {
            if (set.sprite[i] != null) continue;
            const vs = try hooks.shader(device, n.vs, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
            const fs = try hooks.shader(device, n.fs, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, n.samplers, n.uniforms, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            set.sprite[i] = try createPipeline(device, vs, fs, format, false);
        }
        if (set.blob == null) {
            const vs = try hooks.shader(device, shaders.impostor_blob_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
            const fs = try hooks.shader(device, shaders.impostor_blob, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            set.blob = try createPipeline(device, vs, fs, format, true);
        }
    }

    /// A strip of four vertices, no culling and no vertex data. The sprite is opaque and writes depth; the shadow blends and does not.
    fn createPipeline(device: hooks.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: bool) !*sdl.SDL_GPUGraphicsPipeline {
        const inv = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
        const state: sdl.SDL_GPUColorTargetBlendState = if (blend) .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = inv,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = inv,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        } else .{};
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format, .blend_state = state }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .front_face = sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE, .enable_depth_clip = true },
            .depth_stencil_state = .{ .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER_OR_EQUAL, .enable_depth_test = true, .enable_depth_write = !blend },
            .target_info = .{
                .color_target_descriptions = &color,
                .num_color_targets = color.len,
                .depth_stencil_format = hooks.depth_format,
                .has_depth_stencil_target = true,
            },
        }) orelse error.PipelineCreation;
    }

    fn draw(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams) void {
        _ = .{ owner, payload, p };
    }

    fn drawInPass(owner: *anyopaque, payload: []align(16) const u8, p: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const r: *ImpostorEffect = @ptrCast(@alignCast(owner));
        if (payload.len < @sizeOf(Header)) return;
        const h = hooks.payloadAs(Header, payload);
        if (h.count == 0) return;
        const set = &r.sets[p.format_slot];
        if (set.format != p.format) return;
        const sampler = r.sampler orelse return;
        const records_buffer = p.effect_storage orelse return;
        const normal_map = h.normal_map != 0;
        const sprite_pipe = set.sprite[@intFromBool(normal_map)] orelse return;
        const blob_pipe = set.blob orelse return;
        const color = p.resolver.resolve(p.resolver.ctx, r.color.handle);
        const normal = p.resolver.resolve(p.resolver.ctx, (r.normal orelse r.color).handle);
        // Bound even when the set has none: the shader only reads it when the frame block says there is one.
        const emission = p.resolver.resolve(p.resolver.ctx, (r.emission orelse r.color).handle);
        var f = h.frame;
        f.lit_info[1] = h.first;
        f.view_proj = p.view_proj;
        f.cfog = p.cfog;
        f.box = .{ @floatFromInt(p.box[0]), @floatFromInt(p.box[1]), @floatFromInt(p.box[2]), @floatFromInt(p.box[3]) };
        var storage = r.dummy orelse return;
        if (p.lit) |l| {
            f.look[3] = 1;
            f.lit_info = .{ l.info[0], h.first, l.info[2], l.info[3] };
            f.grid = l.grid;
            f.depth_map = l.depth_map;
            f.screen = .{ p.viewport[0], p.viewport[1], l.grid[0] / p.viewport[2], l.grid[1] / p.viewport[3] };
            storage = l.lights;
        }
        const c = r.count(p.frame);
        // The shadows first (blended on the ground), then the sprites over them.
        const kinds = [2]bool{ true, false };
        for (kinds) |is_blob| {
            if (is_blob and h.shadow == 0) continue;
            sdl.SDL_BindGPUGraphicsPipeline(pass, if (is_blob) blob_pipe else sprite_pipe);
            // The enemies are the first storage buffer; the sprite shader reads the light buffer after them.
            const buffers = [2]?*sdl.SDL_GPUBuffer{ records_buffer, storage };
            sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &buffers, if (is_blob) 1 else 2);
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &f, @sizeOf(Frame));
            if (!is_blob) {
                // The flat shader has the colour and the emission, the normal-map one the colour, the normal and the emission.
                const bindings = [3]sdl.SDL_GPUTextureSamplerBinding{
                    .{ .texture = color, .sampler = sampler },
                    .{ .texture = if (normal_map) normal else emission, .sampler = sampler },
                    .{ .texture = emission, .sampler = sampler },
                };
                sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, if (normal_map) 3 else 2);
                if (normal_map) sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &h.shade, @sizeOf(Shade));
            }
            sdl.SDL_DrawGPUPrimitives(pass, 4, h.count, 0, 0);
            c.draws += 1;
        }
        c.bytes += h.count * @sizeOf(Record);
    }
};

test "the card's size decides whether it is culled" {
    // A perspective camera at the origin looking down -z, 90 degrees across, and an orthographic box of half size 2.
    const persp = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1, -1, 0, 0, -1, 0 };
    const ortho = [16]f32{ 0.5, 0, 0, 0, 0, 0.5, 0, 0, 0, 0, -0.1, 0, 0, 0, 0, 1 };
    try std.testing.expect(sphereVisible(persp, .{ 0, 0, -10 }, 0.1));
    // Beyond the right edge (x = 10 at depth 10 is the edge) by 5: gone for a small card, kept for a card that reaches back in.
    try std.testing.expect(!sphereVisible(persp, .{ 15, 0, -10 }, 1));
    try std.testing.expect(sphereVisible(persp, .{ 15, 0, -10 }, 6));
    // Behind the eye.
    try std.testing.expect(!sphereVisible(persp, .{ 0, 0, 10 }, 1));
    try std.testing.expect(sphereVisible(ortho, .{ 1.5, 0, 0 }, 0.1));
    try std.testing.expect(!sphereVisible(ortho, .{ 3, 0, 0 }, 0.5));
    try std.testing.expect(sphereVisible(ortho, .{ 3, 0, 0 }, 1.5));
}
