//! Editor-only 3D grid and transform gizmos, drawn through the public scene-effect hook.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const hooks = gpu.hooks3d;
const sdl = host.sdl;
const Vec3 = host.scene3d.Vec3;

const vertex_shader = .{
    @embedFile("shaders/line.vert.spv"),
    @embedFile("shaders/line.vert.msl"),
};
const fragment_shader = .{
    @embedFile("shaders/line.frag.spv"),
    @embedFile("shaders/line.frag.msl"),
};

pub const Line = struct {
    a: Vec3,
    b: Vec3,
    color: [4]f32,
};

pub const OverlaySettings = struct {
    grid: []const Line = &.{},
    handles: []const Line = &.{},
};

const Header = struct {
    grid_count: u32,
    handle_count: u32,
    reserved: [2]u32,
};

const Uniform = extern struct {
    view_proj: [16]f32,
    a: [4]f32,
    b: [4]f32,
    viewport: [4]f32,
    color: [4]f32,
    line: [4]f32,
};

comptime {
    if (@sizeOf(Header) != 16) @compileError("overlay payload header must remain 16 bytes");
    if (@sizeOf(Line) != 40) @compileError("overlay line payload layout changed");
    if (@sizeOf(Uniform) != 144) @compileError("overlay uniform layout must match line.vert");
}

pub const Overlay = struct {
    pub const Settings = OverlaySettings;

    pipes: [3][2]?*sdl.SDL_GPUGraphicsPipeline = @splat(@splat(null)),
    built: [3]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    device: ?*sdl.SDL_GPUDevice = null,

    pub fn effect(self: *Overlay, settings: *const Settings) gpu.SceneEffect3d {
        return .{
            .owner = self,
            .settings = settings,
            .tag = gpu.hooks3d.typeTag(Settings),
            .vtable = gpu.hook.vtableOf(hooks.VTable, Overlay),
        };
    }

    pub fn ensure(self: *Overlay, params: *const hooks.EnsureParams) gpu.hook.Error!void {
        if (self.device) |old| {
            if (old != params.device.handle) return error.EffectUnavailable;
        } else self.device = params.device.handle;

        var needs_pipelines = false;
        for (params.formats, 0..) |format, slot| {
            needs_pipelines = needs_pipelines or (format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and self.built[slot] != format);
        }
        if (!needs_pipelines) return;

        const vs = try gpu.hooks3d.shader(params.device, vertex_shader, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(params.device.handle, vs);
        const fs = try gpu.hooks3d.shader(params.device, fragment_shader, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(params.device.handle, fs);

        for (params.formats, 0..) |format, slot| {
            if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or self.built[slot] == format) continue;
            const depth_pipe = try createPipeline(params.device, vs, fs, format, true);
            const top_pipe = createPipeline(params.device, vs, fs, format, false) catch |err| {
                sdl.SDL_ReleaseGPUGraphicsPipeline(params.device.handle, depth_pipe);
                return err;
            };
            const made: [2]?*sdl.SDL_GPUGraphicsPipeline = .{ depth_pipe, top_pipe };
            for (self.pipes[slot]) |old_pipe| if (old_pipe) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(params.device.handle, p);
            self.pipes[slot] = made;
            self.built[slot] = format;
        }
    }

    pub fn accept(_: *Overlay, settings: *const Settings, _: *const hooks.SceneParams, out: gpu.hook.PayloadWriter) gpu.hook.AcceptError!?hooks.Needs {
        if (settings.grid.len == 0 and settings.handles.len == 0) return null;
        const grid_count = std.math.cast(u32, settings.grid.len) orelse return error.OutOfMemory;
        const handle_count = std.math.cast(u32, settings.handles.len) orelse return error.OutOfMemory;
        if (handle_count > std.math.maxInt(u32) - grid_count) return error.OutOfMemory;
        try out.put(Header{ .grid_count = grid_count, .handle_count = handle_count, .reserved = .{ 0, 0 } });
        for (settings.grid) |line| try out.put(line);
        for (settings.handles) |line| try out.put(line);
        return .{};
    }

    pub fn draw(_: *Overlay, _: []align(16) const u8, _: *const hooks.PassParams) void {}

    pub fn draw_in_pass(self: *Overlay, payload: []align(16) const u8, params: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const header = gpu.hook.payloadAs(Header, payload);
        if (header.grid_count == 0 and header.handle_count == 0) return;
        const slot = params.format_slot;
        if (slot >= self.built.len) return;
        if (self.built[slot] != params.format) return;

        if (header.grid_count > 0) {
            const pipe = self.pipes[slot][0] orelse return;
            drawLines(pipe, payload, header, params, pass, false);
        }
        if (header.handle_count > 0) {
            const pipe = self.pipes[slot][1] orelse return;
            drawLines(pipe, payload, header, params, pass, true);
        }
    }

    pub fn deinit(self: *Overlay) void {
        const device = self.device orelse return;
        for (&self.pipes) |*pair| for (pair) |*pipe| {
            if (pipe.*) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(device, p);
            pipe.* = null;
        };
        self.built = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
        self.device = null;
    }
};

fn createPipeline(device: hooks.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, depth_test: bool) !*sdl.SDL_GPUGraphicsPipeline {
    gpu.hooks3d.Guard.pipelineCreation();
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{
        .format = format,
        .blend_state = .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
        },
    }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .depth_stencil_state = .{
            .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER_OR_EQUAL,
            .enable_depth_test = depth_test,
            .enable_depth_write = false,
        },
        .target_info = .{
            .color_target_descriptions = &color,
            .num_color_targets = color.len,
            .depth_stencil_format = gpu.hooks3d.depth_format,
            .has_depth_stencil_target = true,
        },
    }) orelse error.PipelineCreation;
}

fn drawLines(pipe: *sdl.SDL_GPUGraphicsPipeline, payload: []align(16) const u8, header: *const Header, params: *const hooks.PassParams, pass: *sdl.SDL_GPURenderPass, handles: bool) void {
    const first = if (handles) header.grid_count else 0;
    const count = if (handles) header.handle_count else header.grid_count;
    sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
    const viewport: [4]f32 = .{ @floatFromInt(params.box[0]), @floatFromInt(params.box[1]), @floatFromInt(params.box[2]), @floatFromInt(params.box[3]) };
    for (first..first + count) |index| {
        const line = readLine(payload, @intCast(index));
        if (!(line.color[3] > 0)) continue;
        const uniform: Uniform = .{
            .view_proj = params.view_proj,
            .a = .{ line.a.x, line.a.y, line.a.z, 0 },
            .b = .{ line.b.x, line.b.y, line.b.z, 0 },
            .viewport = viewport,
            .color = line.color,
            .line = .{ if (handles) 2.6 else 1.2, 0, 0, 0 },
        };
        sdl.SDL_PushGPUVertexUniformData(params.cmd, 0, &uniform, @sizeOf(Uniform));
        sdl.SDL_DrawGPUPrimitives(pass, 6, 1, 0, 0);
    }
}

fn readLine(payload: []align(16) const u8, index: usize) Line {
    const line_stride = std.mem.alignForward(usize, @sizeOf(Line), 16);
    const offset = @sizeOf(Header) + index * line_stride;
    const ptr: *align(16) const Line = @ptrCast(@alignCast(payload.ptr + offset));
    return ptr.*;
}

const ClipPoint = [4]f32;
const ClippedSegment = struct { a: ClipPoint, b: ClipPoint };

fn clipPositiveW(a_in: ClipPoint, b_in: ClipPoint, epsilon: f32) ?ClippedSegment {
    if (a_in[3] <= epsilon and b_in[3] <= epsilon) return null;
    var a = a_in;
    var b = b_in;
    if (a[3] <= epsilon) {
        const t = (epsilon - a[3]) / (b[3] - a[3]);
        for (&a, b) |*component, other| component.* += (other - component.*) * t;
        a[3] = epsilon;
    }
    if (b[3] <= epsilon) {
        const t = (epsilon - b[3]) / (a[3] - b[3]);
        for (&b, a) |*component, other| component.* += (other - component.*) * t;
        b[3] = epsilon;
    }
    return .{ .a = a, .b = b };
}

test "line clip math trims one endpoint before perspective division" {
    const epsilon: f32 = 0.001;
    const behind = clipPositiveW(.{ -1, 0, 0, -1 }, .{ 3, 2, 4, 3 }, epsilon).?;
    try std.testing.expectApproxEqAbs(epsilon, behind.a[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), behind.a[0], 0.002);
    try std.testing.expectEqual(@as(f32, 3), behind.b[3]);

    const reversed = clipPositiveW(.{ 3, 2, 4, 3 }, .{ -1, 0, 0, -1 }, epsilon).?;
    try std.testing.expectApproxEqAbs(epsilon, reversed.b[3], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), reversed.b[0], 0.002);
    const distant = clipPositiveW(.{ 0, 0, 0, -100000 }, .{ 0, 0, 0, 1 }, epsilon).?;
    try std.testing.expectEqual(epsilon, distant.a[3]);
    try std.testing.expect(clipPositiveW(.{ 0, 0, 0, -1 }, .{ 0, 0, 0, epsilon }, epsilon) == null);
}

test "overlay line payload preserves grouped grid and handle lines" {
    const allocator = std.testing.allocator;
    var bytes: std.ArrayListAligned(u8, .@"16") = .empty;
    defer bytes.deinit(allocator);
    const expected = [_]Line{
        .{ .a = Vec3.zero, .b = Vec3.unit_x, .color = .{ 0.2, 0.3, 0.4, 0.5 } },
        .{ .a = Vec3.unit_y, .b = Vec3.unit_z, .color = .{ 1, 0, 0, 1 } },
    };
    const writer: gpu.hook.PayloadWriter = .{ .list = &bytes, .a = allocator };
    const settings: Overlay.Settings = .{ .grid = expected[0..1], .handles = expected[1..] };
    var overlay: Overlay = .{};
    const needs = try overlay.accept(&settings, undefined, writer);
    try std.testing.expect(needs != null);
    const payload = bytes.items;
    const header = gpu.hook.payloadAs(Header, @alignCast(payload));
    try std.testing.expectEqual(@as(u32, 1), header.grid_count);
    try std.testing.expectEqual(@as(u32, 1), header.handle_count);
    try std.testing.expectEqual(expected[0], readLine(@alignCast(payload), 0));
    try std.testing.expectEqual(expected[1], readLine(@alignCast(payload), 1));
}
