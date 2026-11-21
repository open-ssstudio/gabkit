const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const device_api = @import("device.zig");
const batch = @import("batch.zig");
const Vertex = batch.Vertex;

fn shader(device: device_api.Device, files: [2][]const u8, stage: sdl.SDL_GPUShaderStage, samplers: u32, uniforms: u32, storage: u32) !*sdl.SDL_GPUShader {
    const bytes = files[@intFromBool(device.metal)];
    return sdl.SDL_CreateGPUShader(device.handle, &.{
        .code_size = bytes.len,
        .code = bytes.ptr,
        .entrypoint = if (device.metal) "main0" else "main",
        .format = if (device.metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
        .stage = stage,
        .num_samplers = samplers,
        .num_uniform_buffers = uniforms,
        .num_storage_buffers = storage,
    }) orelse error.ShaderCreation;
}

const sprite_blends = std.enums.values(batch.SpritePipeline);
const straight_slot = sprite_blends.len;

pub const Set = struct {
    sprites: [2][sprite_blends.len + 1]?*sdl.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    /// Vertex-less sprite layers: premultiplied-over, then straight-over.
    instanced: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    /// Vertex-less particle layers, in the same order.
    particles: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    glyph: ?*sdl.SDL_GPUGraphicsPipeline = null,

    pub fn init(device: device_api.Device, format: sdl.SDL_GPUTextureFormat) !Set {
        const vs = try shader(device, .{ host.shaders.vertex[0], host.shaders.vertex[1] }, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const glyph = try shader(device, .{ host.shaders.glyph[0], host.shaders.glyph[1] }, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, glyph);

        const instanced_vs = try shader(device, host.shaders.sprite_instanced, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, instanced_vs);
        const particle_vs = try shader(device, host.shaders.sprite_particle, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 2);
        defer sdl.SDL_ReleaseGPUShader(device.handle, particle_vs);

        var set: Set = .{};
        errdefer set.deinit(device);
        const straight = over(sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA);
        for (
            &set.sprites,
            [_][2][]const u8{ host.shaders.sprite, host.shaders.sprite_array },
            [_][2][]const u8{ host.shaders.sprite_straight, host.shaders.sprite_straight_array },
            [_]bool{ false, true },
        ) |*sprites, shared_files, straight_files, array| {
            const fs = try shader(device, shared_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            const raw = try shader(device, straight_files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, raw);
            for (sprite_blends) |blend| {
                sprites[@backingInt(blend)] = try create(device, vs, if (blend == .alpha) fs else raw, format, blendState(blend), true);
            }
            sprites[straight_slot] = try create(device, vs, raw, format, straight, true);
            if (array) {
                set.instanced[0] = try create(device, instanced_vs, fs, format, blendState(.alpha), false);
                set.instanced[1] = try create(device, instanced_vs, raw, format, straight, false);
                set.particles[0] = try create(device, particle_vs, fs, format, blendState(.alpha), false);
                set.particles[1] = try create(device, particle_vs, raw, format, straight, false);
            }
        }
        set.glyph = try create(device, vs, glyph, format, straight, true);
        return set;
    }

    pub fn deinit(set: Set, device: device_api.Device) void {
        for (set.sprites) |sprites| {
            for (sprites) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        }
        for (set.instanced) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        for (set.particles) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        if (set.glyph) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
    }

    pub fn bindAll(set: Set, pass: *sdl.SDL_GPURenderPass) void {
        for (set.sprites) |sprites| {
            for (sprites) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        }
        for (set.instanced) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        for (set.particles) |p| if (p) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
        if (set.glyph) |handle| sdl.SDL_BindGPUGraphicsPipeline(pass, handle);
    }

    pub fn forRun(set: Set, run: batch.Run) *sdl.SDL_GPUGraphicsPipeline {
        if (run.particles) return set.particles[@intFromBool(run.straight_only)].?;
        if (run.instanced) return set.instanced[@intFromBool(run.straight_only)].?;
        return switch (run.sample) {
            .glyph_linear, .glyph_point => set.glyph.?,
            .sprite_linear, .sprite_point, .sprite_mip_point, .sprite_mip_linear => set.sprites[@intFromBool(run.array)][if (run.straight_only) straight_slot else @backingInt(run.sprite_pipeline)].?,
        };
    }
};

fn create(device: device_api.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: sdl.SDL_GPUColorTargetBlendState, vertex_input: bool) !*sdl.SDL_GPUGraphicsPipeline {
    const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Vertex),
        .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX,
    }};
    const glyph = @offsetOf(Vertex, "glyph");
    const attrs = [_]sdl.SDL_GPUVertexAttribute{
        .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "xy") },
        .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "uv") },
        .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(Vertex, "tint") },
        .{ .location = 3, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = glyph + @offsetOf(batch.GlyphStyle, "mode") },
        .{ .location = 7, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UINT, .offset = glyph },
        .{ .location = 4, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 16 },
        .{ .location = 5, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 32 },
        .{ .location = 6, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(Vertex, "glyph") + 48 },
    };
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format, .blend_state = blend }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .vertex_input_state = if (!vertex_input) .{} else .{
            .vertex_buffer_descriptions = &streams,
            .num_vertex_buffers = streams.len,
            .vertex_attributes = &attrs,
            .num_vertex_attributes = attrs.len,
        },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.PipelineCreation;
}

fn blendState(blend: batch.SpritePipeline) sdl.SDL_GPUColorTargetBlendState {
    const one = sdl.SDL_GPU_BLENDFACTOR_ONE;
    return switch (blend) {
        .alpha => over(one),
        .replace => .{},
        .reverse_subtract => .{
            .enable_blend = true,
            .src_color_blendfactor = one,
            .dst_color_blendfactor = one,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_REVERSE_SUBTRACT,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
            .dst_alpha_blendfactor = one,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        },
        .red_only, .green_only, .blue_only => .{
            .enable_color_write_mask = true,
            .color_write_mask = switch (blend) {
                .red_only => sdl.SDL_GPU_COLORCOMPONENT_R,
                .green_only => sdl.SDL_GPU_COLORCOMPONENT_G,
                .blue_only => sdl.SDL_GPU_COLORCOMPONENT_B,
                else => unreachable,
            },
        },
    };
}

fn over(src: sdl.SDL_GPUBlendFactor) sdl.SDL_GPUColorTargetBlendState {
    const inv_alpha = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA;
    return .{
        .enable_blend = true,
        .src_color_blendfactor = src,
        .dst_color_blendfactor = inv_alpha,
        .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
        .dst_alpha_blendfactor = inv_alpha,
        .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
    };
}
