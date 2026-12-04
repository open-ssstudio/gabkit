//! Impostor crowds (GKIT-107, docs/impostors.md): a horde of far-away enemies drawn as one upright, alpha-tested
//! quad each instead of a skinned or VAT mesh. The quad shows a cell of an atlas baked from the model at the game's camera pitch (8 or more
//! facings, a few frames of each clip; `tools/impostor-bake.zig`), writes depth, is lit once per enemy in the vertex stage (the hemisphere
//! ambient, the sun and the scene's clustered point lights) and, optionally, shaped per pixel by the baked normal map. A soft blob on the
//! ground stands for the shadow.
//!
//! It is an environment effect (`gpu.hooks3d`): list `ImpostorEffect.effect(&settings)` in `Scene3d.effects` and leave the enemies out of
//! `Scene3d.vat_instances` to switch it on, the other way round to switch it off; nothing else changes. Both draw inside the scene's main
//! pass (`draw_in_pass_opaque`). The enemies travel as 32-byte records in vertex uniform chunks (no buffer, so no upload path inside the
//! pass); a finished version would use the renderer's record buffer.
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const hooks = gpu.hooks3d;
const layout = @import("gk_impostor_layout");

/// Enemies in one uniform chunk: SDL binds a uniform block with a 4 KiB range (`MAX_UBO_SECTION_SIZE`), so 4096 / 32 records.
pub const chunk_size = 128;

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
pub const max_clips = layout.max_clips;

/// One texture of the set as the game holds it: a PNG file as the baker wrote it, or raw RGBA8 of the layout's size.
pub const Image = struct {
    kind: TextureKind,
    data: []const u8,
    encoded: bool = true,
};

/// A baked set: its manifest and the textures the manifest lists. Kinds this version does not draw (emission, depth) may be passed and are ignored.
pub const Atlas = struct {
    layout: Layout,
    images: []const Image,
};

/// What a scene asks for.
pub const Impostors3d = struct {
    instances: []const Impostor,
    /// Per pixel normal-map lighting (a second texture fetch and the lighting maths in the fragment) instead of one flat light per enemy.
    normal_map: bool = true,
    /// Scales the tint of the flat lighting, which lights a camera-facing card and so reads brighter than the shaded model; 0.65 matches the demo's day scene.
    flat_gain: f32 = 0.65,
    shadow: bool = true,
    shadow_strength: f32 = 0.5,
    shadow_radius: f32 = 0.5,
    /// Pushes the quad toward the camera, so the feet clear the ground (metres; an orthographic camera shows no difference).
    depth_bias: f32 = 0.3,
};

pub const Stats = struct { scenes: u32 = 0, submitted: u32 = 0, drawn: u32 = 0, draws: u32 = 0, bytes: u32 = 0 };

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

/// The scene's record in the payload: the frame block (view projection, box and light grid are filled at draw), the shading block, then `count` records.
const Header = extern struct { frame: Frame, shade: Shade, count: u32, normal_map: u32, shadow: u32, pad: u32 };

const header_size = std.mem.alignForward(usize, @sizeOf(Header), 16);

fn byte(v: f32) u32 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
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

pub const ImpostorEffect = struct {
    drawer: *gpu.Drawer,
    color: gpu.Texture,
    /// Absent for a set baked without normals: it is then lit once per enemy.
    normal: ?gpu.Texture,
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
        for (atlas.images) |img| {
            const slot: *?gpu.Texture = switch (img.kind) {
                .color => &color,
                .normal => &normal,
                else => continue,
            };
            if (slot.* != null) continue;
            slot.* = if (img.encoded) try drawer.loadImage(img.data, .{}) else try drawer.loadRgba(img.data, l.width, l.height, l.width * 4);
        }
        return .{ .drawer = drawer, .color = color orelse return error.MissingColorTexture, .normal = normal, .layout = l, .clips = clips };
    }

    /// Wait for the drawer first (`Drawer.wait`): frames in flight may still use the objects.
    pub fn deinit(r: *ImpostorEffect) void {
        r.drawer.releaseTexture(r.color);
        if (r.normal) |t| r.drawer.releaseTexture(t);
        if (r.device) |d| {
            for (&r.sets) |*set| set.release(d);
            if (r.sampler) |s| sdl.SDL_ReleaseGPUSampler(d.handle, s);
            if (r.dummy) |b| sdl.SDL_ReleaseGPUBuffer(d.handle, b);
        }
        r.* = undefined;
    }

    pub fn effect(r: *ImpostorEffect, settings: *const Impostors3d) gpu.SceneEffect3d {
        return .{ .owner = r, .settings = settings, .tag = hooks.typeTag(Impostors3d), .vtable = &vtable };
    }

    /// Builds the pipelines for the formats built so far, now, so no frame creates one. Frame boundary only.
    pub fn prepare(r: *ImpostorEffect) !void {
        try r.drawer.prepareSceneEffect(r, ensure, .{ 0, 0 });
    }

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
        f.look = .{ 0, a.light_height, if (p.scene.misc[0] > 0.5) 1.0 / 2.2 else 1.0, 0 };
        f.blob = .{ s.shadow_radius, s.shadow_strength, 0.02, 0 };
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
        // Records are written after the header, culled against the frustum with a margin of the card's size.
        const list = out.list;
        const base = list.items.len;
        const total = header_size + s.instances.len * @sizeOf(Record);
        try list.ensureUnusedCapacity(out.a, total);
        list.items.len = base + total;
        const records: []Record = @alignCast(std.mem.bytesAsSlice(Record, list.items[base + header_size ..][0 .. s.instances.len * @sizeOf(Record)]));
        const m = p.view_proj;
        const margin: f32 = 0.25;
        var n: usize = 0;
        for (s.instances) |sp| {
            const x = sp.position[0];
            const y = sp.position[1] + a.light_height * sp.scale;
            const z = sp.position[2];
            const cw = m[3] * x + m[7] * y + m[11] * z + m[15];
            if (cw <= 0) continue;
            const cx = m[0] * x + m[4] * y + m[8] * z + m[12];
            const cy = m[1] * x + m[5] * y + m[9] * z + m[13];
            const lim = cw * (1 + margin);
            if (@abs(cx) > lim or @abs(cy) > lim) continue;
            const g: f32 = if (h.normal_map != 0) 1 else s.flat_gain;
            const t = [3]f32{ sp.tint[0] * g, sp.tint[1] * g, sp.tint[2] * g };
            const pack = (byte(t[2]) << 24) | (byte(t[1]) << 16) | (byte(t[0]) << 8) | @min(sp.clip, max_clips - 1);
            const flash = if (sp.flash[3] > 0) (byte(sp.flash[3]) << 24) | (byte(sp.flash[2]) << 16) | (byte(sp.flash[1]) << 8) | byte(sp.flash[0]) else 0;
            records[n] = .{ .pos = sp.position, .scale = sp.scale, .heading = sp.heading, .time = sp.time, .clip_tint = pack, .flash = flash };
            n += 1;
        }
        h.count = @intCast(n);
        @memcpy(list.items[base..][0..@sizeOf(Header)], std.mem.asBytes(&h));
        @memset(list.items[base + @sizeOf(Header) ..][0 .. header_size - @sizeOf(Header)], 0);
        list.items.len = base + header_size + n * @sizeOf(Record);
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
            .{ .vs = shaders.impostor_vertex, .fs = shaders.impostor, .samplers = 1, .uniforms = 0 },
            .{ .vs = shaders.impostor_normal_vertex, .fs = shaders.impostor_normal, .samplers = 2, .uniforms = 1 },
        };
        for (names, 0..) |n, i| {
            if (set.sprite[i] != null) continue;
            const vs = try hooks.shader(device, n.vs, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 2, 1);
            defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
            const fs = try hooks.shader(device, n.fs, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, n.samplers, n.uniforms, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            set.sprite[i] = try createPipeline(device, vs, fs, format, false);
        }
        if (set.blob == null) {
            const vs = try hooks.shader(device, shaders.impostor_blob_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 2, 0);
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
        if (payload.len < header_size) return;
        const h = hooks.payloadAs(Header, payload);
        if (h.count == 0) return;
        const set = &r.sets[p.format_slot];
        if (set.format != p.format) return;
        const sampler = r.sampler orelse return;
        const normal_map = h.normal_map != 0;
        const sprite_pipe = set.sprite[@intFromBool(normal_map)] orelse return;
        const blob_pipe = set.blob orelse return;
        const color = p.resolver.resolve(p.resolver.ctx, r.color.handle);
        const normal = p.resolver.resolve(p.resolver.ctx, (r.normal orelse r.color).handle);
        var f = h.frame;
        f.view_proj = p.view_proj;
        f.cfog = p.cfog;
        f.box = .{ @floatFromInt(p.box[0]), @floatFromInt(p.box[1]), @floatFromInt(p.box[2]), @floatFromInt(p.box[3]) };
        var storage = r.dummy orelse return;
        if (p.lit) |l| {
            f.look[3] = 1;
            f.lit_info = l.info;
            f.grid = l.grid;
            f.depth_map = l.depth_map;
            f.screen = .{ p.viewport[0], p.viewport[1], l.grid[0] / p.viewport[2], l.grid[1] / p.viewport[3] };
            storage = l.lights;
        }
        const records = std.mem.bytesAsSlice(Record, payload[header_size..][0 .. @as(usize, h.count) * @sizeOf(Record)]);
        const c = r.count(p.frame);
        // The shadows first (blended on the ground), then the sprites over them.
        const kinds = [2]bool{ true, false };
        for (kinds) |is_blob| {
            if (is_blob and h.shadow == 0) continue;
            sdl.SDL_BindGPUGraphicsPipeline(pass, if (is_blob) blob_pipe else sprite_pipe);
            if (!is_blob) sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &storage, 1);
            sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &f, @sizeOf(Frame));
            if (!is_blob) {
                const bindings = [2]sdl.SDL_GPUTextureSamplerBinding{ .{ .texture = color, .sampler = sampler }, .{ .texture = normal, .sampler = sampler } };
                sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, if (normal_map) 2 else 1);
                if (normal_map) sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &h.shade, @sizeOf(Shade));
            }
            var at: usize = 0;
            while (at < records.len) : (at += chunk_size) {
                const n = @min(chunk_size, records.len - at);
                // Always the whole block: the uniform range is 4 KiB, and a shorter push shows only some of its records (observed on NVIDIA/Vulkan).
                var block: [chunk_size]Record align(16) = undefined;
                @memcpy(block[0..n], records[at..][0..n]);
                @memset(block[n..], std.mem.zeroes(Record));
                sdl.SDL_PushGPUVertexUniformData(p.cmd, 1, &block, @sizeOf(@TypeOf(block)));
                sdl.SDL_DrawGPUPrimitives(pass, 4, @intCast(n), 0, 0);
                c.draws += 1;
            }
        }
        c.bytes += @intCast(records.len * @sizeOf(Record));
    }
};
