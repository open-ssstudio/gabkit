const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const ui = host.ui;
const draw = ui.draw;
const atlas = @import("atlas.zig");
const batch = @import("batch.zig");
const pipeline = @import("pipeline.zig");
const dev = @import("device.zig");

pub const Device = dev.Device;
pub const Texture = batch.Texture;
pub const Sprite = batch.Sprite;
pub const World = batch.World;

const max_dimension = std.math.maxInt(i31);

pub const Options = struct {
    max_quads: u32 = 8192,
    upload_bytes: u32 = 8 * 1024 * 1024,
    max_uploads: u16 = 256,
    bitmap: atlas.Size = .{ .layers = 2 },
    sdf: atlas.Size = .{ .layers = 4 },
    linear: bool = false,
    sdf_spread: f32 = 6,
    /// Device pixels per SDF texel when converting source-to-destination size is insufficient.
    sdf_scale_override: ?f32 = null,
};

pub const Text = struct {
    engine: ui.text_api.Engine,
    uploads: []const ui.text_api.Upload,
    /// Device pixels per canvas pixel. Draw commands carry outline width in canvas pixels.
    canvas_scale: f32 = 1,
};

pub const Frame = struct {
    below_ui: []const World = &.{},
    ui_commands: []const draw.Command = &.{},
    ui_textures: []const ?Texture = &.{},
    above_ui: []const World = &.{},
    text: ?Text = null,
    clear: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
};

const Slot = struct {
    staging: ?*sdl.SDL_GPUTransferBuffer = null,
    vertices: ?*sdl.SDL_GPUBuffer = null,
    fence: ?*sdl.SDL_GPUFence = null,

    fn wait(slot: *Slot, device: Device) !void {
        if (slot.fence) |fence| {
            if (!sdl.SDL_WaitForGPUFences(device.handle, true, &[_]?*sdl.SDL_GPUFence{fence}, 1))
                return error.GpuWait;
            sdl.SDL_ReleaseGPUFence(device.handle, fence);
            slot.fence = null;
        }
    }
};

pub const Stats = struct { quads: usize, draws: usize };

pub const Drawer = struct {
    device: Device,
    allocator: std.mem.Allocator,
    options: Options,
    batch: batch.Batch,
    arrays: [2]atlas.Array,
    regions: []atlas.Region,
    staging_bytes: u32,
    slots: [3]Slot = @splat(.{}),
    next_slot: usize = 0,
    index: ?*sdl.SDL_GPUBuffer = null,
    pipelines: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    samplers: [2]?*sdl.SDL_GPUSampler = @splat(null),
    solid: ?Texture = null,

    pub fn init(a: std.mem.Allocator, device: Device, options: Options) !Drawer {
        if (options.max_quads == 0 or !std.math.isFinite(options.sdf_spread) or options.sdf_spread <= 0)
            return error.InvalidDrawerOptions;
        if (options.sdf_scale_override) |scale|
            if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidDrawerOptions;
        const vertex_bytes = try std.math.mul(u32, options.max_quads, 4 * @sizeOf(batch.Vertex));
        const staging_bytes = try std.math.add(u32, vertex_bytes, options.upload_bytes);
        var drawer: Drawer = allocate: {
            const geometry = try batch.Batch.init(a, options.max_quads);
            errdefer geometry.deinit(a);
            const bitmap = try atlas.Array.init(a, options.bitmap);
            errdefer a.free(bitmap.pages);
            const sdf = try atlas.Array.init(a, options.sdf);
            errdefer a.free(sdf.pages);
            const regions = try a.alloc(atlas.Region, options.max_uploads);
            break :allocate .{
                .device = device,
                .allocator = a,
                .options = options,
                .batch = geometry,
                .arrays = .{ bitmap, sdf },
                .regions = regions,
                .staging_bytes = staging_bytes,
            };
        };
        errdefer drawer.deinit();
        for (&drawer.slots) |*slot| {
            slot.staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, staging_bytes);
            slot.vertices = try buffer(device, sdl.SDL_GPU_BUFFERUSAGE_VERTEX, vertex_bytes);
        }
        drawer.index = try drawer.makeIndices();
        drawer.pipelines[0] = try pipeline.create(device, false);
        drawer.pipelines[1] = try pipeline.create(device, true);
        for (&drawer.samplers, 0..) |*out, i| {
            const filter: sdl.SDL_GPUFilter = if (i == 0) sdl.SDL_GPU_FILTER_NEAREST else sdl.SDL_GPU_FILTER_LINEAR;
            out.* = sdl.SDL_CreateGPUSampler(device.handle, &.{
                .min_filter = filter,
                .mag_filter = filter,
                .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
                .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            }) orelse return error.SamplerCreation;
        }
        drawer.solid = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
        return drawer;
    }

    pub fn deinit(drawer: *Drawer) void {
        const gpu = drawer.device.handle;
        for (&drawer.slots) |*slot| {
            if (slot.fence) |fence| sdl.SDL_ReleaseGPUFence(gpu, fence);
            if (slot.staging) |staging| sdl.SDL_ReleaseGPUTransferBuffer(gpu, staging);
            if (slot.vertices) |vertices| sdl.SDL_ReleaseGPUBuffer(gpu, vertices);
        }
        if (drawer.index) |index| sdl.SDL_ReleaseGPUBuffer(gpu, index);
        if (drawer.solid) |solid| drawer.releaseTexture(solid);
        for (drawer.pipelines) |p| if (p) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(gpu, handle);
        for (drawer.samplers) |s| if (s) |handle| sdl.SDL_ReleaseGPUSampler(gpu, handle);
        for (drawer.arrays) |array| {
            if (array.handle) |handle| sdl.SDL_ReleaseGPUTexture(gpu, handle);
            drawer.allocator.free(array.pages);
        }
        drawer.allocator.free(drawer.regions);
        drawer.batch.deinit(drawer.allocator);
    }

    pub fn wait(drawer: *Drawer) !void {
        for (&drawer.slots) |*slot| try slot.wait(drawer.device);
    }

    pub fn loadPng(drawer: *Drawer, png: []const u8) !Texture {
        const stream = sdl.SDL_IOFromConstMem(png.ptr, png.len) orelse return error.PngStream;
        const surface = sdl.SDL_LoadPNG_IO(stream, true) orelse return error.PngDecode;
        defer sdl.SDL_DestroySurface(surface);
        const rgba = sdl.SDL_ConvertSurface(surface, sdl.SDL_PIXELFORMAT_RGBA32) orelse return error.PngConvert;
        defer sdl.SDL_DestroySurface(rgba);
        if (rgba[0].w <= 0 or rgba[0].h <= 0 or rgba[0].pitch <= 0) return error.InvalidTextureSize;
        const w: u32 = @intCast(rgba[0].w);
        const h: u32 = @intCast(rgba[0].h);
        const pitch: u32 = @intCast(rgba[0].pitch);
        const pixels: [*]const u8 = @ptrCast(rgba[0].pixels orelse return error.PngConvert);
        return drawer.loadRgba(pixels[0 .. @as(usize, pitch) * h], w, h, pitch);
    }

    pub fn loadRgba(drawer: *Drawer, pixels: []const u8, w: u32, h: u32, pitch: u32) !Texture {
        const bytes = try rgbaBytes(w, h);
        const stride = w * 4;
        if (pitch < stride or @as(u64, h - 1) * pitch + stride > pixels.len) return error.InvalidTextureSize;
        const device = drawer.device;
        const texture = try device.image(w, h, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
        const dest: [*]u8 = @ptrCast(raw);
        for (0..h) |y| @memcpy(dest[y * stride ..][0..stride], pixels[y * pitch ..][0..stride]);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUTexture(pass, &.{ .transfer_buffer = staging }, &.{ .texture = texture, .w = w, .h = h, .d = 1 }, false);
        sdl.SDL_EndGPUCopyPass(pass);
        if (!sdl.SDL_SubmitGPUCommandBuffer(cmd)) return error.GpuSubmit;
        return .{ .handle = texture, .width = w, .height = h };
    }

    pub fn releaseTexture(drawer: *Drawer, texture: Texture) void {
        sdl.SDL_ReleaseGPUTexture(drawer.device.handle, texture.handle);
    }

    fn makeIndices(drawer: *Drawer) !*sdl.SDL_GPUBuffer {
        const device = drawer.device;
        const bytes = drawer.options.max_quads * (6 * @sizeOf(u32));
        const ib = try buffer(device, sdl.SDL_GPU_BUFFERUSAGE_INDEX, bytes);
        errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, ib);
        const transfer = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, transfer, false) orelse return error.TransferMap;
        const indices: [*]u32 = @ptrCast(@alignCast(raw));
        for (0..drawer.options.max_quads) |i| {
            const n: u32 = @intCast(i * 4);
            indices[i * 6 ..][0..6].* = .{ n, n + 2, n + 1, n + 2, n + 3, n + 1 };
        }
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, transfer);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(pass, &.{ .transfer_buffer = transfer }, &.{ .buffer = ib, .size = bytes }, false);
        sdl.SDL_EndGPUCopyPass(pass);
        if (!sdl.SDL_SubmitGPUCommandBuffer(cmd)) return error.GpuSubmit;
        return ib;
    }

    fn prepare(drawer: *Drawer, frame: Frame, w: u32, h: u32) !void {
        drawer.batch.reset(w, h);
        const sample: batch.Sample = if (drawer.options.linear) .sprite_linear else .sprite_point;
        try drawer.world(frame.below_ui, sample);
        for (frame.ui_commands) |cmd| switch (cmd) {
            .quad => |q| try drawer.batch.quad(.{
                .texture = try lookup(frame.ui_textures, q.texture),
                .src = q.src,
                .dst = q.dst,
                .tint = q.tint,
            }, sample, .{}),
            .nine_slice => |q| try drawer.batch.nineSlice(q, try lookup(frame.ui_textures, q.texture), sample),
            .scissor_push => |clip| try drawer.batch.push(clip),
            .scissor_pop => try drawer.batch.pop(),
            .glyph => |g| try drawer.glyph(g, if (frame.text) |t| t.canvas_scale else 1),
        };
        if (drawer.batch.depth != 0) return error.BadScissor;
        try drawer.world(frame.above_ui, sample);
    }

    fn world(drawer: *Drawer, commands: []const World, sample: batch.Sample) !void {
        const src: draw.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
        for (commands) |cmd| switch (cmd) {
            .sprite => |s| try drawer.batch.quad(s, sample, .{}),
            .solid => |q| try drawer.batch.quad(.{ .texture = drawer.solid.?, .src = src, .dst = q.dst, .tint = q.tint }, sample, .{}),
        };
    }

    fn glyph(drawer: *Drawer, g: draw.Glyph, canvas_scale: f32) !void {
        if (g.dst.w <= 0 or g.dst.h <= 0 or g.src.w <= 0 or g.src.h <= 0) return;
        const array = drawer.arrays[@backingInt(g.mode)];
        const layer = array.find(g.atlas) orelse return error.BadAtlasId;
        const texture: Texture = .{ .handle = array.handle.?, .width = array.size.width, .height = array.size.height };
        var style: batch.GlyphStyle = .{};
        style.mode[0] = @floatFromInt(layer);
        const is_sdf = g.mode == .sdf;
        if (is_sdf) {
            const spread = drawer.options.sdf_spread;
            const scale_x = drawer.options.sdf_scale_override orelse g.dst.w / g.src.w;
            const scale_y = drawer.options.sdf_scale_override orelse g.dst.h / g.src.h;
            style.mode[1] = spread;
            style.mode[2] = @max(0.001, 0.55 / @min(scale_x, scale_y));
            if (g.outline) |o| {
                style.mode[3] = o.width * canvas_scale / scale_y;
                style.outline = color(o.color);
            }
            if (g.shadow) |s| {
                style.shadow = color(s.color);
                style.offset = .{
                    std.math.clamp(s.offset[0] * canvas_scale / scale_x, -spread, spread) / @as(f32, @floatFromInt(texture.width)),
                    std.math.clamp(s.offset[1] * canvas_scale / scale_y, -spread, spread) / @as(f32, @floatFromInt(texture.height)),
                };
            }
        }
        try drawer.batch.quad(.{ .texture = texture, .src = g.src, .dst = g.dst, .tint = g.tint }, if (is_sdf or drawer.options.linear) .glyph_linear else .glyph_point, style);
    }

    /// Uploads and draws in one command buffer. Keep the supplied upload snapshot alive until success.
    pub fn render(drawer: *Drawer, target: Offscreen, frame: Frame) !Stats {
        const device = drawer.device;
        if (device.handle != target.device.handle) return error.WrongDevice;
        const slot = &drawer.slots[drawer.next_slot];
        try slot.wait(device);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, slot.staging, false) orelse return error.TransferMap;
        var mapped = true;
        defer if (mapped) sdl.SDL_UnmapGPUTransferBuffer(device.handle, slot.staging);
        const memory: [*]u8 = @ptrCast(raw);
        const uploads = if (frame.text) |text| text.uploads else &.{};
        if (uploads.len > drawer.regions.len) return error.UploadCapacity;
        errdefer for (&drawer.arrays) |*array| array.rollback();

        var cursor: usize = 0;
        for (uploads, drawer.regions[0..uploads.len]) |u, *region| {
            const info = frame.text.?.engine.atlasInfo(u.atlas);
            const array = &drawer.arrays[@backingInt(info.mode)];
            const other = drawer.arrays[1 - @as(usize, @backingInt(info.mode))];
            if (other.find(u.atlas) != null) return error.InvalidAtlasSize;
            region.* = try array.stage(info, u, memory[0..drawer.options.upload_bytes], &cursor);
            if (array.handle == null)
                array.handle = try device.image(array.size.width, array.size.height, array.size.layers, dev.coverage, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, true);
        }
        try drawer.prepare(frame, target.width, target.height);
        const vertices = std.mem.sliceAsBytes(drawer.batch.vertices[0..drawer.batch.used]);
        const vertex_offset = std.mem.alignForward(usize, cursor, 4);
        if (vertex_offset + vertices.len > drawer.staging_bytes) return error.UploadCapacity;
        @memcpy(memory[vertex_offset..][0..vertices.len], vertices);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, slot.staging);
        mapped = false;

        const cmd = try device.command();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        for (drawer.regions[0..uploads.len]) |region| {
            sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = slot.staging, .offset = region.offset }, &.{
                .texture = drawer.arrays[@backingInt(region.mode)].handle,
                .layer = region.layer,
                .x = region.x,
                .y = region.y,
                .w = region.w,
                .h = region.h,
                .d = 1,
            }, false);
        }
        if (vertices.len != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.staging, .offset = @intCast(vertex_offset) }, &.{ .buffer = slot.vertices, .size = @intCast(vertices.len) }, false);
        sdl.SDL_EndGPUCopyPass(copy);
        drawer.encode(cmd, slot, target, frame.clear);

        slot.fence = sdl.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) orelse return error.GpuSubmit;
        drawer.next_slot = (drawer.next_slot + 1) % drawer.slots.len;
        for (&drawer.arrays) |*array| array.committed = array.count;
        return .{ .quads = drawer.batch.used / 4, .draws = drawer.batch.run_count };
    }

    fn encode(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, target: Offscreen, clear: ui.draw.Color) void {
        const c = color(clear);
        const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = target.texture,
            .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .clear_color = .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] },
        }, 1, null);
        defer sdl.SDL_EndGPURenderPass(pass);
        if (drawer.batch.run_count == 0) return;
        const transform: [4]f32 = .{ 2 / @as(f32, @floatFromInt(target.width)), -2 / @as(f32, @floatFromInt(target.height)), 0, 0 };
        sdl.SDL_PushGPUVertexUniformData(cmd, 0, &transform, @sizeOf(@TypeOf(transform)));
        sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = slot.vertices }, 1);
        sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = drawer.index }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
        var active_pipeline: ?usize = null;
        var active_clip: ?batch.Clip = null;
        for (drawer.batch.runs[0..drawer.batch.run_count]) |run| {
            const p: usize = @intFromBool(run.sample == .glyph_linear or run.sample == .glyph_point);
            if (active_pipeline != p) {
                sdl.SDL_BindGPUGraphicsPipeline(pass, drawer.pipelines[p]);
                active_pipeline = p;
            }
            if (!std.meta.eql(active_clip, @as(?batch.Clip, run.clip))) {
                sdl.SDL_SetGPUScissor(pass, &.{
                    .x = run.clip.left,
                    .y = run.clip.top,
                    .w = run.clip.right - run.clip.left,
                    .h = run.clip.bottom - run.clip.top,
                });
                active_clip = run.clip;
            }
            const linear = run.sample == .sprite_linear or run.sample == .glyph_linear;
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = run.texture, .sampler = drawer.samplers[@intFromBool(linear)] }, 1);
            sdl.SDL_DrawGPUIndexedPrimitives(pass, run.count, 1, run.first, 0, 0);
        }
    }
};

fn lookup(textures: []const ?Texture, id: draw.TextureId) !Texture {
    if (id >= textures.len) return error.BadTextureId;
    return textures[id] orelse error.BadTextureId;
}

fn color(c: draw.Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255,
        @as(f32, @floatFromInt(c.b)) / 255, @as(f32, @floatFromInt(c.a)) / 255,
    };
}

fn buffer(device: Device, usage: sdl.SDL_GPUBufferUsageFlags, bytes: u32) !*sdl.SDL_GPUBuffer {
    return sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = usage, .size = bytes }) orelse error.BufferCreation;
}

fn rgbaBytes(w: u32, h: u32) !u32 {
    if (w == 0 or h == 0 or w > max_dimension or h > max_dimension) return error.InvalidTextureSize;
    return std.math.mul(u32, try std.math.mul(u32, w, h), 4);
}

pub const Offscreen = struct {
    device: Device,
    texture: *sdl.SDL_GPUTexture,
    width: u32,
    height: u32,
    download: ?*sdl.SDL_GPUTransferBuffer = null,

    pub fn init(device: Device, w: u32, h: u32) !Offscreen {
        _ = try rgbaBytes(w, h);
        return .{
            .device = device,
            .texture = try device.image(w, h, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false),
            .width = w,
            .height = h,
        };
    }

    pub fn deinit(target: Offscreen) void {
        if (target.download) |handle| sdl.SDL_ReleaseGPUTransferBuffer(target.device.handle, handle);
        sdl.SDL_ReleaseGPUTexture(target.device.handle, target.texture);
    }

    pub fn present(target: Offscreen, window: *sdl.SDL_Window) !void {
        const cmd = try target.device.command();
        var image: ?*sdl.SDL_GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!sdl.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window, &image, &w, &h)) {
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
            return error.SwapchainAcquire;
        }
        if (image == null) {
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
            _ = sdl.SDL_SetError("The window has no swapchain image");
            return error.SwapchainUnavailable;
        }
        sdl.SDL_BlitGPUTexture(cmd, &.{
            .source = .{ .texture = target.texture, .w = target.width, .h = target.height },
            .destination = .{ .texture = image, .w = w, .h = h },
            .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .filter = sdl.SDL_GPU_FILTER_LINEAR,
        });
        if (!sdl.SDL_SubmitGPUCommandBuffer(cmd)) return error.GpuSubmit;
    }

    pub fn readRgba(target: *Offscreen, output: []u8) !void {
        const size = try rgbaBytes(target.width, target.height);
        if (output.len != size) return error.InvalidReadbackSize;
        const device = target.device;
        if (target.download == null) target.download = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, size);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_DownloadFromGPUTexture(pass, &.{ .texture = target.texture, .w = target.width, .h = target.height, .d = 1 }, &.{ .transfer_buffer = target.download });
        sdl.SDL_EndGPUCopyPass(pass);
        const fence = sdl.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) orelse return error.GpuSubmit;
        defer sdl.SDL_ReleaseGPUFence(device.handle, fence);
        if (!sdl.SDL_WaitForGPUFences(device.handle, true, &[_]?*sdl.SDL_GPUFence{fence}, 1)) return error.GpuWait;
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, target.download, false) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, target.download);
        const pixels: [*]const u8 = @ptrCast(raw);
        @memcpy(output, pixels[0..size]);
    }

    pub fn writePng(target: *Offscreen, a: std.mem.Allocator, path: [:0]const u8) !void {
        const pixels = try a.alloc(u8, try rgbaBytes(target.width, target.height));
        defer a.free(pixels);
        try target.readRgba(pixels);
        for (0..pixels.len / 4) |i| pixels[i * 4 + 3] = 255;
        const surface = sdl.SDL_CreateSurfaceFrom(@intCast(target.width), @intCast(target.height), sdl.SDL_PIXELFORMAT_RGBA32, pixels.ptr, @intCast(target.width * 4)) orelse return error.PngSurface;
        defer sdl.SDL_DestroySurface(surface);
        if (!sdl.SDL_SavePNG(surface, path)) return error.PngEncode;
    }
};

test {
    _ = atlas;
}
