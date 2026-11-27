//! The bounded water height field for Water3d. Two committed R16_FLOAT heights and two scratch
//! targets allow up to two fixed-dt simulation steps to be recorded without sampling a render target
//! or modifying committed state. History rotates only after submission. A separate R16_FLOAT
//! impulse target receives additive sources and is sampled by each wave step.
//!
//! A frame owns one fixed, preallocated transfer/vertex pair per Drawer frame slot. `stage` maps
//! only the slot whose fence was waited; `record` copies that slot and records the step before the
//! scene that consumes it. User wakes, impacts and waterline rings persist until submitted, while
//! per-step rain pocks use two fixed Halton buckets. The caller's map is the water fixture: its R channel is 1 on
//! water and 0 on land, and its world rectangle must match the `rect` passed to `record`.
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const sdl = host.sdl;
const hooks = host.gpu.hooks3d;
const hookpost = host.gpu.hookpost;

pub const resolution: u32 = 256;
pub const max_sources: usize = 2048;
const max_rain_sources: usize = 32;
const staged_sources: usize = max_sources + 2 * max_rain_sources;
const dt: f32 = 1.0 / 60.0;
const wave_damping: f32 = 1.8;
const wave_speed: f32 = 2.25;
const max_height: f32 = 0.4;
const state_format = sdl.SDL_GPU_TEXTUREFORMAT_R16_FLOAT;
const state_usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
const source_buffer_bytes: u32 = @intCast(staged_sources * @sizeOf(Source));

/// One source instance. A negative radius marks a ring; strength remains signed and is an additive
/// height impulse in metres. The vertex shader expands each instance into a clipped world-space quad.
const Source = extern struct {
    x: f32,
    z: f32,
    signed_radius: f32,
    strength: f32,
};

const SourcePlan = struct {
    user_step: ?usize,
    offsets: [2]usize,
    counts: [2]usize,

    fn make(reset_latched: bool, steps: u2, user_count: usize, rain_count: [2]usize) SourcePlan {
        const user_step: ?usize = if (!reset_latched) 0 else if (steps > 1) 1 else null;
        const first = if (reset_latched or steps == 0) 0 else user_count + rain_count[0];
        const second = if (steps > 1) rain_count[1] + (if (user_step != null and user_step.? == 1) user_count else 0) else 0;
        return .{
            .user_step = user_step,
            .offsets = .{ 0, first },
            .counts = .{ first, second },
        };
    }
};

const SourceSlot = struct {
    vertices: *sdl.SDL_GPUBuffer,
    upload: *sdl.SDL_GPUTransferBuffer,

    fn release(slot: SourceSlot, device: *sdl.SDL_GPUDevice) void {
        sdl.SDL_ReleaseGPUTransferBuffer(device, slot.upload);
        sdl.SDL_ReleaseGPUBuffer(device, slot.vertices);
    }
};

const WaveUniform = extern struct {
    /// [minimum world x, minimum world z, maximum world x, maximum world z].
    rect: [4]f32,
    /// Fixed dt, damping per second, wave speed in metres/second, maximum absolute height.
    params: [4]f32,
    /// x enables the impulse texture; y enables the previous height after a reset.
    control: [4]f32,
};

const SourceVertexUniform = extern struct {
    rect: [4]f32,
    /// The smaller world-space texel dimension in x, y. Remaining values are reserved.
    texel: [4]f32,
};

/// Committed indices are separate from the frame's scratch outputs. Re-recording the same frame
/// (including Drawer.warm) always writes the same scratch slots. Only finish(true) rotates them.
const History = struct {
    previous: u2 = 0,
    current: u2 = 1,
    scratch: [2]u2 = .{ 2, 3 },
    previous_valid: bool = true,
    reset_pending: bool = false,
    reset_generation: u64 = 0,

    fn reset(h: *History) void {
        h.reset_pending = true;
        h.reset_generation +%= 1;
    }

    fn output(h: *const History, step: u1) u2 {
        return h.scratch[step];
    }

    fn inputs(h: *const History, step: u1) struct { previous: u2, current: u2 } {
        if (step == 0) return .{ .previous = h.previous, .current = h.current };
        return .{ .previous = h.current, .current = h.scratch[0] };
    }

    fn finish(h: *History, count: u2, was_reset: bool, reset_generation: u64, submitted: bool) u2 {
        if (!submitted or count == 0) return 0;
        const old_previous = h.previous;
        const old_current = h.current;
        if (count == 1) {
            h.previous = old_current;
            h.current = h.scratch[0];
            h.scratch[0] = old_previous;
            h.previous_valid = !was_reset;
        } else {
            h.previous = h.scratch[0];
            h.current = h.scratch[1];
            h.scratch = .{ old_previous, old_current };
            h.previous_valid = true;
        }
        if (was_reset and h.reset_generation == reset_generation) h.reset_pending = false;
        return count;
    }
};

/// Stable fixed-step water ripple simulation. The caller owns the struct at a stable address while
/// its frame callbacks are installed. Add user sources as events happen. At the frame boundary call
/// begin with zero, one or two elapsed fixed steps, add rain sources for those steps, then stage the
/// fenced slot, record before the scene, and call finish after the frame's submit decision.
pub const Ripple = struct {
    device: hooks.Device,
    state: [4]*sdl.SDL_GPUTexture,
    impulse: *sdl.SDL_GPUTexture,
    history: History = .{},
    sampler: *sdl.SDL_GPUSampler,
    wave_pipe: *sdl.SDL_GPUGraphicsPipeline,
    source_pipe: *sdl.SDL_GPUGraphicsPipeline,
    slots: [host.gpu.Drawer.frame_slot_count]SourceSlot,

    /// Gameplay and wake events survive zero-step and cancelled frames until a step is submitted.
    sources: [max_sources]Source = undefined,
    source_count: usize = 0,
    source_generation: u64 = 0,
    dropped_sources: u64 = 0,
    rain_sources: [2][max_rain_sources]Source = undefined,
    rain_count: [2]usize = .{ 0, 0 },
    staged_slot: ?usize = null,
    pending: bool = false,
    requested_steps: u2 = 0,
    produced_steps: u2 = 0,
    recorded: bool = false,
    recorded_reset: bool = false,
    recorded_reset_generation: u64 = 0,
    recorded_source_generation: u64 = 0,
    recorded_user_sources: usize = 0,
    /// Successful submitted step count.
    steps: u64 = 0,

    /// Creates all fixed GPU resources at a frame boundary. R16_FLOAT must support both sampling
    /// and color-target use; the supplied water map is created/managed by Water3d, not here.
    pub fn init(device: hooks.Device) !Ripple {
        if (hooks.Guard.composing()) return error.RippleCreatedWhileComposing;
        const boundary = hooks.Boundary.enter();
        defer boundary.leave();
        if (!sdl.SDL_GPUTextureSupportsFormat(device.handle, state_format, sdl.SDL_GPU_TEXTURETYPE_2D, state_usage)) return error.RippleUnsupported;

        var state: [4]*sdl.SDL_GPUTexture = undefined;
        var state_made: usize = 0;
        errdefer for (state[0..state_made]) |state_tex| sdl.SDL_ReleaseGPUTexture(device.handle, state_tex);
        for (&state) |*state_tex| {
            state_tex.* = try device.image(resolution, resolution, 1, state_format, state_usage, false);
            state_made += 1;
        }
        const impulse = try device.image(resolution, resolution, 1, state_format, state_usage, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, impulse);

        const sampler = sdl.SDL_CreateGPUSampler(device.handle, &.{
            .min_filter = sdl.SDL_GPU_FILTER_NEAREST,
            .mag_filter = sdl.SDL_GPU_FILTER_NEAREST,
            .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
            .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
        }) orelse return error.RippleSampler;
        errdefer sdl.SDL_ReleaseGPUSampler(device.handle, sampler);

        var slots: [host.gpu.Drawer.frame_slot_count]SourceSlot = undefined;
        var slot_made: usize = 0;
        errdefer for (slots[0..slot_made]) |slot| slot.release(device.handle);
        for (&slots) |*slot| {
            const vertices = try device.buffer(sdl.SDL_GPU_BUFFERUSAGE_VERTEX, source_buffer_bytes);
            errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, vertices);
            slot.* = .{
                .vertices = vertices,
                .upload = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, source_buffer_bytes),
            };
            slot_made += 1;
        }

        hooks.Guard.pipelineCreation();
        const fullscreen_vs = try hookpost.fullscreenVertex(device);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fullscreen_vs);
        const wave_fs = try hooks.shader(device, shaders.water_wave, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 4, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, wave_fs);
        const source_vs = try hooks.shader(device, shaders.water_source_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, source_vs);
        const source_fs = try hooks.shader(device, shaders.water_source, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, source_fs);

        const wave_pipe = try hookpost.fullscreenPipeline(device, fullscreen_vs, wave_fs, state_format);
        errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, wave_pipe);
        const source_pipe = try makeSourcePipeline(device, source_vs, source_fs);
        errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, source_pipe);

        // Fresh textures are undefined. Clear them once so the first finite-difference step has a
        // true rest state rather than driver-dependent contents.
        const cmd = try device.command();
        for (state) |state_tex| {
            const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
                .texture = state_tex,
                .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
                .store_op = sdl.SDL_GPU_STOREOP_STORE,
                .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            }, 1, null) orelse {
                _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
                return error.RippleClearPass;
            };
            sdl.SDL_EndGPURenderPass(pass);
        }
        if (!device.submit(cmd)) return error.RippleSubmit;

        return .{
            .device = device,
            .state = state,
            .impulse = impulse,
            .sampler = sampler,
            .wave_pipe = wave_pipe,
            .source_pipe = source_pipe,
            .slots = slots,
        };
    }

    pub fn deinit(r: *Ripple) void {
        const gpu = r.device.handle;
        for (r.slots) |slot| slot.release(gpu);
        sdl.SDL_ReleaseGPUGraphicsPipeline(gpu, r.source_pipe);
        sdl.SDL_ReleaseGPUGraphicsPipeline(gpu, r.wave_pipe);
        sdl.SDL_ReleaseGPUSampler(gpu, r.sampler);
        sdl.SDL_ReleaseGPUTexture(gpu, r.impulse);
        for (r.state) |state_tex| sdl.SDL_ReleaseGPUTexture(gpu, state_tex);
        r.* = undefined;
    }

    /// Start a frame with at most two fixed 1/60-second steps. User sources remain queued until
    /// a step containing them is submitted. Rain is re-supplied for each due tick by the caller.
    pub fn begin(r: *Ripple, step_count: u2) void {
        r.requested_steps = @min(step_count, 2);
        r.pending = r.requested_steps != 0;
        r.recorded = false;
        r.recorded_reset = false;
        r.produced_steps = 0;
        r.recorded_user_sources = 0;
        r.rain_count = .{ 0, 0 };
        r.staged_slot = null;
    }

    /// Queue one deterministic rain pock for a due simulation tick. Rain is frame-local and is
    /// regenerated after cancellation from the caller's uncommitted integer tick counter.
    pub fn addRain(r: *Ripple, step: u1, pos: [2]f32, radius: f32, strength: f32) void {
        const index: usize = step;
        if (!r.pending or index >= r.requested_steps) return;
        const source = makeSource(pos, radius, strength, false) orelse return;
        if (r.rain_count[index] == max_rain_sources) {
            r.dropped_sources +%= 1;
            return;
        }
        r.rain_sources[index][r.rain_count[index]] = source;
        r.rain_count[index] += 1;
        r.staged_slot = null;
    }

    /// Queue one world-space source. Ring radii are the ring's world-space radius; ordinary sources
    /// are soft discs. Overflow drops newest sources deterministically, with no runtime allocation.
    pub fn add(r: *Ripple, pos: [2]f32, radius: f32, strength: f32, ring: bool) void {
        const source = makeSource(pos, radius, strength, ring) orelse return;
        if (r.source_count == max_sources) {
            r.dropped_sources +%= 1;
            return;
        }
        r.sources[r.source_count] = source;
        r.source_count += 1;
        // A late add invalidates staging; the caller must stage again before recording.
        r.staged_slot = null;
    }

    /// Clear all committed and already queued history in the next submitted step. The clear is
    /// latched if a frame containing it is not submitted. New sources remain queued for the first
    /// non-reset step.
    pub fn reset(r: *Ripple) void {
        r.history.reset();
        r.source_generation +%= 1;
        r.source_count = 0;
        r.staged_slot = null;
    }

    /// Copy CPU sources into this already-fenced frame slot. Both buffers were created in `init`;
    /// this routine does no allocation and never cycles a GPU buffer.
    pub fn stage(r: *Ripple, frame_slot: usize) !void {
        if (!r.pending) return error.RippleNoPendingStep;
        if (frame_slot >= r.slots.len) return error.RippleFrameSlot;
        if (r.staged_slot == frame_slot) return;

        const reset_latched = r.history.reset_pending;
        const plan = SourcePlan.make(reset_latched, r.requested_steps, r.source_count, r.rain_count);
        const staged_count = plan.counts[0] + plan.counts[1];
        if (staged_count > staged_sources) return error.RippleSourceCount;

        const slot = r.slots[frame_slot];
        if (staged_count != 0) {
            const raw = sdl.SDL_MapGPUTransferBuffer(r.device.handle, slot.upload, false) orelse return error.RippleTransferMap;
            const dst: [*]Source = @ptrCast(@alignCast(raw));
            var cursor: usize = 0;
            if (plan.user_step != null and plan.user_step.? == 0 and r.source_count != 0) {
                @memcpy(dst[cursor .. cursor + r.source_count], r.sources[0..r.source_count]);
                cursor += r.source_count;
            }
            if (!reset_latched and r.rain_count[0] != 0) {
                @memcpy(dst[cursor .. cursor + r.rain_count[0]], r.rain_sources[0][0..r.rain_count[0]]);
                cursor += r.rain_count[0];
            }
            if (plan.user_step != null and plan.user_step.? == 1 and r.source_count != 0) {
                @memcpy(dst[cursor .. cursor + r.source_count], r.sources[0..r.source_count]);
                cursor += r.source_count;
            }
            if (r.requested_steps > 1 and r.rain_count[1] != 0) {
                @memcpy(dst[cursor .. cursor + r.rain_count[1]], r.rain_sources[1][0..r.rain_count[1]]);
            }
            sdl.SDL_UnmapGPUTransferBuffer(r.device.handle, slot.upload);
        }
        r.staged_slot = frame_slot;
    }

    /// Record the fixed wave step and additive source splats before the scene. `rect` is the water
    /// map's [minimum x, minimum z, maximum x, maximum z] world rectangle. The map's R channel is
    /// sampled in both passes; height propagation and source rings therefore stop on dry texels.
    pub fn record(r: *Ripple, cmd: *sdl.SDL_GPUCommandBuffer, frame_slot: usize, water_map: *sdl.SDL_GPUTexture, rect: [4]f32) !void {
        if (!r.pending) return error.RippleNoPendingStep;
        if (frame_slot >= r.slots.len or r.staged_slot != frame_slot) return error.RippleNotStaged;
        if (!validRect(rect)) return error.RippleRect;
        r.recorded = false;
        r.recorded_reset = r.history.reset_pending;
        r.recorded_reset_generation = r.history.reset_generation;
        r.recorded_source_generation = r.source_generation;

        const plan = SourcePlan.make(r.recorded_reset, r.requested_steps, r.source_count, r.rain_count);
        r.recorded_user_sources = if (plan.user_step != null) r.source_count else 0;
        for (0..r.requested_steps) |step_index| {
            const step: u1 = @intCast(step_index);
            const out = r.history.output(step);
            if (r.recorded_reset and step == 0) {
                // Clear only scratch: cancellation and warm re-encoding cannot modify the
                // committed history. Later steps in this same frame propagate from this zero.
                try clearPass(cmd, r.state[out]);
                continue;
            }

            const inputs = r.history.inputs(step);
            const batch_count = plan.counts[step];
            var impulse = r.state[inputs.current];
            if (batch_count != 0) {
                const slot = r.slots[frame_slot];
                const copy = sdl.SDL_BeginGPUCopyPass(cmd) orelse return error.RippleCopyPass;
                const byte_count: u32 = @intCast(batch_count * @sizeOf(Source));
                const source_offset: u32 = @intCast(plan.offsets[step] * @sizeOf(Source));
                sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.upload, .offset = source_offset }, &.{ .buffer = slot.vertices, .offset = 0, .size = byte_count }, false);
                sdl.SDL_EndGPUCopyPass(copy);
                const source_uniform: SourceVertexUniform = .{
                    .rect = rect,
                    .texel = .{ (rect[2] - rect[0]) / @as(f32, @floatFromInt(resolution)), (rect[3] - rect[1]) / @as(f32, @floatFromInt(resolution)), 0, 0 },
                };
                if (!sourcePass(cmd, r.impulse, water_map, slot.vertices, batch_count, r.sampler, r.source_pipe, &source_uniform)) return error.RippleSourcePass;
                impulse = r.impulse;
            }
            const previous_valid = if (step == 0) r.history.previous_valid else !r.recorded_reset;
            const uniform: WaveUniform = .{
                .rect = rect,
                .params = .{ dt, wave_damping, wave_speed, max_height },
                .control = .{ @floatFromInt(@intFromBool(batch_count != 0)), @floatFromInt(@intFromBool(previous_valid)), 0, 0 },
            };
            if (!wavePass(cmd, r.state[out], r.state[inputs.current], r.state[inputs.previous], water_map, impulse, r.sampler, r.wave_pipe, &uniform)) return error.RippleWavePass;
        }
        r.produced_steps = r.requested_steps;
        r.recorded = true;
    }

    /// Commit only state whose complete record was submitted. An unsubmitted frame leaves indices,
    /// counters and a requested reset unchanged, so retry starts from the same exact history.
    pub fn finish(r: *Ripple, submitted: bool) void {
        const committed = r.history.finish(
            r.produced_steps,
            r.recorded_reset,
            r.recorded_reset_generation,
            submitted and r.pending and r.recorded,
        );
        if (committed != 0) {
            r.steps +%= committed;
            if (r.recorded_source_generation == r.source_generation) {
                const consumed = @min(r.recorded_user_sources, r.source_count);
                if (consumed != 0) {
                    std.mem.copyForwards(Source, r.sources[0 .. r.source_count - consumed], r.sources[consumed..r.source_count]);
                    r.source_count -= consumed;
                }
            }
        }
        r.pending = false;
        r.recorded = false;
        r.recorded_reset = false;
        r.produced_steps = 0;
        r.recorded_user_sources = 0;
        r.staged_slot = null;
    }

    /// The height state for this frame: recorded output while pending, otherwise the last commit.
    pub fn texture(r: *const Ripple) *sdl.SDL_GPUTexture {
        if (r.pending and r.recorded and r.produced_steps != 0) return r.state[r.history.output(@intCast(r.produced_steps - 1))];
        return r.state[r.history.current];
    }

    /// Allocated GPU storage owned by Ripple, excluding driver-private pipeline and sampler storage.
    pub fn bytes(_: *const Ripple) u64 {
        const n: u64 = resolution;
        const slot_count: u64 = @intCast(host.gpu.Drawer.frame_slot_count);
        const textures = 5 * n * n * 2;
        const slots = slot_count * 2 * @as(u64, source_buffer_bytes);
        return textures + slots;
    }
};

fn validRect(rect: [4]f32) bool {
    for (rect) |v| if (!std.math.isFinite(v)) return false;
    return rect[2] > rect[0] and rect[3] > rect[1];
}

fn makeSource(pos: [2]f32, radius: f32, strength: f32, ring: bool) ?Source {
    if (!std.math.isFinite(pos[0]) or !std.math.isFinite(pos[1]) or !std.math.isFinite(radius) or !std.math.isFinite(strength)) return null;
    const bounded_radius = std.math.clamp(@abs(radius), 0.02, 128.0);
    const bounded_strength = std.math.clamp(strength, -0.1, 0.1);
    if (@abs(bounded_strength) < 1e-6) return null;
    return .{
        .x = pos[0],
        .z = pos[1],
        .signed_radius = if (ring) -bounded_radius else bounded_radius,
        .strength = bounded_strength,
    };
}

fn clearPass(cmd: *sdl.SDL_GPUCommandBuffer, texture: *sdl.SDL_GPUTexture) !void {
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
        .texture = texture,
        .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
        .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    }, 1, null) orelse return error.RippleClearPass;
    sdl.SDL_EndGPURenderPass(pass);
}

fn wavePass(cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, current: *sdl.SDL_GPUTexture, previous: *sdl.SDL_GPUTexture, water_map: *sdl.SDL_GPUTexture, impulse: *sdl.SDL_GPUTexture, sampler: *sdl.SDL_GPUSampler, pipe: *sdl.SDL_GPUGraphicsPipeline, uniform: *const WaveUniform) bool {
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
        .texture = target,
        .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
    }, 1, null) orelse return false;
    defer sdl.SDL_EndGPURenderPass(pass);
    sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
    const bindings = [_]sdl.SDL_GPUTextureSamplerBinding{
        .{ .texture = current, .sampler = sampler },
        .{ .texture = previous, .sampler = sampler },
        .{ .texture = water_map, .sampler = sampler },
        .{ .texture = impulse, .sampler = sampler },
    };
    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, bindings.len);
    sdl.SDL_PushGPUFragmentUniformData(cmd, 0, uniform, @sizeOf(WaveUniform));
    sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
    return true;
}

fn sourcePass(cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, water_map: *sdl.SDL_GPUTexture, vertices: *sdl.SDL_GPUBuffer, count: usize, sampler: *sdl.SDL_GPUSampler, pipe: *sdl.SDL_GPUGraphicsPipeline, uniform: *const SourceVertexUniform) bool {
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
        .texture = target,
        .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
        .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    }, 1, null) orelse return false;
    defer sdl.SDL_EndGPURenderPass(pass);
    sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
    sdl.SDL_BindGPUVertexBuffers(pass, 0, &[1]sdl.SDL_GPUBufferBinding{.{ .buffer = vertices, .offset = 0 }}, 1);
    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &[1]sdl.SDL_GPUTextureSamplerBinding{.{ .texture = water_map, .sampler = sampler }}, 1);
    sdl.SDL_PushGPUVertexUniformData(cmd, 0, uniform, @sizeOf(SourceVertexUniform));
    sdl.SDL_DrawGPUPrimitives(pass, 4, @intCast(count), 0, 0);
    return true;
}

fn makeSourcePipeline(device: hooks.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader) !*sdl.SDL_GPUGraphicsPipeline {
    hooks.Guard.pipelineCreation();
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{
        .format = state_format,
        .blend_state = .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .enable_color_write_mask = true,
            .color_write_mask = sdl.SDL_GPU_COLORCOMPONENT_R,
        },
    }};
    const buffers = [_]sdl.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Source),
        .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_INSTANCE,
        .instance_step_rate = 0,
    }};
    const attributes = [_]sdl.SDL_GPUVertexAttribute{.{
        .location = 0,
        .buffer_slot = 0,
        .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4,
        .offset = 0,
    }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .vertex_input_state = .{
            .vertex_buffer_descriptions = &buffers,
            .num_vertex_buffers = buffers.len,
            .vertex_attributes = &attributes,
            .num_vertex_attributes = attributes.len,
        },
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.RipplePipeline;
}

test "ripple history commits submitted work and preserves cancelled work" {
    var r: Ripple = .{
        .device = undefined,
        .state = undefined,
        .impulse = undefined,
        .sampler = undefined,
        .wave_pipe = undefined,
        .source_pipe = undefined,
        .slots = undefined,
    };

    r.add(.{ 1, 2 }, 0.25, 0.04, false);
    r.begin(0);
    r.finish(true);
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expectEqual(@as(u64, 0), r.steps);
    r.begin(1);
    r.finish(true); // A frame may reserve a step and then skip its water layer.
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expectEqual(@as(u64, 0), r.steps);

    // Repeated warm encodings select the same scratch output and leave committed indices alone.
    r.begin(1);
    const first = r.history.output(0);
    const initial = r.history;
    for (0..3) |_| {
        try std.testing.expectEqual(first, r.history.output(0));
        try std.testing.expectEqual(initial.previous, r.history.previous);
        try std.testing.expectEqual(initial.current, r.history.current);
        try std.testing.expectEqual(initial.scratch, r.history.scratch);
    }
    r.recorded = true;
    r.recorded_reset = false;
    r.recorded_source_generation = r.source_generation;
    r.recorded_user_sources = r.source_count;
    r.produced_steps = 1;
    r.finish(false);
    try std.testing.expectEqual(@as(u64, 0), r.steps);
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expectEqual(initial.previous, r.history.previous);
    try std.testing.expectEqual(initial.current, r.history.current);
    try std.testing.expectEqual(initial.scratch, r.history.scratch);

    // Retry the same output and submit it; one source batch is consumed exactly once.
    r.begin(1);
    try std.testing.expectEqual(first, r.history.output(0));
    r.recorded = true;
    r.recorded_reset = false;
    r.recorded_source_generation = r.source_generation;
    r.recorded_user_sources = r.source_count;
    r.produced_steps = 1;
    r.finish(true);
    try std.testing.expectEqual(@as(u64, 1), r.steps);
    try std.testing.expectEqual(@as(usize, 0), r.source_count);
    try std.testing.expectEqual(@as(u2, 1), r.history.previous);
    try std.testing.expectEqual(@as(u2, 2), r.history.current);
    try std.testing.expectEqual([2]u2{ 0, 3 }, r.history.scratch);

    r.begin(2);
    const pair = r.history.scratch;
    for (0..3) |_| {
        try std.testing.expectEqual(pair[0], r.history.output(0));
        try std.testing.expectEqual(pair[1], r.history.output(1));
        try std.testing.expectEqual(@as(u2, 2), r.history.current);
    }
    r.recorded = true;
    r.recorded_reset = false;
    r.recorded_source_generation = r.source_generation;
    r.produced_steps = 2;
    r.finish(true);
    try std.testing.expectEqual(@as(u64, 3), r.steps);
    try std.testing.expectEqual(@as(u2, 0), r.history.previous);
    try std.testing.expectEqual(@as(u2, 3), r.history.current);
    try std.testing.expectEqual([2]u2{ 1, 2 }, r.history.scratch);

    r.add(.{ 3, 4 }, 0.5, 0.03, true);
    r.reset();
    try std.testing.expectEqual(@as(usize, 0), r.source_count);
    r.add(.{ 5, 6 }, 0.3, 0.05, false);
    const reset_indices = r.history;

    // A cancelled reset step neither rotates history nor clears its latch or later source.
    r.begin(1);
    r.recorded = true;
    r.recorded_reset = true;
    r.recorded_reset_generation = r.history.reset_generation;
    r.recorded_source_generation = r.source_generation;
    r.produced_steps = 1;
    r.finish(false);
    try std.testing.expect(r.history.reset_pending);
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expectEqual(reset_indices.previous, r.history.previous);
    try std.testing.expectEqual(reset_indices.current, r.history.current);
    try std.testing.expectEqual(reset_indices.scratch, r.history.scratch);

    // Submit the reset-only step: queued sources remain for the next non-reset step.
    r.begin(1);
    r.recorded = true;
    r.recorded_reset = true;
    r.recorded_reset_generation = r.history.reset_generation;
    r.recorded_source_generation = r.source_generation;
    r.produced_steps = 1;
    r.finish(true);
    try std.testing.expect(!r.history.reset_pending);
    try std.testing.expect(!r.history.previous_valid);
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expectEqual(@as(u64, 4), r.steps);

    r.begin(1);
    r.recorded = true;
    r.recorded_reset = false;
    r.recorded_source_generation = r.source_generation;
    r.recorded_user_sources = r.source_count;
    r.produced_steps = 1;
    r.finish(true);
    try std.testing.expectEqual(@as(usize, 0), r.source_count);
    try std.testing.expectEqual(@as(u64, 5), r.steps);

    // A reset between recording and finish clears the old queue but cannot consume a newly added
    // source when the already-recorded frame is submitted.
    r.add(.{ 7, 8 }, 0.4, 0.02, false);
    r.begin(1);
    r.recorded = true;
    r.recorded_reset = false;
    r.recorded_reset_generation = r.history.reset_generation;
    r.recorded_source_generation = r.source_generation;
    r.recorded_user_sources = r.source_count;
    r.produced_steps = 1;
    r.reset();
    r.add(.{ 9, 10 }, 0.2, 0.03, false);
    r.finish(true);
    try std.testing.expectEqual(@as(usize, 1), r.source_count);
    try std.testing.expect(r.history.reset_pending);
}

test "ripple source batches defer user sources until a non-reset step" {
    const normal = SourcePlan.make(false, 2, 3, .{ 5, 7 });
    try std.testing.expectEqual(@as(?usize, 0), normal.user_step);
    try std.testing.expectEqual([2]usize{ 8, 7 }, normal.counts);
    try std.testing.expectEqual([2]usize{ 0, 8 }, normal.offsets);

    const reset_two = SourcePlan.make(true, 2, 3, .{ 5, 7 });
    try std.testing.expectEqual(@as(?usize, 1), reset_two.user_step);
    try std.testing.expectEqual([2]usize{ 0, 10 }, reset_two.counts);
    try std.testing.expectEqual([2]usize{ 0, 0 }, reset_two.offsets);

    const reset_one = SourcePlan.make(true, 1, 3, .{ 5, 7 });
    try std.testing.expectEqual(@as(?usize, null), reset_one.user_step);
    try std.testing.expectEqual([2]usize{ 0, 0 }, reset_one.counts);
    try std.testing.expectEqual([2]usize{ 0, 0 }, reset_one.offsets);
}
