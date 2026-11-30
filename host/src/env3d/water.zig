//! Flat water for one full-target orthographic scene in a post bracket (docs/3d.md).
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const ground = @import("ground_fog.zig");
const Ripple = @import("water_ripples.zig").Ripple;

const gpu = host.gpu;
const sdl = host.sdl;
const scene = gpu.hooks3d;
const post = gpu.hookpost;
const Mat4 = host.scene3d.Mat4;
const map_format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8_UNORM;
pub const map_side = 256;
const map_pixels = map_side * map_side;
const map_bytes = map_pixels * 2;
const light_cap = 8;
const steps_per_second = 60;
const max_steps_per_frame = 2;
const rain_candidates = 32;

pub const Water3d = struct {
    surface_color: [3]f32 = .{ 0.0015, 0.0027, 0.0046 },
    reflection_tint: [3]f32 = .{ 0.8, 0.9, 1 },
    reflection: f32 = 0.8,
    max_height: f32 = 3.5,
    surface_epsilon: f32 = 0.015,
    hit_tolerance: f32 = 0.13,
    ripple_strength: f32 = 1.5,
    stretch: f32 = 0.16,
    time: f32 = 0,
    shore_width: f32 = 0.16,
    foam_gain: f32 = 0.35,
    foam_color: [3]f32 = .{ 0.075, 0.1, 0.12 },
    ambient: [3]f32 = .{ 0.009, 0.015, 0.028 },
    /// The slab already drawn over the water. Its height and density determine the rest cover.
    ground_fog: ?ground.GroundFog3d = null,
    /// Optional artist override of the fog's rest cover.
    fog_cover: ?f32 = null,
    /// Optional override of the slab's R-channel carve field.
    fog_field: ?ground.GroundFogField = null,
    /// The first eight valid lights contribute glints when a mirror ray misses.
    lights: []const gpu.Light3d = &.{},

    pub fn sanitized(in: Water3d) Water3d {
        const defaults: Water3d = .{};
        const clamp = post.clampFinite;
        var out = in;
        for (&out.surface_color, defaults.surface_color, &out.reflection_tint, defaults.reflection_tint, &out.foam_color, defaults.foam_color, &out.ambient, defaults.ambient) |*base, b, *tint, t, *foam, f, *sky, s| {
            base.* = clamp(base.*, 0, 1, b);
            tint.* = clamp(tint.*, 0, 2, t);
            foam.* = clamp(foam.*, 0, 4, f);
            sky.* = clamp(sky.*, 0, 4, s);
        }
        out.reflection = clamp(out.reflection, 0, 1, defaults.reflection);
        out.max_height = clamp(out.max_height, 0.1, 16, defaults.max_height);
        out.surface_epsilon = clamp(out.surface_epsilon, 0.001, 0.1, defaults.surface_epsilon);
        out.hit_tolerance = clamp(out.hit_tolerance, 0.015, 0.5, defaults.hit_tolerance);
        out.ripple_strength = clamp(out.ripple_strength, 0, 8, defaults.ripple_strength);
        out.stretch = clamp(out.stretch, 0, 0.8, defaults.stretch);
        out.time = clamp(out.time, -1e6, 1e6, defaults.time);
        out.shore_width = clamp(out.shore_width, 0, 4, defaults.shore_width);
        out.foam_gain = clamp(out.foam_gain, 0, 1, defaults.foam_gain);
        if (out.fog_cover) |cover| out.fog_cover = if (std.math.isFinite(cover)) std.math.clamp(cover, 0, 1) else null;
        if (out.ground_fog) |fog| {
            var slab = fog.sanitized();
            slab.field = validField(slab.field);
            out.ground_fog = slab;
        }
        out.fog_field = validField(out.fog_field);
        return out;
    }

    fn fogField(look: Water3d) ?ground.GroundFogField {
        return look.fog_field orelse if (look.ground_fog) |fog| fog.field else null;
    }

    fn restCover(look: Water3d, level: f32) f32 {
        if (look.fog_cover) |cover| return cover;
        const fog = look.ground_fog orelse return 0;
        const height = @max(0, fog.fog_height - @max(0, level - fog.base_y));
        return 1 - @exp(-fog.density * height);
    }
};

pub const WaterHint = struct {
    /// The drawable size. Warm the world colour targets and readable scene depth at the renderer's world size.
    drawable: [2]u32 = .{ 0, 0 },
};

pub const Stats = struct {
    surface_draws: u64 = 0,
    reflection_draws: u64 = 0,
    missing_depth: u64 = 0,
    missing_layer: u64 = 0,
    surface_rejections: u64 = 0,
    dropped_sources: u64 = 0,
    /// Water requests skipped for an unsupported bracket or missing layer or inputs. Ray misses use the shader fallback.
    misses: u64 = 0,
    ripple_steps: u64 = 0,
    bytes: u64 = 0,
};

const SurfaceUniform = extern struct {
    view_proj: [16]f32,
    rect: [4]f32,
    tint: [4]f32,
    surface: [4]f32,
};

const ReflectionUniform = extern struct {
    inv_view_proj: [16]f32 = @splat(0),
    rect: [4]f32,
    up: [4]f32 = @splat(0),
    tint: [4]f32,
    surface: [4]f32,
    wave: [4]f32,
    foam: [4]f32,
    ambient: [4]f32,
    fog_rect: [4]f32 = @splat(0),
    fog: [4]f32,
    light_pos: [light_cap][4]f32 = @splat(@splat(0)),
    light_color: [light_cap][4]f32 = @splat(@splat(0)),
};

comptime {
    std.debug.assert(@sizeOf(SurfaceUniform) == 112);
    std.debug.assert(@sizeOf(ReflectionUniform) == 464);
}

const SurfaceRecord = struct {
    uniform: SurfaceUniform,
    field: ?gpu.Texture,
};

const SurfacePipe = struct {
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    pipes: [2]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),

    fn release(set: SurfacePipe, device: scene.Device) void {
        for (set.pipes) |p| if (p) |pipe| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, pipe);
    }
};

const Encoded = struct {
    has_layer: bool = false,
    map: bool = false,
    surface: bool = false,
    reflection: bool = false,
    missing_depth: bool = false,
    missed: bool = false,
    depth: ?*sdl.SDL_GPUTexture = null,
    source: ?*sdl.SDL_GPUTexture = null,
    size: [2]u32 = .{ 0, 0 },
    inv: Mat4 = undefined,
    up: [4]f32 = @splat(0),
    field: ?*sdl.SDL_GPUTexture = null,
    encoding: f32 = 0,
};

const RippleClock = struct {
    last_time: ?f64 = null,
    pending: f64 = 0,

    fn begin(clock: *RippleClock, time: f32) void {
        if (!std.math.isFinite(time)) return;
        const now: f64 = time;
        if (clock.last_time) |last| {
            clock.pending = if (now >= last)
                clock.pending + (now - last) * steps_per_second
            else
                0;
        }
        clock.last_time = now;
    }

    fn due(clock: RippleClock) u2 {
        // The caller supplies a float clock. Allow sub-millisecond rounding without accumulating it.
        return @intFromFloat(std.math.clamp(@floor(clock.pending + 1.0 / 1024.0), 0, max_steps_per_frame));
    }

    fn commit(clock: *RippleClock, steps: u2) void {
        clock.pending -= @as(f64, @floatFromInt(steps));
    }
};

pub const WaterEffect = struct {
    allocator: std.mem.Allocator,
    pixels: [][2]u8,
    distances: []u16,
    rect: [4]f32 = @splat(0),
    level: f32 = 0,
    mapped: bool = false,
    dirty: bool = false,
    uploaded: bool = false,
    clock: RippleClock = .{},
    advance_requested: bool = false,
    missing_layer_frame: ?u64 = null,
    frame_steps: u2 = 0,
    rain: u6 = 0,
    drawer: ?*gpu.Drawer = null,
    listened_owner: ?*anyopaque = null,
    map: ?*sdl.SDL_GPUTexture = null,
    uploads: [gpu.Drawer.frame_slot_count]*sdl.SDL_GPUTransferBuffer = undefined,
    ripples: ?Ripple = null,
    surfaces: [gpu.hook.slot_count]SurfacePipe = @splat(.{}),
    reflections: post.FullscreenPipes = .{},
    frame_slot: usize = 0,
    encoded: Encoded = .{},
    totals: Stats = .{},

    pub fn init(a: std.mem.Allocator) !WaterEffect {
        const pixels = try a.alloc([2]u8, map_pixels);
        errdefer a.free(pixels);
        return .{ .allocator = a, .pixels = pixels, .distances = try a.alloc(u16, map_pixels) };
    }

    /// Wait for the drawer first. Keep this effect at its registered address until unregistering.
    pub fn deinit(w: *WaterEffect) void {
        w.unlistenFormats();
        if (w.drawer) |drawer| {
            const device = drawer.device;
            w.reflections.deinit(device);
            for (w.surfaces) |set| set.release(device);
            if (w.ripples) |*r| r.deinit();
            if (w.map) |map| {
                sdl.SDL_ReleaseGPUTexture(device.handle, map);
                for (w.uploads) |up| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, up);
            }
        }
        w.allocator.free(w.distances);
        w.allocator.free(w.pixels);
        w.* = undefined;
    }

    /// Copies a row-major binary mask (any nonzero byte is water). X increases along a row, Z between rows.
    /// Call before composing the next frame. Its external layer uploads the data before drawing the scene.
    pub fn setMap(w: *WaterEffect, rect: [4]f32, level: f32, mask: []const u8) !void {
        if (scene.Guard.composing()) return error.WaterMapWhileComposing;
        if (mask.len != map_pixels or !validRect(rect) or !std.math.isFinite(level) or @abs(level) > 1e6) return error.InvalidWaterMap;
        writeShore(map_side, w.pixels, w.distances, mask, .{ rect[2] - rect[0], rect[3] - rect[1] });
        w.rect = rect;
        w.level = level;
        w.mapped = true;
        w.dirty = true;
        w.reset();
    }

    pub fn contains(w: *const WaterEffect, point: [2]f32) bool {
        if (!w.mapped) return false;
        if (!(point[0] >= w.rect[0] and point[1] >= w.rect[1] and point[0] < w.rect[2] and point[1] < w.rect[3])) return false;
        const x: usize = @intFromFloat((point[0] - w.rect[0]) * map_side / (w.rect[2] - w.rect[0]));
        const z: usize = @intFromFloat((point[1] - w.rect[1]) * map_side / (w.rect[3] - w.rect[1]));
        const row: usize = @min(z, map_side - 1);
        const col: usize = @min(x, map_side - 1);
        return w.pixels[row * map_side + col][0] != 0;
    }

    /// Advance the fixed-step clock using elapsed seconds. The first call establishes its epoch.
    /// A frame without begin renders the committed state. Zero-step frames keep their queued sources.
    pub fn begin(w: *WaterEffect, time: f32, rain_intensity: f32) void {
        if (!w.mapped or w.ripples == null or !std.math.isFinite(time)) return;
        w.clock.begin(time);
        w.advance_requested = true;
        w.rain = @intFromFloat(@round(post.clampFinite(rain_intensity, 0, 1, 0) * rain_candidates));
    }

    fn addRain(w: *const WaterEffect, r: *Ripple) void {
        const texel = @min(w.rect[2] - w.rect[0], w.rect[3] - w.rect[1]) / map_side;
        for (0..w.frame_steps) |step| {
            const start = (r.steps +% step) *% rain_candidates;
            for (0..w.rain) |i| {
                const index = start +% i +% 1;
                const pos: [2]f32 = .{
                    w.rect[0] + (w.rect[2] - w.rect[0]) * halton(index, 2),
                    w.rect[1] + (w.rect[3] - w.rect[1]) * halton(index, 3),
                };
                if (w.contains(pos)) r.addRain(@intCast(step), pos, @max(0.06, 1.5 * texel), 0.028);
            }
        }
    }

    pub fn reset(w: *WaterEffect) void {
        w.clock = .{};
        w.advance_requested = false;
        if (w.ripples) |*r| r.reset();
    }

    pub fn impact(w: *WaterEffect, pos: [2]f32, radius: f32, strength: f32) void {
        if (!w.contains(pos)) return;
        if (w.ripples) |*r| r.add(pos, radius, strength, false);
    }

    /// Waterline source a wading actor supplies. It draws a ring in the ripple field.
    pub fn addRing(w: *WaterEffect, pos: [2]f32, radius: f32) void {
        if (!w.contains(pos)) return;
        if (w.ripples) |*r| r.add(pos, radius, 0.035, true);
    }

    pub fn wake(w: *WaterEffect, from: [2]f32, to: [2]f32, radius: f32, strength: f32) void {
        const dx = to[0] - from[0];
        const dz = to[1] - from[1];
        const motion = dx * dx + dz * dz;
        if (!(motion > 1e-6) or !std.math.isFinite(motion)) return;
        const pos: [2]f32 = .{ from[0] + dx * 0.25, from[1] + dz * 0.25 };
        if (!w.contains(pos)) return;
        if (w.ripples) |*r| r.add(pos, radius, strength, true);
    }

    pub fn crowd(w: *WaterEffect, positions: []const [2]f32, previous: []const [2]f32, radius: f32, strength: f32) void {
        for (positions[0..@min(positions.len, previous.len)], previous[0..@min(positions.len, previous.len)]) |to, from| {
            w.wake(from, to, radius, strength);
        }
    }

    pub fn rippleTexture(w: *WaterEffect) ?*sdl.SDL_GPUTexture {
        return if (w.ripples) |*r| r.texture() else null;
    }

    pub fn stats(w: *const WaterEffect) Stats {
        var out = w.totals;
        if (w.ripples) |*r| {
            out.ripple_steps = r.steps;
            out.dropped_sources = r.dropped_sources;
            out.bytes = r.bytes() + @as(u64, map_bytes) * (1 + w.uploads.len);
        }
        return out;
    }

    pub fn prepare(w: *WaterEffect, drawer: *gpu.Drawer, hint: WaterHint) !void {
        if (scene.Guard.composing()) return error.WaterPreparedWhileComposing;
        if (drawer.headless) return error.Headless;
        if (w.drawer != null and w.drawer.? != drawer) return error.WaterWrongDrawer;
        w.drawer = drawer;
        const viewport = if (hint.drawable[0] != 0 and hint.drawable[1] != 0)
            drawer.worldPixels(hint.drawable[0], hint.drawable[1])
        else
            .{ 0, 0 };
        try drawer.prepareSceneEffect(w, ensure, viewport);
        const defaults: Water3d = .{};
        try drawer.preparePostEffect(w.reflect(&defaults), .{ .drawable = hint.drawable });
    }

    pub fn listenFormats(w: *WaterEffect) !void {
        const drawer = w.drawer orelse return error.WaterUnprepared;
        if (w.listened_owner != null) return;
        try drawer.addFormatListener(.{ .owner = w, .notify = notifyFormats });
        w.listened_owner = w;
    }

    pub fn unlistenFormats(w: *WaterEffect) void {
        const owner = w.listened_owner orelse return;
        std.debug.assert(owner == @as(*anyopaque, w));
        w.drawer.?.removeFormatListener(owner);
        w.listened_owner = null;
    }

    fn notifyFormats(owner: *anyopaque, p: *const gpu.hook.FormatChange) gpu.hook.Error!void {
        try ensure(owner, &.{ .device = p.device, .formats = p.formats });
    }

    pub fn hasFormat(w: *const WaterEffect, slot: usize, format: sdl.SDL_GPUTextureFormat) bool {
        return w.surfaces[slot].format == format and w.surfaces[slot].pipes[0] != null and w.surfaces[slot].pipes[1] != null and
            w.reflections.built[slot] == format and w.reflections.pipeline(slot) != null;
    }

    pub fn pipelineCount(w: *const WaterEffect) u32 {
        var count: u32 = 0;
        for (w.surfaces, w.reflections.pipes) |surface_pipe, reflection| {
            for (surface_pipe.pipes) |pipe| count += @intFromBool(pipe != null);
            count += @intFromBool(reflection != null);
        }
        return count;
    }

    fn ensure(owner: *anyopaque, p: *const scene.EnsureParams) gpu.hook.Error!void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        if (w.drawer == null) return;
        const device = p.device;
        if (w.drawer.?.device.handle != device.handle) return error.EffectUnavailable;
        if (w.map == null) w.prepareState(device) catch |err| return gpu.hook.narrow(err);
        for (&w.surfaces, p.formats) |*set, format| {
            if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or set.format == format) continue;
            const plain = buildSurface(device, format, false) catch |err| return gpu.hook.narrow(err);
            errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, plain);
            const fogged = buildSurface(device, format, true) catch |err| return gpu.hook.narrow(err);
            set.release(device);
            set.* = .{ .format = format, .pipes = .{ plain, fogged } };
        }
        w.reflections.ensure(p, shaders.water_reflect, 5, 1, &.{ gpu.hook.slot_rgba8, gpu.hook.slot_swapchain, gpu.hook.slot_hdr }) catch |err| return gpu.hook.narrow(err);
    }

    fn prepareState(w: *WaterEffect, device: scene.Device) !void {
        const map = try device.image(map_side, map_side, 1, map_format, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, map);
        var uploads: [gpu.Drawer.frame_slot_count]*sdl.SDL_GPUTransferBuffer = undefined;
        var made: usize = 0;
        errdefer for (uploads[0..made]) |up| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, up);
        for (&uploads) |*up| {
            up.* = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, map_bytes);
            made += 1;
        }
        w.ripples = try Ripple.init(device);
        w.uploads = uploads;
        w.map = map;
    }

    const layer_vtable: gpu.ExternalLayer.VTable = .{
        .reserve = reserveUnused,
        .reserve_frame = reserveFrame,
        .prepare = encodeStep,
        .finish = finishFrame,
        .draw = externalDraw,
    };

    pub fn layer(w: *WaterEffect) gpu.Layer {
        return .{ .external = .{ .owner = w, .vtable = &layer_vtable } };
    }

    fn reserveUnused(_: *anyopaque) gpu.hook.Error!void {}
    fn externalDraw(_: *anyopaque, _: *sdl.SDL_GPUCommandBuffer, _: *sdl.SDL_GPURenderPass, _: u5, _: sdl.SDL_GPUTextureFormat) gpu.hook.Error!u32 {
        return 0;
    }

    fn reserveFrame(owner: *anyopaque, frame: gpu.ExternalLayer.ReserveFrame) gpu.hook.Error!void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        const slot = frame.slot;
        w.encoded = .{};
        const bound = w.drawer orelse return error.EffectUnavailable;
        if (bound.id != frame.drawer_id) return error.EffectUnavailable;
        if (!w.mapped or w.map == null) return;
        w.frame_slot = slot;
        if (w.dirty) {
            const upload = w.uploads[slot];
            const raw = sdl.SDL_MapGPUTransferBuffer(frame.device, upload, false) orelse return error.TransferMap;
            @memcpy(@as([*]u8, @ptrCast(raw))[0..map_bytes], std.mem.sliceAsBytes(w.pixels));
            sdl.SDL_UnmapGPUTransferBuffer(frame.device, upload);
        }
        // Warm may compose more than once before it reserves one set of external resources.
        w.frame_steps = if (w.advance_requested) w.clock.due() else 0;
        w.advance_requested = false;
        if (w.frame_steps != 0) {
            const r = &w.ripples.?;
            r.begin(w.frame_steps);
            w.addRain(r);
            r.stage(slot) catch |err| return gpu.hook.narrow(err);
        }
    }

    fn encodeStep(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, _: u32) gpu.hook.Error!void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        w.encoded = .{ .has_layer = true };
        const map = w.map orelse return;
        if (!w.mapped) return;
        if (w.dirty) {
            const copy = sdl.SDL_BeginGPUCopyPass(cmd) orelse return error.GpuCommand;
            sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = w.uploads[w.frame_slot] }, &.{
                .texture = map,
                .w = map_side,
                .h = map_side,
                .d = 1,
            }, false);
            sdl.SDL_EndGPUCopyPass(copy);
        }
        w.encoded.map = w.dirty or w.uploaded;
        if (w.frame_steps != 0) w.ripples.?.record(cmd, w.frame_slot, map, w.rect) catch |err| return gpu.hook.narrow(err);
    }

    fn finishFrame(owner: *anyopaque, submitted: bool) void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        if (w.ripples) |*r| {
            const before = r.steps;
            r.finish(submitted);
            w.clock.commit(@intCast(r.steps -% before));
        }
        if (submitted) {
            if (w.encoded.map) {
                w.uploaded = true;
                w.dirty = false;
            }
            w.totals.surface_draws += @intFromBool(w.encoded.surface);
            w.totals.reflection_draws += @intFromBool(w.encoded.reflection);
            w.totals.missing_depth += @intFromBool(w.encoded.missing_depth);
            w.totals.misses += @intFromBool(w.encoded.missed);
        }
        w.frame_steps = 0;
        w.encoded = .{};
    }

    const surface_vtable: scene.VTable = .{
        .tag = scene.typeTag(Water3d),
        .accept = acceptSurface,
        .ensure = ensure,
        .draw = afterSurface,
        .draw_in_pass_opaque = drawSurface,
    };

    /// Put this effect on the frame's first scene, alone in its post bracket.
    pub fn surface(w: *WaterEffect, settings: *const Water3d) gpu.SceneEffect3d {
        return .{ .owner = w, .settings = settings, .tag = surface_vtable.tag, .vtable = &surface_vtable };
    }

    fn acceptSurface(owner: *anyopaque, settings: *const anyopaque, p: *const scene.SceneParams, out: scene.PayloadWriter) gpu.hook.AcceptError!?scene.Needs {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        const drawer = w.drawer orelse return null;
        if (!w.mapped or drawer.postConfig().quality == .off) return null;
        if (p.index != 0 or !p.ortho or p.viewport[0] != 0 or p.viewport[1] != 0 or
            p.viewport[2] != @as(f32, @floatFromInt(p.target[0])) or p.viewport[3] != @as(f32, @floatFromInt(p.target[1])))
        {
            w.totals.surface_rejections += 1;
            return null;
        }
        const f = @as(*const Water3d, @ptrCast(@alignCast(settings))).sanitized();
        try out.put(SurfaceRecord{
            .uniform = .{
                .view_proj = p.view_proj,
                .rect = w.rect,
                .tint = rgba(f.surface_color, 0),
                .surface = .{ w.level, 0, f.surface_epsilon, 0 },
            },
            .field = if (f.fogField()) |field| field.texture else null,
        });
        return .{ .depth = true };
    }

    fn afterSurface(owner: *anyopaque, _: []align(16) const u8, p: *const scene.PassParams) void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        if (!w.encoded.surface) return;
        // The scene hook receives pooled readable depth even without DOF or soft particles.
        // Its sole-scene bracket consumes it before another scene can clear it.
        w.encoded.depth = p.depth;
        w.encoded.source = p.target;
        w.encoded.size = p.size;
    }

    fn drawSurface(owner: *anyopaque, payload: []align(16) const u8, p: *const scene.PassParams, pass: *sdl.SDL_GPURenderPass) void {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        const record = scene.payloadAs(SurfaceRecord, payload);
        if (!w.encoded.has_layer) {
            w.countMissingLayer();
            return;
        }
        if (!w.encoded.map) return;
        const set = w.surfaces[p.format_slot];
        if (set.format != p.format) return;
        const pipe = set.pipes[@intFromBool(p.fog != null)] orelse return;
        const inverse = (Mat4{ .m = p.view_proj }).inverse() orelse return;
        var uniform = record.uniform;
        uniform.view_proj = p.view_proj;
        uniform.tint[3] = p.encoding;
        // A small reversed-Z offset wins a coplanar depth test and stays within the mirror's height tolerance.
        uniform.surface[1] = @min(1e-5, 0.25 * uniform.surface[2] / @max(@abs(inverse.m[9]), 1e-6));
        sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = w.map, .sampler = p.nearest }, 1);
        sdl.SDL_PushGPUVertexUniformData(p.cmd, 0, &uniform, @sizeOf(SurfaceUniform));
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &uniform, @sizeOf(SurfaceUniform));
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 1, &p.cfog, @sizeOf(scene.ClassicFog));
        if (p.fog) |fog| {
            sdl.SDL_BindGPUFragmentSamplers(pass, 1, &.{ .texture = fog.volume, .sampler = fog.sampler }, 1);
            sdl.SDL_PushGPUFragmentUniformData(p.cmd, 2, &fog.apply, @sizeOf(scene.FogApply));
        }
        sdl.SDL_DrawGPUPrimitives(pass, 6, 1, 0, 0);
        w.encoded.surface = true;
        w.encoded.inv = inverse;
        w.encoded.up = .{ p.view_proj[4] * 0.5, -p.view_proj[5] * 0.5, uniform.surface[1], 0 };
        w.encoded.encoding = p.encoding;
        w.encoded.field = if (record.field) |field| p.resolver.resolve(p.resolver.ctx, field.handle) else null;
    }

    const reflection_vtable: post.VTable = .{
        .tag = post.typeTag(Water3d),
        .accept = acceptReflection,
        .ensure = ensure,
        .draw = drawReflection,
    };

    /// List alongside the scene surface in the post bracket. The built-in DOF runs before it and bloom follows.
    pub fn reflect(w: *WaterEffect, settings: *const Water3d) gpu.PostEffect {
        return .{ .owner = w, .settings = settings, .tag = reflection_vtable.tag, .vtable = &reflection_vtable, .stage = .hdr_scene };
    }

    fn acceptReflection(owner: *anyopaque, settings: *const anyopaque, p: *const post.AcceptParams, out: post.PayloadWriter) gpu.hook.AcceptError!bool {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        const drawer = w.drawer orelse return false;
        if (!w.mapped) return false;
        const f = @as(*const Water3d, @ptrCast(@alignCast(settings))).sanitized();
        if (f.reflection == 0 and f.foam_gain == 0) return false;
        // This depth is pooled. A second scene can reuse and overwrite it even inside the same bracket.
        if (p.index != 0 or drawer.scene.scenes.items.len != 1) {
            w.totals.misses += 1;
            return false;
        }
        var u: ReflectionUniform = .{
            .rect = w.rect,
            .tint = rgba(f.reflection_tint, f.reflection),
            .surface = .{ w.level, f.surface_epsilon, f.max_height, f.hit_tolerance },
            .wave = .{ f.ripple_strength, f.stretch, f.time, 0 },
            .foam = rgba(f.foam_color, f.shore_width),
            .ambient = rgba(f.ambient, 0),
            .fog = .{ f.restCover(w.level), 0, f.foam_gain, 0 },
        };
        if (f.fogField()) |field| {
            const r = field.rect;
            u.fog_rect = .{ r[0], r[1], 1 / (r[2] - r[0]), 1 / (r[3] - r[1]) };
        }
        var count: usize = 0;
        for (f.lights) |light| {
            if (count == light_cap) break;
            if (!(light.range > 0.001 and std.math.isFinite(light.range) and light.intensity > 0 and std.math.isFinite(light.intensity))) continue;
            if (!std.math.isFinite(light.position[0] + light.position[1] + light.position[2])) continue;
            var color: [3]f32 = undefined;
            for (&color, light.color) |*dst, v| dst.* = post.clampFinite(v * light.intensity, 0, 512, 0);
            u.light_pos[count] = rgba(light.position, 1 / light.range);
            u.light_color[count] = rgba(color, 0);
            count += 1;
        }
        u.ambient[3] = @floatFromInt(count);
        try out.put(u);
        return true;
    }

    fn countMissingLayer(w: *WaterEffect) void {
        const frame = w.drawer.?.frame_serial;
        if (w.missing_layer_frame == frame) return;
        w.missing_layer_frame = frame;
        w.advance_requested = false;
        w.totals.missing_layer += 1;
        w.totals.misses += 1;
    }

    fn drawReflection(owner: *anyopaque, payload: []align(16) const u8, p: *const post.PassParams) bool {
        const w: *WaterEffect = @ptrCast(@alignCast(owner));
        if (!w.encoded.has_layer) {
            w.countMissingLayer();
            return false;
        }
        const depth = w.encoded.depth orelse {
            w.encoded.missing_depth = true;
            w.encoded.missed = true;
            return false;
        };
        defer {
            w.encoded.depth = null;
            w.encoded.source = null;
        }
        // DOF may have moved the colour to the partner target. Its kept depth still identifies the scene.
        const matches = if (p.depth) |kept| kept == depth else w.encoded.source == p.input;
        if (!matches or !std.meta.eql(w.encoded.size, p.size) or !w.hasFormat(p.format_slot, p.format)) {
            w.encoded.missed = true;
            return false;
        }
        const pass = post.begin(p) orelse {
            w.encoded.missed = true;
            return false;
        };
        defer sdl.SDL_EndGPURenderPass(pass);
        var u = post.payloadAs(ReflectionUniform, payload).*;
        u.inv_view_proj = w.encoded.inv.m;
        u.up = w.encoded.up;
        u.wave[3] = w.encoded.encoding;
        u.fog[1] = if (w.encoded.field != null) 1 else 0;
        const bindings = [_]sdl.SDL_GPUTextureSamplerBinding{
            .{ .texture = p.input, .sampler = p.linear },
            .{ .texture = depth, .sampler = p.nearest },
            .{ .texture = w.map, .sampler = p.nearest },
            .{ .texture = w.rippleTexture(), .sampler = p.linear },
            .{ .texture = w.encoded.field orelse w.map.?, .sampler = p.linear },
        };
        sdl.SDL_BindGPUGraphicsPipeline(pass, w.reflections.pipeline(p.format_slot));
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, bindings.len);
        sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, &u, @sizeOf(ReflectionUniform));
        sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        w.encoded.reflection = true;
        return true;
    }
};

fn buildSurface(device: scene.Device, format: sdl.SDL_GPUTextureFormat, fogged: bool) !*sdl.SDL_GPUGraphicsPipeline {
    scene.Guard.pipelineCreation();
    const vs = try scene.shader(device, shaders.water_surface_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
    defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
    const fs = try scene.shader(device, if (fogged) shaders.water_surface_fog else shaders.water_surface, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, if (fogged) 2 else 1, if (fogged) 3 else 2, 0);
    defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
    const targets = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .depth_stencil_state = .{ .compare_op = sdl.SDL_GPU_COMPAREOP_GREATER, .enable_depth_test = true, .enable_depth_write = true },
        .target_info = .{ .color_target_descriptions = &targets, .num_color_targets = targets.len, .has_depth_stencil_target = true, .depth_stencil_format = scene.depth_format },
    }) orelse error.WaterSurfacePipeline;
}

fn rgba(rgb: [3]f32, alpha: f32) [4]f32 {
    return .{ rgb[0], rgb[1], rgb[2], alpha };
}

fn validRect(rect: [4]f32) bool {
    for (rect) |v| if (!std.math.isFinite(v) or @abs(v) > 1e6) return false;
    const x = rect[2] - rect[0];
    const z = rect[3] - rect[1];
    return x >= 0.001 and z >= 0.001 and x <= 4096 and z <= 4096;
}

fn validField(field: ?ground.GroundFogField) ?ground.GroundFogField {
    const f = field orelse return null;
    return if (f.texture.layers == 0 and validRect(f.rect)) f else null;
}

// Each pass measures to the opposite class. Rect edges carry no information about neighboring land.
fn writeShore(comptime side: usize, pixels: [][2]u8, dist: []u16, mask: []const u8, extent: [2]f32) void {
    const units = 4;
    const limit = 68; // Outside the range of the signed G channel, in quarter cells.
    const unit = @min(extent[0], extent[1]) / units;
    const horizontal: u16 = @intFromFloat(@min(limit, @round(extent[0] / unit)));
    const vertical: u16 = @intFromFloat(@min(limit, @round(extent[1] / unit)));
    const diagonal: u16 = @intFromFloat(@min(limit, @round(@sqrt(extent[0] * extent[0] + extent[1] * extent[1]) / unit)));
    for (pixels, mask) |*pixel, v| pixel[0] = if (v != 0) 255 else 0;
    for ([_]bool{ true, false }) |wet| {
        for (0..side) |z| for (0..side) |x| {
            const at = z * side + x;
            var d: u16 = if ((mask[at] != 0) == wet) limit else 0;
            if (x > 0) d = @min(d, dist[at - 1] + horizontal);
            if (z > 0) {
                d = @min(d, dist[at - side] + vertical);
                if (x > 0) d = @min(d, dist[at - side - 1] + diagonal);
                if (x + 1 < side) d = @min(d, dist[at - side + 1] + diagonal);
            }
            dist[at] = d;
        };
        var at = side * side;
        while (at > 0) {
            at -= 1;
            const x = at % side;
            const z = at / side;
            var d = dist[at];
            if (x + 1 < side) d = @min(d, dist[at + 1] + horizontal);
            if (z + 1 < side) {
                d = @min(d, dist[at + side] + vertical);
                if (x > 0) d = @min(d, dist[at + side - 1] + diagonal);
                if (x + 1 < side) d = @min(d, dist[at + side + 1] + diagonal);
            }
            dist[at] = d;
            if ((mask[at] != 0) == wet) {
                const signed_eighths = (@as(i16, @intCast(d)) - units / 2) * 2 * @as(i16, if (wet) 1 else -1);
                pixels[at][1] = @intCast(std.math.clamp(128 + signed_eighths, 0, 255));
            }
        }
    }
}

fn halton(index: u64, base: u32) f32 {
    var n = index;
    var place: f32 = 1;
    var value: f32 = 0;
    while (n != 0) : (n /= base) {
        place /= @floatFromInt(base);
        value += place * @as(f32, @floatFromInt(n % base));
    }
    return value;
}

test "signed shoreline measures both sides, respects anisotropy and ignores map edges" {
    var mask: [7 * 7]u8 = @splat(1);
    var pixels: [7 * 7][2]u8 = undefined;
    var dist: [7 * 7]u16 = undefined;
    writeShore(7, &pixels, &dist, &mask, .{ 7, 7 });
    for (pixels) |pixel| try std.testing.expectEqual([2]u8{ 255, 255 }, pixel);
    mask[3 * 7 + 3] = 0;
    writeShore(7, &pixels, &dist, &mask, .{ 7, 7 });
    try std.testing.expectEqual([2]u8{ 0, 124 }, pixels[3 * 7 + 3]);
    try std.testing.expectEqual([2]u8{ 255, 132 }, pixels[3 * 7 + 2]);
    try std.testing.expectEqual([2]u8{ 255, 140 }, pixels[3 * 7 + 1]);
    writeShore(7, &pixels, &dist, &mask, .{ 14, 7 });
    try std.testing.expectEqual([2]u8{ 255, 140 }, pixels[3 * 7 + 2]);
    try std.testing.expectEqual([2]u8{ 255, 132 }, pixels[2 * 7 + 3]);
    @memset(&mask, 0);
    writeShore(7, &pixels, &dist, &mask, .{ 7, 7 });
    for (pixels) |pixel| try std.testing.expectEqual([2]u8{ 0, 0 }, pixel);
}

test "ripple clock tracks elapsed seconds at 144 and 30 Hz" {
    for ([_]u32{ 144, 30 }) |hz| {
        var clock: RippleClock = .{};
        var count: u32 = 0;
        for (0..hz + 1) |frame| {
            clock.begin(@as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(hz)));
            const due = clock.due();
            try std.testing.expect(due <= 2);
            clock.commit(due);
            count += due;
        }
        try std.testing.expectEqual(@as(u32, 60), count);
        clock.begin(10);
        try std.testing.expectEqual(@as(u2, 2), clock.due());
    }
}

test "ripple clock retains mixed-cadence debt beyond two steps" {
    var clock: RippleClock = .{};
    var count: u32 = 0;
    clock.begin(0);
    for (0..20) |pair| {
        const start: f32 = @as(f32, @floatFromInt(pair)) / 20;
        for ([_]f32{ start + 1.0 / 120.0, start + 1.0 / 20.0 }) |time| {
            clock.begin(time);
            const due = clock.due();
            try std.testing.expect(due <= 2);
            clock.commit(due);
            count += due;
        }
    }
    try std.testing.expect(count >= 59 and count <= 60);
    try std.testing.expectEqual(@as(u32, 60), count + clock.due());
}
