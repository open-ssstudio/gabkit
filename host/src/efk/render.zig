//! The SDL GPU half of effects drawing: uploads what the recording renderer (renderer.cpp) produced in one copy pass
//! and replays it inside a render pass. See docs/host.md "Effects (Effekseer)".
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const c = @import("efk_c");
const shaders = @import("shaders.zig");
const hostlog = @import("../log.zig");

const rgba = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;

/// Counters for the tests and the demo. `pipelines` and `growths` are cumulative; the rest describe the last prepare.
pub const Stats = struct {
    draws: u32 = 0,
    upload_bytes: u32 = 0,
    /// Pipelines created so far: constant once every effect has been warmed.
    pipelines: u32 = 0,
    /// Times the recorder's CPU buffers or this side's GPU buffers grew so far.
    growths: u32 = 0,
    /// Resident model vertex and index buffers, and GPU particle pools.
    model_buffers: u32 = 0,
    /// Compute dispatches of the last `compute`.
    dispatches: u32 = 0,
};

/// SDL's Vulkan backend binds every uniform block with a 4096 byte range, so a larger pushed block would read past it.
const max_uniform_block = 4096;

/// The fields of a draw that shape its pipeline, sanitised: Effekseer can record values outside its enums, and a pipeline
/// for one must not alias another's.
const Params = struct {
    shader: u8,
    blend: u8,
    cull: u8,
    /// Counter-clockwise faces are front faces: the camera mirrors the picture (see `gk_efk_draw.mirrored`).
    ccw: bool,
};

fn params(d: *const c.gk_efk_draw) Params {
    return .{
        .shader = @truncate(d.shader),
        .blend = if (d.blend <= 4) @intCast(d.blend) else 1,
        .cull = if (d.cull <= 1) @intCast(d.cull) else 2,
        .ccw = d.cull <= 1 and d.mirrored != 0,
    };
}

/// The key of a draw's pipeline on a target format. Every field is masked to its own bits.
pub fn pipelineKey(d: *const c.gk_efk_draw, format: sdl.SDL_GPUTextureFormat) u64 {
    const p = params(d);
    return @as(u64, p.shader) | @as(u64, p.blend) << 8 | @as(u64, p.cull) << 16 | @as(u64, @intFromBool(p.ccw)) << 24 |
        @as(u64, @as(u32, @intCast(format))) << 32;
}

fn fitsUniforms(sizes: []const u32) bool {
    for (sizes) |size| if (size > max_uniform_block) return false;
    return true;
}

const Attr = struct { format: sdl.SDL_GPUVertexElementFormat, size: u32 };
const f1: Attr = .{ .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT, .size = 4 };
const f2: Attr = .{ .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .size = 8 };
const f3: Attr = .{ .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .size = 12 };
const f4: Attr = .{ .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .size = 16 };
const c4: Attr = .{ .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .size = 4 };

// Effekseer's vertex layouts (EffekseerRenderer::GetVertexLayout), packed in order like its structs.
const simple = [_]Attr{ f3, c4, f2 };
const lit = [_]Attr{ f3, c4, c4, c4, f2, f2 };
const ad_simple = [_]Attr{ f3, c4, f2, f4, f2, f4, f1, f1 };
const ad_lit = [_]Attr{ f3, c4, c4, c4, f2, f2, f4, f2, f4, f1, f1 };
const model = [_]Attr{ f3, f3, f3, f3, f2, f2, c4 };

const Spec = struct { vs: []const u8, ps: []const u8, layout: []const Attr };

/// Vertex and fragment shader and vertex layout of each recorded shader. Distortion has no entry: it is never recorded.
fn spec(shader: u32) ?Spec {
    return switch (shader) {
        c.GK_EFK_SHADER_SPRITE_UNLIT => .{ .vs = "sprite_unlit_vs", .ps = "model_unlit_ps", .layout = &simple },
        c.GK_EFK_SHADER_SPRITE_LIT => .{ .vs = "sprite_lit_vs", .ps = "model_lit_ps", .layout = &lit },
        c.GK_EFK_SHADER_AD_SPRITE_UNLIT => .{ .vs = "ad_sprite_unlit_vs", .ps = "ad_model_unlit_ps", .layout = &ad_simple },
        c.GK_EFK_SHADER_AD_SPRITE_LIT => .{ .vs = "ad_sprite_lit_vs", .ps = "ad_model_lit_ps", .layout = &ad_lit },
        c.GK_EFK_SHADER_MODEL_UNLIT => .{ .vs = "model_unlit_vs", .ps = "model_unlit_ps", .layout = &model },
        c.GK_EFK_SHADER_MODEL_LIT => .{ .vs = "model_lit_vs", .ps = "model_lit_ps", .layout = &model },
        c.GK_EFK_SHADER_AD_MODEL_UNLIT => .{ .vs = "ad_model_unlit_vs", .ps = "ad_model_unlit_ps", .layout = &model },
        c.GK_EFK_SHADER_AD_MODEL_LIT => .{ .vs = "ad_model_lit_vs", .ps = "ad_model_lit_ps", .layout = &model },
        c.GK_EFK_SHADER_GPU_PARTICLES => .{ .vs = "gpu_particles_render_vs", .ps = "gpu_particles_render_ps", .layout = &model },
        else => null,
    };
}

fn shaderIndex(name: []const u8) usize {
    for (&shaders.all, 0..) |*s, i| if (std.mem.eql(u8, s.name, name)) return i;
    unreachable;
}

/// A buffer the recorded vertices are copied into each frame, grown to a power of two.
const Stream = struct {
    buffer: ?*sdl.SDL_GPUBuffer = null,
    transfer: ?*sdl.SDL_GPUTransferBuffer = null,
    capacity: u32 = 0,

    fn deinit(s: *Stream, device: *sdl.SDL_GPUDevice) void {
        if (s.buffer) |b| sdl.SDL_ReleaseGPUBuffer(device, b);
        if (s.transfer) |t| sdl.SDL_ReleaseGPUTransferBuffer(device, t);
        s.* = .{};
    }

    /// Returns whether it reallocated.
    fn reserve(s: *Stream, device: *sdl.SDL_GPUDevice, bytes: u32) !bool {
        if (bytes <= s.capacity) return false;
        const capacity = std.math.ceilPowerOfTwo(u32, @max(bytes, 64 * 1024)) catch return error.BufferSize;
        const buffer = sdl.SDL_CreateGPUBuffer(device, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_VERTEX, .size = capacity }) orelse return error.BufferCreation;
        errdefer sdl.SDL_ReleaseGPUBuffer(device, buffer);
        const transfer = sdl.SDL_CreateGPUTransferBuffer(device, &.{ .usage = sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = capacity }) orelse return error.TransferCreation;
        s.deinit(device);
        s.* = .{ .buffer = buffer, .transfer = transfer, .capacity = capacity };
        return true;
    }
};

/// What Effekseer holds for an effect texture. The drawer texture may still be a deferred token (a load inside the
/// compose window), so every use resolves it through the drawer (`State.textureFor`) and release goes back to the drawer.
pub const EffectTexture = struct { texture: host.gpu.Texture };

/// The most effects a manager remembers from `Manager.warm` for `Manager.listenFormats`.
pub const warm_memory = 64;
/// The most target formats a manager remembers having warmed the remembered set for.
pub const warm_format_memory = 8;

pub const State = struct {
    drawer: *host.gpu.Drawer,
    /// The Effekseer manager this state serves, set by `Manager.init`; it is what the drawer's external layers drive.
    manager: ?*c.gk_efk_manager = null,
    device: *sdl.SDL_GPUDevice,
    metal: bool,
    allocator: std.mem.Allocator,
    /// Colour format of the render pass `draw` records into.
    format: sdl.SDL_GPUTextureFormat = rgba,
    modules: [shaders.all.len]?*sdl.SDL_GPUShader = @splat(null),
    pipelines: std.AutoHashMapUnmanaged(u64, *sdl.SDL_GPUGraphicsPipeline) = .empty,
    /// Filter (nearest, linear) by wrap (clamp, repeat, mirror).
    samplers: [6]?*sdl.SDL_GPUSampler = @splat(null),
    white: ?host.gpu.Texture = null,
    normal: ?host.gpu.Texture = null,
    quad_indices: ?*sdl.SDL_GPUBuffer = null,
    stream: Stream = .{},
    /// Model vertex and index buffers and GPU particle pools by the recorder's ids (one counter, so they never collide).
    models: std.AutoHashMapUnmanaged(u64, *sdl.SDL_GPUBuffer) = .empty,
    /// Textures the renderer made from its own pixels (GPU particle noise and gradients), by id.
    data_textures: std.AutoHashMapUnmanaged(u64, *sdl.SDL_GPUTexture) = .empty,
    /// Clear, spawn and update, null when the device cannot run them.
    compute_pipelines: [c.GK_EFK_COMPUTE_SHADER_COUNT]?*sdl.SDL_GPUComputePipeline = @splat(null),
    gpu_particles: bool = false,
    frame: c.gk_efk_frame = std.mem.zeroes(c.gk_efk_frame),
    /// Ids of the buffers and textures made since the last `finish`, whose upload is recorded on a command buffer that
    /// has not been submitted yet. They are marked resident when they are created, so if that command buffer is
    /// cancelled `discardUploads` forgets them and the next frame uploads them again.
    fresh: std.ArrayList(u64) = .empty,
    /// Data textures created (`Manager.reserve`, before the frame's command buffer) whose pixels are not uploaded yet.
    awaiting: std.ArrayList(u64) = .empty,
    /// The compute steps `Manager.reserve` recorded for the next `compute`.
    reserved: ?c.gk_efk_compute_frame = null,
    /// Effects loaded through this state and not released. Effekseer calls `textureDestroy` with this state when an
    /// effect is released, so the state is freed only when its manager is gone and this reaches zero.
    effects: u32 = 0,
    manager_gone: bool = false,
    stats: Stats = .{},
    gpu_growths: u32 = 0,
    /// The effects the last `Manager.warm` was given (pointers, so a released one can be dropped: `forget`) and its frame count, for the format
    /// listener (`Manager.listenFormats`), which warms them again for a newly built target format. Fixed capacity `warm_memory`.
    warmed: [warm_memory]*c.gk_efk_effect = undefined,
    warmed_len: usize = 0,
    warm_frames: u32 = 90,
    /// The target formats that remembered set was warmed for (`remember` resets it; the first `warm_format_memory`), so no format is warmed twice.
    warmed_formats: [warm_format_memory]sdl.SDL_GPUTextureFormat = undefined,
    warmed_format_len: usize = 0,
    /// Times a warm ran (a format of the remembered set, manual or from the listener): for the tests.
    warm_runs: u32 = 0,
    /// The drawer's formats as the format listener last heard them (invalid: none, which also means "not listening": the RGBA8 slot is always set
    /// on a GPU drawer, so any notification sets it). `Manager.warm` covers the built ones its own format missed.
    known: [host.gpu.hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    logged_overflow: bool = false,
    /// Test hook: a warm for this target format fails with `error.InjectedWarmFailure` (the default, invalid, never matches a real format).
    fail_warm_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,

    pub fn create(drawer: *host.gpu.Drawer, want_gpu_particles: bool) !*State {
        const a = drawer.allocator;
        const st = try a.create(State);
        st.* = .{ .drawer = drawer, .device = drawer.device.handle, .metal = drawer.device.metal, .allocator = a };
        errdefer st.destroy();
        try st.pipelines.ensureTotalCapacity(a, 64);
        try st.models.ensureTotalCapacity(a, 32);
        for (&st.samplers, 0..) |*out, i| {
            const linear = i / 3 == 1;
            const filter: sdl.SDL_GPUFilter = if (linear) sdl.SDL_GPU_FILTER_LINEAR else sdl.SDL_GPU_FILTER_NEAREST;
            const address: sdl.SDL_GPUSamplerAddressMode = switch (i % 3) {
                0 => sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                1 => sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT,
                else => sdl.SDL_GPU_SAMPLERADDRESSMODE_MIRRORED_REPEAT,
            };
            out.* = sdl.SDL_CreateGPUSampler(st.device, &.{
                .min_filter = filter,
                .mag_filter = filter,
                .mipmap_mode = if (linear) sdl.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR else sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
                .max_lod = 32,
                .address_mode_u = address,
                .address_mode_v = address,
                .address_mode_w = address,
            }) orelse return error.SamplerCreation;
        }
        st.white = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
        st.normal = try drawer.loadRgba(&.{ 127, 127, 255, 255 }, 1, 1, 4);
        try st.makeQuadIndices();
        st.gpu_particles = want_gpu_particles and st.createCompute();
        return st;
    }

    /// Effekseer's update and clear shaders use 256 threads per workgroup but Vulkan guarantees 128, so check the limit
    /// the probe read and that the driver accepts the pipelines. Either failing turns GPU particles off.
    fn createCompute(st: *State) bool {
        if (st.drawer.device.max_compute_threads < 256) {
            hostlog.line(.warn, "Effekseer: GPU particles off: the device allows %u threads per compute workgroup, 256 are needed", .{st.drawer.device.max_compute_threads});
            return false;
        }
        const names = [c.GK_EFK_COMPUTE_SHADER_COUNT][]const u8{ "gpu_particles_clear_cs", "gpu_particles_spawn_cs", "gpu_particles_update_cs" };
        for (names, &st.compute_pipelines) |name, *out| {
            const info = shaders.all[shaderIndex(name)].computeInfo(st.metal);
            out.* = sdl.SDL_CreateGPUComputePipeline(st.device, &info);
            if (out.* == null) {
                hostlog.line(.warn, "Effekseer: GPU particles off: compute pipeline %s failed: %s", .{ name.ptr, sdl.SDL_GetError() });
                return false;
            }
        }
        return true;
    }

    pub fn managerGone(st: *State) void {
        st.manager_gone = true;
        if (st.effects == 0) st.destroy();
    }

    /// Remembers `effects` (the first `warm_memory` of the `given` count, logged once when there are more) for the format listener, and forgets the formats it was warmed for.
    pub fn remember(st: *State, effects: []const *c.gk_efk_effect, given: usize, frames: u32) void {
        if (given > warm_memory and !st.logged_overflow) {
            st.logged_overflow = true;
            hostlog.line(.info, "Effekseer: warm was given %d effects; the format listener re-warms the first %d only", .{ @as(c_int, @intCast(given)), @as(c_int, warm_memory) });
        }
        st.warmed_len = @min(effects.len, warm_memory);
        @memcpy(st.warmed[0..st.warmed_len], effects[0..st.warmed_len]);
        st.warm_frames = frames;
        st.warmed_format_len = 0;
    }

    pub fn isWarmed(st: *const State, format: sdl.SDL_GPUTextureFormat) bool {
        return std.mem.indexOfScalar(sdl.SDL_GPUTextureFormat, st.warmed_formats[0..st.warmed_format_len], format) != null;
    }

    pub fn markWarmed(st: *State, format: sdl.SDL_GPUTextureFormat) void {
        if (st.isWarmed(format) or st.warmed_format_len == warm_format_memory) return;
        st.warmed_formats[st.warmed_format_len] = format;
        st.warmed_format_len += 1;
    }

    /// Drops a released effect from what the listener warms.
    pub fn forget(st: *State, effect: *c.gk_efk_effect) void {
        var i: usize = 0;
        while (i < st.warmed_len) {
            if (st.warmed[i] == effect) {
                st.warmed_len -= 1;
                std.mem.copyForwards(*c.gk_efk_effect, st.warmed[i..st.warmed_len], st.warmed[i + 1 .. st.warmed_len + 1]);
            } else i += 1;
        }
    }

    pub fn releaseEffect(st: *State) void {
        std.debug.assert(st.effects > 0);
        st.effects -= 1;
        if (st.effects == 0 and st.manager_gone) st.destroy();
    }

    pub fn destroy(st: *State) void {
        const device = st.device;
        var models = st.models.valueIterator();
        while (models.next()) |buffer| sdl.SDL_ReleaseGPUBuffer(device, buffer.*);
        st.models.deinit(st.allocator);
        var data_textures = st.data_textures.valueIterator();
        while (data_textures.next()) |texture| sdl.SDL_ReleaseGPUTexture(device, texture.*);
        st.data_textures.deinit(st.allocator);
        for (st.compute_pipelines) |p| if (p) |pipe| sdl.SDL_ReleaseGPUComputePipeline(device, pipe);
        var pipelines = st.pipelines.valueIterator();
        while (pipelines.next()) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(device, p.*);
        st.pipelines.deinit(st.allocator);
        for (st.modules) |m| if (m) |shader| sdl.SDL_ReleaseGPUShader(device, shader);
        for (st.samplers) |s| if (s) |handle| sdl.SDL_ReleaseGPUSampler(device, handle);
        for ([_]?host.gpu.Texture{ st.white, st.normal }) |t| if (t) |texture| st.drawer.releaseTexture(texture);
        if (st.quad_indices) |b| sdl.SDL_ReleaseGPUBuffer(device, b);
        st.stream.deinit(device);
        const a = st.allocator;
        st.fresh.deinit(a);
        st.awaiting.deinit(a);
        a.destroy(st);
    }

    fn makeQuadIndices(st: *State) !void {
        const count: u32 = c.GK_EFK_SQUARE_MAX;
        const bytes = count * 6 * @sizeOf(u16);
        const buffer = sdl.SDL_CreateGPUBuffer(st.device, &.{ .usage = sdl.SDL_GPU_BUFFERUSAGE_INDEX, .size = bytes }) orelse return error.BufferCreation;
        st.quad_indices = buffer;
        const transfer = sdl.SDL_CreateGPUTransferBuffer(st.device, &.{ .usage = sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = bytes }) orelse return error.TransferCreation;
        defer sdl.SDL_ReleaseGPUTransferBuffer(st.device, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(st.device, transfer, false) orelse return error.TransferMap;
        const indices: [*]u16 = @ptrCast(@alignCast(raw));
        for (0..count) |i| {
            // The order of EffekseerRenderer::GenerateIndexDataStride.
            const n: u16 = @intCast(i * 4);
            indices[i * 6 ..][0..6].* = .{ n + 3, n + 1, n, n + 3, n, n + 2 };
        }
        sdl.SDL_UnmapGPUTransferBuffer(st.device, transfer);
        const cmd = try st.drawer.device.command();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = transfer }, &.{ .buffer = buffer, .size = bytes }, false);
        sdl.SDL_EndGPUCopyPass(copy);
        if (!st.drawer.device.submit(cmd)) return error.GpuSubmit;
    }

    fn module(st: *State, name: []const u8) !*sdl.SDL_GPUShader {
        const index = shaderIndex(name);
        if (st.modules[index]) |m| return m;
        const info = shaders.all[index].graphicsInfo(st.metal);
        const m = sdl.SDL_CreateGPUShader(st.device, &info) orelse return error.ShaderCreation;
        st.modules[index] = m;
        return m;
    }

    /// Forgets what was recorded since the last `finish`, because its command buffer was cancelled and never ran.
    pub fn discardUploads(st: *State) void {
        for (st.fresh.items) |id| {
            if (st.models.fetchRemove(id)) |kv| sdl.SDL_ReleaseGPUBuffer(st.device, kv.value);
            if (st.data_textures.fetchRemove(id)) |kv| sdl.SDL_ReleaseGPUTexture(st.device, kv.value);
        }
        st.fresh.clearRetainingCapacity();
    }

    /// The pipeline for a draw's shader, blend and culling on the current target format, created on first use.
    pub fn pipeline(st: *State, d: *const c.gk_efk_draw) !*sdl.SDL_GPUGraphicsPipeline {
        const key = pipelineKey(d, st.format);
        if (st.pipelines.get(key)) |p| return p;
        const p = params(d);
        const s = spec(d.shader) orelse return error.UnsupportedShader;
        const vs = try st.module(s.vs);
        const fs = try st.module(s.ps);
        var attrs: [11]sdl.SDL_GPUVertexAttribute = undefined;
        var offset: u32 = 0;
        for (s.layout, 0..) |a, i| {
            attrs[i] = .{ .location = @intCast(i), .buffer_slot = 0, .format = a.format, .offset = offset };
            offset += a.size;
        }
        const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{ .slot = 0, .pitch = offset, .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX }};
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = st.format, .blend_state = blendState(p.blend) }};
        // Created on first use per target format: mid-frame, that is an R1 violation (counted, not fatal). `Manager.warm` avoids it.
        host.gpu.Guard.pipelineCreationLazy();
        const created = sdl.SDL_CreateGPUGraphicsPipeline(st.device, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{
                .cull_mode = switch (p.cull) {
                    0 => sdl.SDL_GPU_CULLMODE_FRONT,
                    1 => sdl.SDL_GPU_CULLMODE_BACK,
                    else => sdl.SDL_GPU_CULLMODE_NONE,
                },
                .front_face = if (p.ccw) sdl.SDL_GPU_FRONTFACE_COUNTER_CLOCKWISE else sdl.SDL_GPU_FRONTFACE_CLOCKWISE,
                .enable_depth_clip = true,
            },
            .vertex_input_state = .{
                .vertex_buffer_descriptions = &streams,
                .num_vertex_buffers = streams.len,
                .vertex_attributes = &attrs,
                .num_vertex_attributes = @intCast(s.layout.len),
            },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
        }) orelse return error.PipelineCreation;
        errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(st.device, created);
        try st.pipelines.put(st.allocator, key, created);
        st.stats.pipelines += 1;
        return created;
    }

    fn sampler(st: *const State, d: *const c.gk_efk_draw, i: usize) *sdl.SDL_GPUSampler {
        return st.samplers[@as(usize, d.filter[i]) * 3 + @min(d.wrap[i], 2)].?;
    }

    /// The GPU texture behind an Effekseer image handle (an `EffectTexture`), which is the drawer's placeholder until the
    /// frame boundary has created a texture the effect loaded mid-compose.
    fn imageTexture(st: *const State, handle: *anyopaque) *sdl.SDL_GPUTexture {
        const record: *const EffectTexture = @ptrCast(@alignCast(handle));
        return st.drawer.resolve(record.texture.handle);
    }

    fn textureFor(st: *const State, d: *const c.gk_efk_draw, i: usize, depth: ?*sdl.SDL_GPUTexture) *sdl.SDL_GPUTexture {
        if (i < d.texture_count) switch (d.texture_kind[i]) {
            c.GK_EFK_TEXTURE_IMAGE => if (d.texture[i]) |t| return st.imageTexture(t),
            c.GK_EFK_TEXTURE_NORMAL => return st.drawer.resolve(st.normal.?.handle),
            c.GK_EFK_TEXTURE_DEPTH => if (depth) |t| return t,
            else => {},
        };
        return st.drawer.resolve(st.white.?.handle);
    }

    /// Frees model buffers whose models are gone, then makes the shaders and pipelines of `frame` exist.
    fn ensureResources(st: *State, manager: *c.gk_efk_manager, frame: *const c.gk_efk_frame) !void {
        var ids: [64]u64 = undefined;
        while (true) {
            const n = c.gk_efk_take_released(manager, &ids, ids.len);
            if (n == 0) break;
            for (ids[0..n]) |id| {
                if (st.models.fetchRemove(id)) |kv| sdl.SDL_ReleaseGPUBuffer(st.device, kv.value);
                if (st.data_textures.fetchRemove(id)) |kv| sdl.SDL_ReleaseGPUTexture(st.device, kv.value);
            }
        }
        for (frame.draws[0..frame.draw_count]) |*d| _ = try st.pipeline(d);
    }

    /// Makes the pipelines and model buffers of `frame` resident and, with `vertices`, uploads its vertices, in one copy pass.
    pub fn upload(st: *State, manager: *c.gk_efk_manager, cmd: *sdl.SDL_GPUCommandBuffer, frame: *const c.gk_efk_frame, vertices: bool) !void {
        st.stats.upload_bytes = 0;
        try st.ensureResources(manager, frame);
        var copy: ?*sdl.SDL_GPUCopyPass = null;
        errdefer if (copy) |pass| sdl.SDL_EndGPUCopyPass(pass);
        if (vertices and frame.vertex_bytes != 0) {
            if (try st.stream.reserve(st.device, frame.vertex_bytes)) st.gpu_growths += 1;
            const raw = sdl.SDL_MapGPUTransferBuffer(st.device, st.stream.transfer, true) orelse return error.TransferMap;
            @memcpy(@as([*]u8, @ptrCast(raw))[0..frame.vertex_bytes], frame.vertices[0..frame.vertex_bytes]);
            sdl.SDL_UnmapGPUTransferBuffer(st.device, st.stream.transfer);
            copy = sdl.SDL_BeginGPUCopyPass(cmd);
            sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = st.stream.transfer }, &.{ .buffer = st.stream.buffer, .size = frame.vertex_bytes }, true);
            st.stats.upload_bytes += frame.vertex_bytes;
        }
        for (frame.draws[0..frame.draw_count]) |*d| {
            if (d.model == 0) continue;
            if (d.shader == c.GK_EFK_SHADER_GPU_PARTICLES) {
                for (d.storage) |buffer| try st.ensureBuffer(&copy, cmd, buffer);
            }
            for ([_]struct { id: u64, data: ?*const anyopaque, bytes: u32, usage: u32 }{
                .{ .id = d.vertex_id, .data = d.vertex_data, .bytes = d.vertex_bytes, .usage = sdl.SDL_GPU_BUFFERUSAGE_VERTEX },
                .{ .id = d.index_id, .data = d.index_data, .bytes = d.index_bytes, .usage = sdl.SDL_GPU_BUFFERUSAGE_INDEX },
            }) |part| {
                if (st.models.contains(part.id) or part.bytes == 0) continue;
                if (copy == null) copy = sdl.SDL_BeginGPUCopyPass(cmd);
                try st.uploadModelBuffer(copy.?, part.id, part.data.?, part.bytes, part.usage);
            }
        }
        if (copy) |pass| sdl.SDL_EndGPUCopyPass(pass);
        copy = null;
        st.frame = frame.*;
        st.stats.draws = frame.draw_count;
        st.stats.model_buffers = st.models.count();
        st.stats.growths = frame.growths + st.gpu_growths;
    }

    fn uploadModelBuffer(st: *State, copy: *sdl.SDL_GPUCopyPass, id: u64, data: *const anyopaque, bytes: u32, usage: u32) !void {
        try st.models.ensureUnusedCapacity(st.allocator, 1);
        try st.fresh.ensureUnusedCapacity(st.allocator, 1);
        const buffer = sdl.SDL_CreateGPUBuffer(st.device, &.{ .usage = usage, .size = bytes }) orelse return error.BufferCreation;
        errdefer sdl.SDL_ReleaseGPUBuffer(st.device, buffer);
        const transfer = sdl.SDL_CreateGPUTransferBuffer(st.device, &.{ .usage = sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = bytes }) orelse return error.TransferCreation;
        defer sdl.SDL_ReleaseGPUTransferBuffer(st.device, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(st.device, transfer, false) orelse return error.TransferMap;
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes], @as([*]const u8, @ptrCast(data))[0..bytes]);
        sdl.SDL_UnmapGPUTransferBuffer(st.device, transfer);
        sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = transfer }, &.{ .buffer = buffer, .size = bytes }, false);
        st.models.putAssumeCapacity(id, buffer);
        st.fresh.appendAssumeCapacity(id);
        st.stats.upload_bytes += bytes;
    }

    /// Makes the storage buffer resident: GPU buffers for compute and vertex reads, zeroed or filled with its initial data.
    fn ensureBuffer(st: *State, copy: *?*sdl.SDL_GPUCopyPass, cmd: *sdl.SDL_GPUCommandBuffer, ref: c.gk_efk_buffer) !void {
        if (ref.bytes == 0 or st.models.contains(ref.id)) return;
        try st.models.ensureUnusedCapacity(st.allocator, 1);
        try st.fresh.ensureUnusedCapacity(st.allocator, 1);
        const usage = sdl.SDL_GPU_BUFFERUSAGE_COMPUTE_STORAGE_READ | sdl.SDL_GPU_BUFFERUSAGE_COMPUTE_STORAGE_WRITE | sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ;
        const buffer = sdl.SDL_CreateGPUBuffer(st.device, &.{ .usage = usage, .size = ref.bytes }) orelse return error.BufferCreation;
        errdefer sdl.SDL_ReleaseGPUBuffer(st.device, buffer);
        const transfer = sdl.SDL_CreateGPUTransferBuffer(st.device, &.{ .usage = sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, .size = ref.bytes }) orelse return error.TransferCreation;
        defer sdl.SDL_ReleaseGPUTransferBuffer(st.device, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(st.device, transfer, false) orelse return error.TransferMap;
        const bytes = @as([*]u8, @ptrCast(raw))[0..ref.bytes];
        if (ref.data) |data| @memcpy(bytes, @as([*]const u8, @ptrCast(data))[0..ref.bytes]) else @memset(bytes, 0);
        sdl.SDL_UnmapGPUTransferBuffer(st.device, transfer);
        if (copy.* == null) copy.* = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(copy.*, &.{ .transfer_buffer = transfer }, &.{ .buffer = buffer, .size = ref.bytes }, false);
        st.models.putAssumeCapacity(ref.id, buffer);
        st.fresh.appendAssumeCapacity(ref.id);
        st.stats.upload_bytes += ref.bytes;
    }

    /// Creates the data textures (GPU particle noise and gradients) the compute steps of `frame` sample, empty. Runs
    /// before the frame's command buffer exists, because creating a texture is not done while one is being recorded
    /// (`Manager.reserve`); `uploadDataTexture` fills them inside it.
    pub fn createDataTextures(st: *State, frame: *const c.gk_efk_compute_frame) !void {
        const ops = frame.ops[0..frame.count];
        for (ops) |*op| {
            for (op.textures) |ref| {
                if (ref.kind != c.GK_EFK_TEXTURE_DATA or ref.data == null or st.data_textures.contains(ref.id)) continue;
                try st.data_textures.ensureUnusedCapacity(st.allocator, 1);
                try st.awaiting.ensureUnusedCapacity(st.allocator, 1);
                const texture = try st.drawer.device.texture(.{
                    .type = if (ref.dimension == 3) sdl.SDL_GPU_TEXTURETYPE_3D else sdl.SDL_GPU_TEXTURETYPE_2D,
                    .format = rgba,
                    .usage = sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER,
                    .width = ref.width,
                    .height = ref.height,
                    .layer_count_or_depth = ref.depth,
                    .num_levels = 1,
                });
                st.data_textures.putAssumeCapacity(ref.id, texture);
                st.awaiting.appendAssumeCapacity(ref.id);
            }
        }
    }

    fn uploadDataTexture(st: *State, copy: *?*sdl.SDL_GPUCopyPass, cmd: *sdl.SDL_GPUCommandBuffer, ref: c.gk_efk_texref) !void {
        if (ref.kind != c.GK_EFK_TEXTURE_DATA) return;
        const waiting = std.mem.indexOfScalar(u64, st.awaiting.items, ref.id) orelse return;
        const texture = st.data_textures.get(ref.id) orelse {
            _ = st.awaiting.swapRemove(waiting);
            return;
        };
        const bytes: u32 = ref.width * ref.height * ref.depth * 4;
        const data = ref.data orelse return;
        try st.fresh.ensureUnusedCapacity(st.allocator, 1);
        const transfer = try st.drawer.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(st.device, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(st.device, transfer, false) orelse return error.TransferMap;
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes], @as([*]const u8, @ptrCast(data))[0..bytes]);
        sdl.SDL_UnmapGPUTransferBuffer(st.device, transfer);
        if (copy.* == null) copy.* = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUTexture(copy.*, &.{ .transfer_buffer = transfer }, &.{ .texture = texture, .w = ref.width, .h = ref.height, .d = ref.depth }, false);
        _ = st.awaiting.swapRemove(waiting);
        st.fresh.appendAssumeCapacity(ref.id);
    }

    fn computeTexture(st: *const State, ref: c.gk_efk_texref) *sdl.SDL_GPUTexture {
        return switch (ref.kind) {
            c.GK_EFK_TEXTURE_IMAGE => if (ref.texture) |t| st.imageTexture(t) else st.drawer.resolve(st.white.?.handle),
            c.GK_EFK_TEXTURE_DATA => st.data_textures.get(ref.id) orelse st.drawer.resolve(st.white.?.handle),
            c.GK_EFK_TEXTURE_NORMAL => st.drawer.resolve(st.normal.?.handle),
            else => st.drawer.resolve(st.white.?.handle),
        };
    }

    /// Runs the recorded GPU particle dispatches in compute passes on `cmd`: one pass for each run of the same shader
    /// and read-write buffers (clear, spawn, update), outside any render pass. SDL orders the passes' buffer accesses.
    pub fn runCompute(st: *State, manager: *c.gk_efk_manager, cmd: *sdl.SDL_GPUCommandBuffer, frame: *const c.gk_efk_compute_frame) !void {
        st.stats.dispatches = frame.count;
        if (frame.count == 0) return;
        const ops = frame.ops[0..frame.count];
        var copy: ?*sdl.SDL_GPUCopyPass = null;
        errdefer if (copy) |pass| sdl.SDL_EndGPUCopyPass(pass);
        _ = manager;
        for (ops) |*op| {
            for (op.storage) |buffer| try st.ensureBuffer(&copy, cmd, buffer);
            for (op.textures) |texture| try st.uploadDataTexture(&copy, cmd, texture);
        }
        if (copy) |pass| sdl.SDL_EndGPUCopyPass(pass);
        copy = null;

        var first: usize = 0;
        while (first < ops.len) {
            var end = first + 1;
            while (end < ops.len and ops[end].shader == ops[first].shader and sameReadWrite(&ops[end], &ops[first])) end += 1;
            try st.runGroup(cmd, frame, ops[first..end]);
            first = end;
        }
    }

    /// A compute pass binds its read-write buffers once, so ops can share a pass only when theirs are the same.
    fn sameReadWrite(a: *const c.gk_efk_dispatch, b: *const c.gk_efk_dispatch) bool {
        for (a.storage, b.storage) |x, y| {
            const xid: u64 = if (x.bytes != 0 and x.read_write != 0) x.id else 0;
            const yid: u64 = if (y.bytes != 0 and y.read_write != 0) y.id else 0;
            if (xid != yid) return false;
        }
        return true;
    }

    fn runGroup(st: *State, cmd: *sdl.SDL_GPUCommandBuffer, frame: *const c.gk_efk_compute_frame, ops: []const c.gk_efk_dispatch) !void {
        const shader = ops[0].shader;
        const pipeline_handle = st.compute_pipelines[shader] orelse return error.ComputeUnavailable;
        const sampler_count = shaders.all[shaderIndex(compute_names[shader])].num_samplers;
        var rw: [2]sdl.SDL_GPUStorageBufferReadWriteBinding = undefined;
        var rw_count: u32 = 0;
        for (ops[0].storage) |ref| {
            if (ref.bytes == 0 or ref.read_write == 0) continue;
            rw[rw_count] = .{ .buffer = st.models.get(ref.id) orelse return error.MissingBuffer, .cycle = false };
            rw_count += 1;
        }
        const pass = sdl.SDL_BeginGPUComputePass(cmd, null, 0, &rw, rw_count) orelse return error.GpuComputePass;
        defer sdl.SDL_EndGPUComputePass(pass);
        sdl.SDL_BindGPUComputePipeline(pass, pipeline_handle);
        for (ops) |*op| {
            var samplers: [5]sdl.SDL_GPUTextureSamplerBinding = undefined;
            for (samplers[0..sampler_count], 0..) |*binding, i| {
                const ref = op.textures[i];
                binding.* = .{
                    .texture = st.computeTexture(ref),
                    .sampler = st.samplers[@as(usize, ref.filter) * 3 + @min(ref.wrap, 2)].?,
                };
            }
            std.debug.assert(fitsUniforms(&op.uniform_size));
            if (!fitsUniforms(&op.uniform_size)) continue;
            if (sampler_count != 0) sdl.SDL_BindGPUComputeSamplers(pass, 0, &samplers, sampler_count);
            var ro: [2]?*sdl.SDL_GPUBuffer = undefined;
            var ro_count: u32 = 0;
            for (op.storage) |ref| {
                if (ref.bytes == 0 or ref.read_write != 0) continue;
                ro[ro_count] = st.models.get(ref.id) orelse return error.MissingBuffer;
                ro_count += 1;
            }
            if (ro_count != 0) sdl.SDL_BindGPUComputeStorageBuffers(pass, 0, &ro, ro_count);
            for (0..3) |slot| {
                if (op.uniform_size[slot] != 0) sdl.SDL_PushGPUComputeUniformData(cmd, @intCast(slot), frame.uniforms + op.uniform_offset[slot], op.uniform_size[slot]);
            }
            sdl.SDL_DispatchGPUCompute(pass, op.groups[0], op.groups[1], op.groups[2]);
        }
    }

    const compute_names = [c.GK_EFK_COMPUTE_SHADER_COUNT][]const u8{ "gpu_particles_clear_cs", "gpu_particles_spawn_cs", "gpu_particles_update_cs" };

    /// Replays one layer of the last prepared frame inside `pass`, which belongs to `cmd`. Returns the number of draws.
    pub fn draw(st: *State, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5) !u32 {
        const frame = &st.frame;
        var count: u32 = 0;
        var bound_pipeline: ?*sdl.SDL_GPUGraphicsPipeline = null;
        // The depth of the frame's scene with soft particles (null: the fade is off for every draw).
        const depth = st.drawer.softDepth();
        for (frame.draws[0..frame.draw_count]) |*d| {
            if (d.layer != layer) continue;
            const s = spec(d.shader) orelse continue;
            const fits = if (d.shader == c.GK_EFK_SHADER_GPU_PARTICLES) fitsUniforms(&d.gpu_size) else fitsUniforms(&.{ d.vs_size, d.ps_size });
            std.debug.assert(fits);
            if (!fits) continue;
            const pipe = try st.pipeline(d);
            if (bound_pipeline != pipe) {
                sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
                bound_pipeline = pipe;
            }
            if (d.shader == c.GK_EFK_SHADER_GPU_PARTICLES) {
                const particles = st.models.get(d.storage[0].id) orelse continue;
                const trails = st.models.get(d.storage[1].id) orelse continue;
                for (0..3) |slot| {
                    if (d.gpu_size[slot] != 0) sdl.SDL_PushGPUVertexUniformData(cmd, @intCast(slot), frame.uniforms + d.gpu_offset[slot], d.gpu_size[slot]);
                }
                for (0..2) |slot| {
                    if (d.gpu_size[3 + slot] != 0) sdl.SDL_PushGPUFragmentUniformData(cmd, @intCast(slot), frame.uniforms + d.gpu_offset[3 + slot], d.gpu_size[3 + slot]);
                }
                const pools = [2]?*sdl.SDL_GPUBuffer{ particles, trails };
                sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &pools, pools.len);
            } else {
                if (d.vs_size != 0) sdl.SDL_PushGPUVertexUniformData(cmd, 0, frame.uniforms + d.vs_offset, d.vs_size);
                if (d.ps_size != 0) {
                    if (d.soft_offset != 0 and depth == null and d.soft_offset + @sizeOf(f32) <= d.ps_size) {
                        // No scene depth for this frame: push the block with the fade's weight zeroed.
                        var block: [max_uniform_block]u8 = undefined;
                        @memcpy(block[0..d.ps_size], (frame.uniforms + d.ps_offset)[0..d.ps_size]);
                        @memset(block[d.soft_offset..][0..@sizeOf(f32)], 0);
                        sdl.SDL_PushGPUFragmentUniformData(cmd, 1, &block, d.ps_size);
                    } else {
                        sdl.SDL_PushGPUFragmentUniformData(cmd, 1, frame.uniforms + d.ps_offset, d.ps_size);
                    }
                }
            }
            var samplers: [c.GK_EFK_TEXTURE_SLOTS + 1]sdl.SDL_GPUTextureSamplerBinding = undefined;
            const sampler_count = shaders.all[shaderIndex(s.ps)].num_samplers;
            for (samplers[0..sampler_count], 0..) |*binding, i| {
                binding.* = .{ .texture = st.textureFor(d, i, depth), .sampler = st.sampler(d, @min(i, c.GK_EFK_TEXTURE_SLOTS - 1)) };
            }
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &samplers, sampler_count);
            if (d.model == 0) {
                sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = st.stream.buffer, .offset = d.vertex_offset }, 1);
                sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = st.quad_indices }, sdl.SDL_GPU_INDEXELEMENTSIZE_16BIT);
            } else {
                const vertices = st.models.get(d.vertex_id) orelse continue;
                const indices = st.models.get(d.index_id) orelse continue;
                sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = vertices }, 1);
                sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = indices }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
            }
            sdl.SDL_DrawGPUIndexedPrimitives(pass, d.index_count, d.instance_count, 0, 0, 0);
            count += 1;
        }
        return count;
    }
};

/// Effekseer's blend modes as LLGI (its reference backend) sets them for straight, not premultiplied, alpha:
/// source RGB scaled by source alpha, destination alpha kept as a maximum.
fn blendState(blend: u32) sdl.SDL_GPUColorTargetBlendState {
    const one = sdl.SDL_GPU_BLENDFACTOR_ONE;
    const zero = sdl.SDL_GPU_BLENDFACTOR_ZERO;
    const src_alpha = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA;
    const add = sdl.SDL_GPU_BLENDOP_ADD;
    var state: sdl.SDL_GPUColorTargetBlendState = .{
        .enable_blend = true,
        .src_alpha_blendfactor = one,
        .dst_alpha_blendfactor = one,
        .alpha_blend_op = sdl.SDL_GPU_BLENDOP_MAX,
    };
    switch (blend) {
        0 => { // opacity
            state.src_color_blendfactor = one;
            state.dst_color_blendfactor = zero;
            state.color_blend_op = add;
        },
        2 => { // add
            state.src_color_blendfactor = src_alpha;
            state.dst_color_blendfactor = one;
            state.color_blend_op = add;
        },
        3 => { // subtract
            state.src_color_blendfactor = src_alpha;
            state.dst_color_blendfactor = one;
            state.color_blend_op = sdl.SDL_GPU_BLENDOP_REVERSE_SUBTRACT;
            state.src_alpha_blendfactor = zero;
            state.alpha_blend_op = add;
        },
        4 => { // multiply
            state.src_color_blendfactor = zero;
            state.dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_COLOR;
            state.color_blend_op = add;
            state.src_alpha_blendfactor = zero;
            state.alpha_blend_op = add;
        },
        else => { // blend
            state.src_color_blendfactor = src_alpha;
            state.dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
            state.color_blend_op = add;
        },
    }
    return state;
}
