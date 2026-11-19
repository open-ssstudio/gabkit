const host = @import("../../root.zig");
const sdl = host.sdl;
const device_api = @import("device.zig");
const Vertex = @import("batch.zig").Vertex;

fn shader(device: device_api.Device, files: [2][]const u8, stage: sdl.SDL_GPUShaderStage, samplers: u32, uniforms: u32) !*sdl.SDL_GPUShader {
    const bytes = files[@intFromBool(device.metal)];
    return sdl.SDL_CreateGPUShader(device.handle, &.{
        .code_size = bytes.len,
        .code = bytes.ptr,
        .entrypoint = if (device.metal) "main0" else "main",
        .format = if (device.metal) sdl.SDL_GPU_SHADERFORMAT_MSL else sdl.SDL_GPU_SHADERFORMAT_SPIRV,
        .stage = stage,
        .num_samplers = samplers,
        .num_uniform_buffers = uniforms,
    }) orelse error.ShaderCreation;
}

pub fn create(device: device_api.Device, glyph: bool, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
    const vs = try shader(device, .{ host.shaders.vertex[0], host.shaders.vertex[1] }, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1);
    defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
    const files = if (glyph)
        [2][]const u8{ host.shaders.glyph[0], host.shaders.glyph[1] }
    else
        [2][]const u8{ host.shaders.sprite[0], host.shaders.sprite[1] };
    const fs = try shader(device, files, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0);
    defer sdl.SDL_ReleaseGPUShader(device.handle, fs);

    const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Vertex),
        .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX,
    }};
    const attrs = [_]sdl.SDL_GPUVertexAttribute{
        .{ .location = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "xy") },
        .{ .location = 1, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, .offset = @offsetOf(Vertex, "uv") },
        .{ .location = 2, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_UBYTE4_NORM, .offset = @offsetOf(Vertex, "tint") },
        .{ .location = 3, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") },
        .{ .location = 4, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 16 },
        .{ .location = 5, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = @offsetOf(Vertex, "glyph") + 32 },
        .{ .location = 6, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, .offset = @offsetOf(Vertex, "glyph") + 48 },
    };
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{
        .format = format,
        .blend_state = .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        },
    }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .enable_depth_clip = true },
        .vertex_input_state = .{
            .vertex_buffer_descriptions = &streams,
            .num_vertex_buffers = streams.len,
            .vertex_attributes = &attrs,
            .num_vertex_attributes = attrs.len,
        },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.PipelineCreation;
}
