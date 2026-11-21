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

fn expectMslLayout(shader: efk.Shader) !void {
    const storage = shader.num_storage_buffers + shader.num_readwrite_storage_buffers;
    const first_storage = shader.num_uniform_buffers;
    const buffers = try mslIndices(shader.msl, "buffer");
    // Uniforms occupy [0, U), storage buffers [U, U + storage); nothing else.
    const storage_mask = ((@as(u64, 1) << @intCast(storage)) - 1) << @intCast(first_storage);
    const uniform_mask = (@as(u64, 1) << @intCast(first_storage)) - 1;
    try std.testing.expectEqual(@as(u64, 0), buffers & ~(storage_mask | uniform_mask));
    if (storage > 0) try std.testing.expectEqual(storage_mask, buffers & storage_mask);
    const sampler_mask = (@as(u64, 1) << @intCast(shader.num_samplers)) - 1;
    try std.testing.expectEqual(@as(u64, 0), try mslIndices(shader.msl, "texture") & ~sampler_mask);
    try std.testing.expectEqual(@as(u64, 0), try mslIndices(shader.msl, "sampler") & ~sampler_mask);
}

test "Effekseer shader table matches the SPIR-V and MSL resource layouts" {
    try std.testing.expectEqual(@as(usize, 23), efk.all.len);
    for (efk.all) |shader| {
        errdefer std.debug.print("layout mismatch in {s}\n", .{shader.name});
        try expectSpirvLayout(shader);
        try expectMslLayout(shader);
    }
}

test "Effekseer shaders create on the host GPU device" {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    var device = host.gpu.Device.init() catch {
        std.debug.print("GPU test skipped: {s}\n", .{sdl.SDL_GetError()});
        return error.SkipZigTest;
    };
    defer device.deinit();
    for (efk.all) |shader| {
        errdefer std.debug.print("creation failed for {s}: {s}\n", .{ shader.name, sdl.SDL_GetError() });
        if (shader.stage == .compute) {
            const info = shader.computeInfo(device.metal);
            const pipeline = sdl.SDL_CreateGPUComputePipeline(device.handle, &info) orelse return error.ComputePipelineCreation;
            sdl.SDL_ReleaseGPUComputePipeline(device.handle, pipeline);
        } else {
            const info = shader.graphicsInfo(device.metal);
            const handle = sdl.SDL_CreateGPUShader(device.handle, &info) orelse return error.ShaderCreation;
            sdl.SDL_ReleaseGPUShader(device.handle, handle);
        }
    }
}
