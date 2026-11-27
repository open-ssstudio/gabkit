//! Effekseer's shaders against SDL GPU's resource layout: the SPIR-V bindings and MSL buffer indices must
//! match the counts in `efk/shaders.zig`, and every shader must create on the host's Vulkan device.
const std = @import("std");
const host = @import("../root.zig");
const sdl = host.sdl;
const efk = @import("../src/efk/shaders.zig");

const Kind = enum { ubo, sampler, ssbo };

const Id = struct {
    set: ?u32 = null,
    binding: ?u32 = null,
    buffer_block: bool = false,
    pointee: u32 = 0,
    storage: u32 = 0,
    variable: bool = false,
};

fn word(bytes: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
}

fn expectSpirvLayout(shader: efk.Shader) !void {
    const gpa = std.testing.allocator;
    const bytes = shader.spirv;
    try std.testing.expectEqual(@as(u32, 0x07230203), word(bytes, 0));
    const ids = try gpa.alloc(Id, word(bytes, 3));
    defer gpa.free(ids);
    @memset(ids, .{});
    var i: usize = 5;
    while (i < bytes.len / 4) {
        const head = word(bytes, i);
        const len = head >> 16;
        try std.testing.expect(len > 0);
        switch (head & 0xffff) {
            71 => { // OpDecorate
                const target = &ids[word(bytes, i + 1)];
                switch (word(bytes, i + 2)) {
                    3 => target.buffer_block = true,
                    33 => target.binding = word(bytes, i + 3),
                    34 => target.set = word(bytes, i + 3),
                    else => {},
                }
            },
            32 => ids[word(bytes, i + 1)].pointee = word(bytes, i + 3), // OpTypePointer
            59 => { // OpVariable
                const variable = &ids[word(bytes, i + 2)];
                variable.variable = true;
                variable.pointee = ids[word(bytes, i + 1)].pointee;
                variable.storage = word(bytes, i + 3);
            },
            else => {},
        }
        i += len;
    }

    const stage_sets: [2]u32 = switch (shader.stage) {
        .vertex => .{ 1, 0 }, // uniform set, sampler set
        .fragment => .{ 3, 2 },
        .compute => .{ 2, 0 },
    };
    var ubos: u32 = 0;
    var samplers: u32 = 0;
    var ro: u32 = 0;
    var rw: u32 = 0;
    for (ids) |id| {
        if (!id.variable or id.binding == null) continue;
        const set, const binding = .{ id.set.?, id.binding.? };
        const kind: Kind = switch (id.storage) {
            0 => .sampler,
            2 => if (ids[id.pointee].buffer_block) .ssbo else .ubo,
            12 => .ssbo,
            else => return error.UnexpectedStorageClass,
        };
        switch (kind) {
            .ubo => {
                try std.testing.expectEqual(stage_sets[0], set);
                try std.testing.expect(binding < shader.num_uniform_buffers);
                ubos = @max(ubos, binding + 1);
            },
            .sampler => {
                try std.testing.expectEqual(stage_sets[1], set);
                try std.testing.expect(binding < shader.num_samplers);
                samplers = @max(samplers, binding + 1);
            },
            .ssbo => if (shader.stage == .compute and set == 1) {
                try std.testing.expect(binding < shader.num_readwrite_storage_buffers);
                rw += 1;
            } else {
                // Vertex and read-only compute storage: set 0, after the sampled textures.
                try std.testing.expect(shader.stage != .fragment);
                try std.testing.expectEqual(@as(u32, 0), set);
                try std.testing.expect(binding >= shader.num_samplers and binding < shader.num_samplers + shader.num_storage_buffers);
                ro += 1;
            },
        }
    }
    try std.testing.expectEqual(shader.num_uniform_buffers, ubos);
    try std.testing.expectEqual(shader.num_samplers, samplers);
    try std.testing.expectEqual(shader.num_storage_buffers, ro);
    try std.testing.expectEqual(shader.num_readwrite_storage_buffers, rw);
}

/// Every `[[tag(N)]]` index in the MSL.
fn mslIndices(msl: []const u8, comptime tag: []const u8) !u64 {
    var mask: u64 = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, msl, at, "[[" ++ tag ++ "(")) |found| {
        const digits = msl[found + tag.len + 3 ..];
        const end = std.mem.indexOfScalar(u8, digits, ')') orelse return error.BadMsl;
        const n = try std.fmt.parseInt(u6, digits[0..end], 10);
        try std.testing.expect(mask & (@as(u64, 1) << n) == 0); // one resource per index
        mask |= @as(u64, 1) << n;
        at = found + 1;
    }
    return mask;
}

fn expectMslLayout(shader: efk.Shader, glsl: []const u8) !void {
    const storage = shader.num_storage_buffers + shader.num_readwrite_storage_buffers;
    const first_storage = shader.num_uniform_buffers;
    const buffers = try mslIndices(shader.msl, "buffer");
    // Uniforms occupy [0, U), storage buffers [U, U + storage); nothing else.
    const storage_mask = ((@as(u64, 1) << @intCast(storage)) - 1) << @intCast(first_storage);
    const uniform_mask = (@as(u64, 1) << @intCast(first_storage)) - 1;
    try std.testing.expectEqual(@as(u64, 0), buffers & ~(storage_mask | uniform_mask));
    if (storage > 0) try std.testing.expectEqual(storage_mask, buffers & storage_mask);
    // Read-only storage buffers precede read-write ones. spirv-cross does not always emit `const`, so the
    // block name in the MSL parameter is looked up among the source's `readonly buffer` blocks.
    var index = first_storage;
    while (index < first_storage + storage) : (index += 1) {
        var buf: [32]u8 = undefined;
        const marker = try std.fmt.bufPrint(&buf, "[[buffer({d})]]", .{index});
        const at = std.mem.indexOf(u8, shader.msl, marker) orelse return error.MissingStorageBuffer;
        const head = shader.msl[0..at];
        const start = @max(std.mem.lastIndexOf(u8, head, ", ") orelse 0, std.mem.lastIndexOfScalar(u8, head, '(') orelse 0);
        const param = shader.msl[start + 1 .. at];
        const block = std.mem.sliceTo(param[(std.mem.indexOf(u8, param, "device ") orelse return error.BadMsl) + 7 ..], '&');
        var needle: [64]u8 = undefined;
        const read_only = std.mem.indexOf(u8, glsl, try std.fmt.bufPrint(&needle, "readonly buffer {s}\n", .{block})) != null;
        try std.testing.expectEqual(index < first_storage + shader.num_storage_buffers, read_only);
    }
    const sampler_mask = (@as(u64, 1) << @intCast(shader.num_samplers)) - 1;
    try std.testing.expectEqual(@as(u64, 0), try mslIndices(shader.msl, "texture") & ~sampler_mask);
    try std.testing.expectEqual(@as(u64, 0), try mslIndices(shader.msl, "sampler") & ~sampler_mask);
}

test "Effekseer shader table matches the SPIR-V and MSL resource layouts" {
    try std.testing.expectEqual(@as(usize, 23), efk.all.len);
    inline for (efk.all) |shader| {
        errdefer std.debug.print("layout mismatch in {s}\n", .{shader.name});
        const ext = switch (shader.stage) {
            .vertex => ".vert",
            .fragment => ".frag",
            .compute => ".comp",
        };
        try expectSpirvLayout(shader);
        try expectMslLayout(shader, @embedFile("../shaders/effekseer/" ++ shader.name ++ ext));
    }
}

/// Vertex shader and the fragment shader it feeds, as Effekseer's renderer pairs them.
const pairs = [_][2][]const u8{
    .{ "sprite_unlit_vs", "model_unlit_ps" },
    .{ "model_unlit_vs", "model_unlit_ps" },
    .{ "sprite_lit_vs", "model_lit_ps" },
    .{ "model_lit_vs", "model_lit_ps" },
    .{ "sprite_distortion_vs", "model_distortion_ps" },
    .{ "model_distortion_vs", "model_distortion_ps" },
    .{ "ad_sprite_unlit_vs", "ad_model_unlit_ps" },
    .{ "ad_model_unlit_vs", "ad_model_unlit_ps" },
    .{ "ad_sprite_lit_vs", "ad_model_lit_ps" },
    .{ "ad_model_lit_vs", "ad_model_lit_ps" },
    .{ "ad_sprite_distortion_vs", "ad_model_distortion_ps" },
    .{ "ad_model_distortion_vs", "ad_model_distortion_ps" },
    .{ "gpu_particles_render_vs", "gpu_particles_render_ps" },
};

fn indexOf(comptime name: []const u8) usize {
    inline for (efk.all, 0..) |shader, i| if (std.mem.eql(u8, shader.name, name)) return i;
    @compileError("no shader " ++ name);
}

/// One interleaved vertex buffer holding the shader's `in` attributes in location order.
fn vertexAttributes(glsl: []const u8, attrs: []sdl.SDL_GPUVertexAttribute) !struct { count: u32, pitch: u32 } {
    var count: u32 = 0;
    var pitch: u32 = 0;
    var lines = std.mem.splitScalar(u8, glsl, '\n');
    while (lines.next()) |line| {
        const prefix = "layout(location = ";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const close = std.mem.indexOfScalar(u8, line, ')') orelse return error.BadGlsl;
        const rest = line[close + 2 ..];
        if (!std.mem.startsWith(u8, rest, "in ")) continue;
        const kind = std.mem.sliceTo(rest[3..], ' ');
        const format: sdl.SDL_GPUVertexElementFormat, const size: u32 = if (std.mem.eql(u8, kind, "float"))
            .{ sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT, 4 }
        else if (std.mem.eql(u8, kind, "vec2"))
            .{ sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2, 8 }
        else if (std.mem.eql(u8, kind, "vec3"))
            .{ sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT3, 12 }
        else if (std.mem.eql(u8, kind, "vec4"))
            .{ sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, 16 }
        else
            return error.UnexpectedInputType;
        attrs[count] = .{ .location = try std.fmt.parseInt(u32, line[prefix.len..close], 10), .format = format, .offset = pitch };
        count += 1;
        pitch += size;
    }
    return .{ .count = count, .pitch = pitch };
}

fn expectPipeline(device: host.gpu.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, vertex_glsl: []const u8) !void {
    var attrs: [16]sdl.SDL_GPUVertexAttribute = undefined;
    const input = try vertexAttributes(vertex_glsl, &attrs);
    const streams = [_]sdl.SDL_GPUVertexBufferDescription{.{ .slot = 0, .pitch = input.pitch, .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_VERTEX }};
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM }};
    const pipeline = sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .vertex_input_state = .{
            .vertex_buffer_descriptions = &streams,
            .num_vertex_buffers = streams.len,
            .vertex_attributes = &attrs,
            .num_vertex_attributes = input.count,
        },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse return error.PipelineCreation;
    sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, pipeline);
}

test "Effekseer shaders create on the host GPU device" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = host.gpu.Device.init() catch {
        std.debug.print("GPU test skipped: {s}\n", .{sdl.SDL_GetError()});
        return error.SkipZigTest;
    };
    defer device.deinit();
    var modules: [efk.all.len]?*sdl.SDL_GPUShader = @splat(null);
    defer for (modules) |module| if (module) |m| sdl.SDL_ReleaseGPUShader(device.handle, m);
    for (efk.all, &modules) |shader, *module| {
        errdefer std.debug.print("creation failed for {s}: {s}\n", .{ shader.name, sdl.SDL_GetError() });
        if (shader.stage == .compute) {
            const info = shader.computeInfo(device.metal);
            const pipeline = sdl.SDL_CreateGPUComputePipeline(device.handle, &info) orelse return error.ComputePipelineCreation;
            sdl.SDL_ReleaseGPUComputePipeline(device.handle, pipeline);
        } else {
            const info = shader.graphicsInfo(device.metal);
            module.* = sdl.SDL_CreateGPUShader(device.handle, &info) orelse return error.ShaderCreation;
        }
    }
    inline for (pairs) |pair| {
        errdefer std.debug.print("pipeline creation failed for {s} + {s}: {s}\n", .{ pair[0], pair[1], sdl.SDL_GetError() });
        try expectPipeline(device, modules[comptime indexOf(pair[0])].?, modules[comptime indexOf(pair[1])].?, @embedFile("../shaders/effekseer/" ++ pair[0] ++ ".vert"));
    }
}

/// Upper bound of the bytes in each std140 uniform block of a GLSL source, from its declarations: a mat4 is 64 bytes and
/// every other member is counted as a whole 16 byte slot, times its array length.
fn largestUniformBlock(glsl: []const u8) !usize {
    var largest: usize = 0;
    var rest = glsl;
    while (std.mem.indexOf(u8, rest, "std140) uniform ")) |at| {
        const open = std.mem.indexOfScalarPos(u8, rest, at, '{') orelse return error.BadBlock;
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return error.BadBlock;
        var bytes: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, rest[open + 1 .. close], '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t;");
            if (std.mem.startsWith(u8, line, "layout(row_major) ")) line = line["layout(row_major) ".len..];
            if (line.len == 0) continue;
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const kind = words.next().?;
            const name = words.next() orelse return error.BadBlock;
            var count: usize = 1;
            if (std.mem.indexOfScalar(u8, name, '[')) |bracket| {
                count = try std.fmt.parseInt(usize, name[bracket + 1 .. std.mem.indexOfScalar(u8, name, ']').?], 10);
            }
            bytes += count * (if (std.mem.eql(u8, kind, "mat4")) @as(usize, 64) else 16);
        }
        largest = @max(largest, bytes);
        rest = rest[close..];
    }
    return largest;
}

test "every Effekseer uniform block fits the 4096 byte range SDL's Vulkan backend binds" {
    // Effekseer's own model shaders index 40 instances, which makes the advanced block 8480 bytes. The sources here use 18.
    var checked: usize = 0;
    inline for (efk.all) |shader| {
        if (comptime std.mem.endsWith(u8, shader.name, "_vs")) {
            const bytes = try largestUniformBlock(@embedFile("../shaders/effekseer/" ++ shader.name ++ ".vert"));
            errdefer std.debug.print("{s}: a {d} byte uniform block\n", .{ shader.name, bytes });
            try std.testing.expect(bytes <= 4096);
            checked += 1;
        }
    }
    try std.testing.expect(checked >= 12);
    // The advanced model block is the tight one: its instance arrays must be the length the recorder batches by.
    try std.testing.expect(try largestUniformBlock(@embedFile("../shaders/effekseer/ad_model_lit_vs.vert")) > 3500);
}
