const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../../root.zig").sdl;
pub const pipeline_cache = @import("pipeline_cache.zig");
pub const gpu_timing = @import("gpu_timing.zig");
/// Present mode switching and the GPU clock sampler used while a measurement runs.
pub const clock = @import("clock.zig");
const hostlog = @import("../log.zig");
const perf_hint = @import("../perf_hint.zig");
const process_env = @import("../process_env.zig");

const VulkanDevices = opaque {};
extern fn gk_probe_vulkan() ?*VulkanDevices;
extern fn gk_vulkan_atlas_limit(probe: *const VulkanDevices, selected: [*:0]const u8, max_layers: *u32) bool;
extern fn gk_vulkan_clip_distance(probe: *const VulkanDevices) bool;
extern fn gk_vulkan_compute_limit(probe: *const VulkanDevices, selected: [*:0]const u8) u32;
/// SDL's default assertion handler asks on stdin or in a message box, which hangs a test or a tool run that has no one to
/// answer (SDL GPU debug mode asserts on bad viewports, scissors and the like). In debug builds this installs a handler
/// that logs the assertion and aborts when the process is headless (the offscreen or dummy video driver, or no visible
/// window: macOS headless runs use hidden Cocoa windows), and defers to SDL's default (the box) when a window is visible.
/// A debug desktop game whose windows are all hidden therefore aborts on an assertion instead of showing the box. Idempotent; `Device.init` calls it before any GPU work.
pub fn failFastAssertions() void {
    if (builtin.mode != .debug) return;
    if (default_handler != null) return;
    default_handler = sdl.SDL_GetDefaultAssertionHandler();
    sdl.SDL_SetAssertionHandler(assertionHandler, null);
}
var default_handler: sdl.SDL_AssertionHandler = null;

/// The offscreen or dummy video driver (or none): tests, tools and scripted runs that have no display.
pub fn headlessVideoDriver() bool {
    const driver = sdl.SDL_GetCurrentVideoDriver() orelse return true;
    return std.mem.eql(u8, std.mem.span(driver), "offscreen") or std.mem.eql(u8, std.mem.span(driver), "dummy");
}

fn headless() bool {
    if (headlessVideoDriver()) return true;
    var count: c_int = 0;
    const windows = sdl.SDL_GetWindows(&count);
    defer sdl.SDL_free(@ptrCast(windows));
    // A hidden window cannot show the default assertion box (macOS tools run hidden Cocoa windows, see `GK_HEADLESS_VIDEO_DRIVER`).
    for (0..@intCast(count)) |i| if (sdl.SDL_GetWindowFlags(windows[i]) & sdl.SDL_WINDOW_HIDDEN == 0) return false;
    return true;
}

fn assertionHandler(data: [*c]const sdl.SDL_AssertData, userdata: ?*anyopaque) callconv(.c) sdl.SDL_AssertState {
    if (!headless()) return default_handler.?(data, userdata);
    const d = data.*;
    std.debug.print("SDL assertion failed: {s} ({s}:{d} in {s})\n", .{ d.condition, d.filename, d.linenum, d.function });
    return sdl.SDL_ASSERTION_ABORT;
}

/// What the GPU layer did, counted process-wide (one device). Writers may be any thread (worker loads), so they add
/// atomically through `bump`; the profiler reads on the frame thread and only needs monotonic values.
pub const Counters = struct {
    /// Command buffers acquired / submitted (a cancelled one counts only as acquired).
    command_buffers: u64 = 0,
    submits: u64 = 0,
    /// Textures created through `Device.image*`, and the bytes they were created with (all mip levels, block-aware).
    textures_created: u64 = 0,
    texture_bytes_created: u64 = 0,
    /// Counts only buffers created through `Device.buffer` and `Device.transfer`. Direct `SDL_CreateGPUBuffer` calls are excluded.
    buffers_created: u64 = 0,
    /// Graphics pipelines created by the drawer's sprite, glyph, material, mask and particle sets (`pipeline.create`): a game that never
    /// asks for an opt-in feature (masks, particle materials) creates none of that feature's.
    pipelines_created: u64 = 0,
    /// GPU creates or submits attempted inside the compose window outside a frame boundary, or a texture created while
    /// one of our command buffers was being recorded: a bug in the caller.
    violations: u64 = 0,
    /// GPU calls that failed (create, acquire, submit, swapchain, fence): each one is logged with SDL's error.
    failures: u64 = 0,
    /// Profiler only (`host.profiler`): nanoseconds the CPU blocked on frame fences, and the sum and number of
    /// submit-to-observed-signal latencies. Left at zero when the profiler is compiled out.
    fence_wait_ns: u64 = 0,
    /// Profiler only: nanoseconds the drawer was blocked in the swapchain acquire or the presenting submit: vsync,
    /// compositor or GPU back-pressure (on lavapipe, the software rasteriser). Window frames only. Not work:
    /// `FrameStats.cpu_ns` excludes it.
    present_wait_ns: u64 = 0,
    gpu_latency_ns: u64 = 0,
    gpu_samples: u64 = 0,
};
pub var counters: Counters = .{};

/// Adds to a counter field from any thread.
pub fn bump(field: *u64, n: u64) void {
    _ = @atomicRmw(u64, field, .Add, n, .monotonic);
}

/// Failed GPU calls and device loss. Every failure logs SDL's error; once SDL reports the device lost (a Vulkan
/// `VK_ERROR_DEVICE_LOST` out of a submit, acquire or fence call) the host stops issuing GPU work: `Device` entry
/// points and the drawer's frame return `error.DeviceLost` without touching the driver, and the log says so once.
pub const Health = struct {
    var lost_flag: std.atomic.Value(bool) = .init(false);
    /// Tests that provoke failures set this to log them below error level (the test runner fails on logged errors).
    pub var quiet: bool = false;

    /// Test builds only: the next N texture creations fail as if the driver refused them.
    pub var inject_create_failures: u32 = 0;
    /// Test builds only: the next N command buffer acquisitions fail.
    pub var inject_command_failures: u32 = 0;
    /// Test builds only: the next N transfer buffer creations fail.
    pub var inject_transfer_failures: u32 = 0;
    /// Test builds only: the next N vertex or other GPU buffer creations fail.
    pub var inject_buffer_failures: u32 = 0;

    /// `inline`, so that a hardened build's log address is in the caller (docs/host.md "Hardened builds").
    pub inline fn report(comptime fmt: []const u8, args: anytype) void {
        if (quiet) hostlog.scoped(.default).debug(fmt, args) else hostlog.scoped(.default).err(fmt, args);
    }

    pub fn lost() bool {
        return lost_flag.load(.acquire);
    }

    /// Logs `what` failed with SDL's error and counts it; marks the device lost when the error says so.
    pub fn failed(what: []const u8) void {
        const err = std.mem.span(sdl.SDL_GetError());
        bump(&counters.failures, 1);
        report("GPU {s} failed: {s}", .{ what, err });
        if (isDeviceLoss(err)) markLost(what);
    }

    pub fn markLost(what: []const u8) void {
        if (lost_flag.swap(true, .acq_rel)) return;
        report("GPU device lost during {s}: no further GPU calls will be made; restart the app", .{what});
    }

    /// For tests that provoke a loss.
    pub fn reset() void {
        lost_flag.store(false, .release);
    }
};

/// Does an SDL error string report a lost device? Vulkan names it `VK_ERROR_DEVICE_LOST`; Metal reports a removed or
/// lost device in prose.
pub fn isDeviceLoss(message: []const u8) bool {
    return std.ascii.findIgnoreCase(message, "DEVICE_LOST") != null or
        std.ascii.findIgnoreCase(message, "device lost") != null or
        std.ascii.findIgnoreCase(message, "device removed") != null;
}

/// The compose window (docs/host.md "No GPU creation mid-frame"): the host opens it around `Game.frame`; the drawer
/// closes it for the frame boundary work (`Boundary`). A texture or command buffer made or submitted while the window
/// is open and no boundary is active is a violation. The state is per thread: only the thread composing the frame is
/// held to it, worker loads (which build their own textures eagerly) are not.
///
/// Why: a Mali device faulted in `vkEndCommandBuffer` under SDL's per-texture barrier submit while the game was
/// composing. The cause is a hypothesis, not a confirmed diagnosis; the SDL Vulkan patch (docs/host.md "SDL Vulkan
/// patch") removes that submit (the transition is recorded at submit time, in a preamble command buffer, never mid-frame),
/// and the guard keeps any GPU creation out of the compose window regardless.
pub const Guard = struct {
    pub threadlocal var compose_open: bool = false;
    threadlocal var boundary_depth: u32 = 0;
    /// Debug builds panic on a violation, release builds only count it. Tests that provoke one clear this.
    pub var panic_on_violation: bool = builtin.mode == .debug;
    /// The drawer is recording the frame's command buffer (`renderTarget`, acquire to submit) on this thread.
    pub threadlocal var frame_recording: bool = false;

    pub fn composing() bool {
        return compose_open and boundary_depth == 0;
    }

    fn check(what: []const u8) void {
        if (!composing()) return;
        bump(&counters.violations, 1);
        if (panic_on_violation) std.debug.panic("GPU {s} during frame compose: request it through the Drawer loaders, which defer it to the frame boundary (docs/host.md)", .{what});
    }

    /// Material pipelines are built at registration, init or warm; one built while composing a frame is a violation.
    pub fn pipelineCreation() void {
        check("pipeline creation");
    }

    /// Like `pipelineCreation`, for code that builds pipelines lazily on first use (Effekseer): counts the violation but never
    /// panics, so a game that has not warmed yet keeps its behaviour and the counter (`gpu_counters.violations`) shows it.
    /// It also counts while the drawer records the frame's command buffer (`frame_recording`): `Drawer.present` closes the
    /// compose window before external layers draw, and that is where such a pipeline gets created.
    pub fn pipelineCreationLazy() void {
        if (composing() or frame_recording) bump(&counters.violations, 1);
    }

    /// Keep allocations out of the frame's command buffer recording window.
    fn checkCreate(what: []const u8) void {
        check(what);
        if (!frame_recording) return;
        bump(&counters.violations, 1);
        if (panic_on_violation) std.debug.panic("GPU {s} while a command buffer is being recorded (docs/host.md)", .{what});
    }
};

/// Work the drawer does at the frame boundary, where creating and submitting is allowed.
pub const Boundary = struct {
    pub fn enter() Boundary {
        Guard.boundary_depth += 1;
        return .{};
    }
    pub fn leave(_: Boundary) void {
        Guard.boundary_depth -= 1;
    }
};

pub const rgba = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
pub const coverage = sdl.SDL_GPU_TEXTUREFORMAT_R8_UNORM;

/// Whether a Vulkan device name is Mesa's llvmpipe software rasteriser (lavapipe reports itself so).
fn isLlvmpipe(gpu_name: []const u8) bool {
    return std.ascii.findIgnoreCase(gpu_name, "llvmpipe") != null;
}

test "isLlvmpipe matches the lavapipe device name only" {
    try std.testing.expect(isLlvmpipe("llvmpipe (LLVM 22.1.8, 256 bits)"));
    try std.testing.expect(!isLlvmpipe("NVIDIA GeForce RTX 3060"));
}

pub const Device = struct {
    handle: *sdl.SDL_GPUDevice,
    metal: bool,
    max_array_layers: u32,
    /// Most threads in one compute workgroup (Vulkan guarantees only 128), 0 when unknown. Metal allows 1024.
    max_compute_threads: u32,
    /// Vertex stages write `gl_ClipDistance` (the wading clip, docs/3d.md "Wading clip"): only when `Options.wading_clip` asked for it and the
    /// backend can (always on Metal; on Vulkan when every feature-capable, conformant device SDL could pick has `shaderClipDistance`, which
    /// `initWith` then enables). Off, the wade flag is ignored and the pipelines use the vertex shaders GabKit shipped before: no extra
    /// vertex output, no SPIR-V capability the device may lack, and the Vulkan feature is not requested.
    clip_distance: bool = false,
    /// The swapchain format of the window claimed for this device, set by the host app right after the claim (invalid without a window). A
    /// drawer built before its first frame builds its 3D pipelines for it (`Drawer.prepareLights`), so a loading screen warms the right ones.
    window_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,

    pub const Options = struct {
        /// Opt in to the wading clip (docs/3d.md "Wading clip"). Costs one clip float per vertex on every 3D draw, and a varying on Metal.
        wading_clip: bool = false,
        /// The app's writable directory (`SDL_GetPrefPath`): Vulkan keeps a pipeline cache file there across launches
        /// (docs/host.md "Pipeline cache"). Null and Metal leave the cache off; the host app passes null under a headless video
        /// driver (`Device.videoIsHeadless`), where a cache would only make runs depend on earlier ones.
        pipeline_cache_dir: ?[]const u8 = null,
        /// The pipeline cache file is bound to this build (the app's version string): another one drops it.
        pipeline_cache_build: []const u8 = "",
        /// Create the Vulkan timestamp pools behind per-pass GPU timing (docs/host.md "GPU pass timing"). The host app sets it when the profiler is
        /// compiled in and the video driver is not headless; tools and tests opt in. Metal ignores it.
        gpu_timing: bool = false,
    };

    /// SDL_GetError carries a diagnostic usable by the game's startup UI.
    pub fn init() !Device {
        return initWith(.{});
    }

    /// `init` with options chosen once, before the device exists.
    pub fn initWith(options: Options) !Device {
        failFastAssertions();
        const metal = builtin.os.tag == .ios or builtin.os.tag == .macos;
        const probe: ?*VulkanDevices = if (metal) null else gk_probe_vulkan() orelse return error.GpuUnavailable;
        defer if (probe) |devices| sdl.SDL_free(devices);
        const props = sdl.SDL_CreateProperties();
        if (props == 0) return error.GpuProperties;
        var clip_distance = metal and options.wading_clip;
        defer sdl.SDL_DestroyProperties(props);
        var vulkan: sdl.SDL_GPUVulkanOptions = .{ .vulkan_api_version = (1 << 22) | (1 << 12) };
        if (!sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_DEBUGMODE_BOOLEAN, builtin.mode == .debug)) return error.GpuProperties;
        if (!sdl.SDL_SetStringProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_NAME_STRING, if (metal) "metal" else "vulkan") or
            !sdl.SDL_SetBooleanProperty(props, if (metal) sdl.SDL_PROP_GPU_DEVICE_CREATE_SHADERS_MSL_BOOLEAN else sdl.SDL_PROP_GPU_DEVICE_CREATE_SHADERS_SPIRV_BOOLEAN, true))
            return error.GpuProperties;
        if (!metal) {
            if (!sdl.SDL_SetPointerProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_VULKAN_OPTIONS_POINTER, &vulkan))
                return error.GpuProperties;
            for ([_][*:0]const u8{
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_DEPTH_CLAMPING_BOOLEAN,
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_INDIRECT_DRAW_FIRST_INSTANCE_BOOLEAN,
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_ANISOTROPY_BOOLEAN,
            }) |feature| {
                if (!sdl.SDL_SetBooleanProperty(props, feature, false)) return error.GpuProperties;
            }
            // Clip distance is requested only on an opt-in and only where no candidate lacks it, so the choice of device does not change
            // (and a device without it keeps running, with the wading clip ignored).
            clip_distance = options.wading_clip and gk_vulkan_clip_distance(probe.?);
            if (!sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_CLIP_DISTANCE_BOOLEAN, clip_distance)) return error.GpuProperties;
        }

        const cached = !metal and options.pipeline_cache_dir != null;
        if (cached) pipeline_cache.prepare(options.pipeline_cache_dir.?, options.pipeline_cache_build);
        const handle = sdl.SDL_CreateGPUDeviceWithProperties(props) orelse {
            if (cached) pipeline_cache.abandon();
            var detail: [512]u8 = undefined;
            _ = sdl.SDL_strlcpy(&detail, sdl.SDL_GetError(), detail.len);
            _ = sdl.SDL_SetError("%s required: %s", if (metal) @as([*:0]const u8, "Metal") else "Vulkan 1.1", &detail);
            return error.GpuUnavailable;
        };
        errdefer sdl.SDL_DestroyGPUDevice(handle);
        if (cached) pipeline_cache.attach(handle);
        if (!metal and options.gpu_timing) gpu_timing.attach(handle);
        errdefer gpu_timing.detachDevice(handle);
        if (!sdl.SDL_GPUTextureSupportsFormat(handle, coverage, sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER) or
            !sdl.SDL_GPUTextureSupportsFormat(handle, rgba, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER | sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET))
        {
            _ = sdl.SDL_SetError("GPU requires sampled R8 array textures and RGBA8 color targets");
            return error.GpuUnavailable;
        }
        var device: Device = .{ .handle = handle, .metal = metal, .max_array_layers = 2048, .max_compute_threads = if (metal) 1024 else 0, .clip_distance = clip_distance }; // Metal array texture limit.
        if (probe) |devices| {
            if (!gk_vulkan_atlas_limit(devices, device.name(), &device.max_array_layers)) return error.GpuUnavailable;
            device.max_compute_threads = gk_vulkan_compute_limit(devices, device.name());
        }
        // The visual regression gate sets GK_REQUIRE_SOFTWARE_GPU=1 so a render on a real GPU (different pixels) fails
        // instead of being compared. Only the exact value "1" turns it on (docs/shot-gate.md).
        if (process_env.is("GK_REQUIRE_SOFTWARE_GPU", "1")) {
            const gpu_name = std.mem.span(device.name());
            if (!isLlvmpipe(gpu_name)) {
                _ = sdl.SDL_SetError("GK_REQUIRE_SOFTWARE_GPU=1 but the GPU is \"%s\", not llvmpipe (Mesa lavapipe)", gpu_name.ptr);
                hostlog.line(.warn, "%s", .{sdl.SDL_GetError()});
                return error.GpuUnavailable;
            }
        }
        return device;
    }

    pub fn deinit(device: *Device) void {
        pipeline_cache.shutdown(device.handle);
        gpu_timing.detachDevice(device.handle);
        sdl.SDL_DestroyGPUDevice(device.handle);
        device.* = undefined;
    }

    pub const videoIsHeadless = headlessVideoDriver;
    /// The `gk-ctl get gpu` answer: the pipeline cache's loaded and saved bytes, then the per-pass GPU timing.
    pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
        try w.writeAll("{");
        try pipeline_cache.writeJson(w);
        try w.writeAll(",");
        try gpu_timing.writeJson(w);
        try w.writeAll(",");
        try clock.writeJson(w);
        try w.writeAll("}");
    }

    /// Writes the Vulkan pipeline cache to its file when it grew since the last load or save; nothing when the cache is off.
    /// Main thread: lifecycle background and quit. Waits for a warm save that is running.
    pub fn savePipelineCache(device: Device) void {
        pipeline_cache.save(device.handle);
    }

    /// Once per frame on the frame thread, after present: saves the pipeline cache on a worker thread once no new pipeline
    /// has appeared for `pipeline_cache.warm_frames` frames. One atomic load per frame; nothing when the cache is off.
    pub fn tickPipelineCache(device: Device) void {
        pipeline_cache.tick(device.handle);
    }

    pub fn name(device: Device) [*:0]const u8 {
        return sdl.SDL_GetStringProperty(sdl.SDL_GetGPUDeviceProperties(device.handle), sdl.SDL_PROP_GPU_DEVICE_NAME_STRING, "unknown");
    }

    pub fn image(device: Device, width: u32, height: u32, layers: u32, format: sdl.SDL_GPUTextureFormat, usage: sdl.SDL_GPUTextureUsageFlags, array: bool) !*sdl.SDL_GPUTexture {
        return device.imageWithLevels(width, height, layers, format, usage, array, 1);
    }

    pub fn imageWithLevels(device: Device, width: u32, height: u32, layers: u32, format: sdl.SDL_GPUTextureFormat, usage: sdl.SDL_GPUTextureUsageFlags, array: bool, levels: u32) !*sdl.SDL_GPUTexture {
        return device.texture(.{
            .type = if (array) sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY else sdl.SDL_GPU_TEXTURETYPE_2D,
            .format = format,
            .usage = usage,
            .width = width,
            .height = height,
            .layer_count_or_depth = layers,
            .num_levels = levels,
        });
    }

    /// Creates any texture through the guard and the counters; every texture the host makes goes through here.
    pub fn texture(device: Device, info: sdl.SDL_GPUTextureCreateInfo) !*sdl.SDL_GPUTexture {
        if (Health.lost()) return error.DeviceLost;
        Guard.checkCreate("texture creation");
        if (builtin.is_test and Health.inject_create_failures > 0) {
            Health.inject_create_failures -= 1;
            _ = sdl.SDL_SetError("injected texture failure");
            Health.failed("texture creation");
            return error.TextureCreation;
        }
        const created = sdl.SDL_CreateGPUTexture(device.handle, &info) orelse {
            Health.failed("texture creation");
            return if (Health.lost()) error.DeviceLost else error.TextureCreation;
        };
        bump(&counters.textures_created, 1);
        const depth = if (info.type == sdl.SDL_GPU_TEXTURETYPE_3D) info.layer_count_or_depth else 1;
        const layers = if (info.type == sdl.SDL_GPU_TEXTURETYPE_3D) 1 else info.layer_count_or_depth;
        bump(&counters.texture_bytes_created, textureBytes(info.width, info.height, layers * depth, info.num_levels, info.format));
        return created;
    }

    pub fn buffer(device: Device, usage: sdl.SDL_GPUBufferUsageFlags, bytes: u32) !*sdl.SDL_GPUBuffer {
        if (Health.lost()) return error.DeviceLost;
        Guard.checkCreate("buffer creation");
        if (builtin.is_test and Health.inject_buffer_failures > 0) {
            Health.inject_buffer_failures -= 1;
            _ = sdl.SDL_SetError("injected buffer failure");
            Health.failed("buffer creation");
            return error.BufferCreation;
        }
        const created = sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = usage, .size = bytes }) orelse {
            Health.failed("buffer creation");
            return if (Health.lost()) error.DeviceLost else error.BufferCreation;
        };
        bump(&counters.buffers_created, 1);
        return created;
    }

    pub fn transfer(device: Device, usage: sdl.SDL_GPUTransferBufferUsage, bytes: u32) !*sdl.SDL_GPUTransferBuffer {
        if (Health.lost()) return error.DeviceLost;
        if (builtin.is_test and Health.inject_transfer_failures > 0) {
            Health.inject_transfer_failures -= 1;
            _ = sdl.SDL_SetError("injected transfer buffer failure");
            Health.failed("transfer buffer creation");
            return error.TransferCreation;
        }
        const created = sdl.SDL_CreateGPUTransferBuffer(device.handle, &.{ .usage = usage, .size = bytes }) orelse {
            Health.failed("transfer buffer creation");
            return if (Health.lost()) error.DeviceLost else error.TransferCreation;
        };
        bump(&counters.buffers_created, 1);
        return created;
    }

    pub fn command(device: Device) !*sdl.SDL_GPUCommandBuffer {
        if (Health.lost()) return error.DeviceLost;
        Guard.check("command buffer");
        if (builtin.is_test and Health.inject_command_failures > 0) {
            Health.inject_command_failures -= 1;
            _ = sdl.SDL_SetError("injected command buffer failure");
            Health.failed("command buffer acquire");
            return error.GpuCommand;
        }
        bump(&counters.command_buffers, 1);
        return sdl.SDL_AcquireGPUCommandBuffer(device.handle) orelse {
            Health.failed("command buffer acquire");
            return if (Health.lost()) error.DeviceLost else error.GpuCommand;
        };
    }

    pub fn submit(_: Device, cmd: *sdl.SDL_GPUCommandBuffer) bool {
        Guard.check("submit");
        bump(&counters.submits, 1);
        if (sdl.SDL_SubmitGPUCommandBuffer(cmd)) return true;
        Health.failed("submit");
        return false;
    }

    pub fn submitFenced(_: Device, cmd: *sdl.SDL_GPUCommandBuffer) ?*sdl.SDL_GPUFence {
        Guard.check("submit");
        bump(&counters.submits, 1);
        return sdl.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) orelse {
            Health.failed("submit");
            return null;
        };
    }

    /// Waits until the GPU is idle; a failure is logged and may mark the device lost.
    pub fn waitIdle(device: Device) bool {
        const hint_from = perf_hint.stamp();
        defer perf_hint.noteSince(hint_from);
        if (sdl.SDL_WaitForGPUIdle(device.handle)) return true;
        Health.failed("wait for idle");
        return false;
    }

    /// Waits for one fence; a failed wait is logged and may mark the device lost.
    pub fn waitFence(device: Device, fence: *sdl.SDL_GPUFence) bool {
        const hint_from = perf_hint.stamp();
        defer perf_hint.noteSince(hint_from);
        if (sdl.SDL_WaitForGPUFences(device.handle, true, &[_]?*sdl.SDL_GPUFence{fence}, 1)) return true;
        Health.failed("fence wait");
        return false;
    }
};

/// Bytes a texture occupies across all mip levels, from SDL's own format size (block-compressed formats count blocks).
pub fn textureBytes(width: u32, height: u32, layers: u32, levels: u32, format: sdl.SDL_GPUTextureFormat) u64 {
    var total: u64 = 0;
    var w = width;
    var h = height;
    for (0..@max(levels, 1)) |_| {
        total += sdl.SDL_CalculateGPUTextureFormatSize(format, @max(w, 1), @max(h, 1), @max(layers, 1));
        w >>= 1;
        h >>= 1;
    }
    return total;
}

const VulkanCandidate = extern struct {
    type: u32,
    feature_capable: bool = true,
    conformant: bool = true,
    modern: bool = false,
    clip_distance: bool = true,
    max_layers: u32 = 0,
    max_compute_threads: u32 = 0,
    name: [256]u8 = @splat(0),
};

extern fn gk_vulkan_rank_devices(devices: [*]const VulkanCandidate, count: usize) c_int;

test "Vulkan preflight rejects only eligible legacy devices that tie or outrank modern devices" {
    if (builtin.os.tag == .ios) return error.SkipZigTest;
    const integrated: VulkanCandidate = .{ .type = 1, .modern = true };
    const cases = [_]struct { legacy: VulkanCandidate, want: c_int }{
        .{ .legacy = .{ .type = 2 }, .want = -1 },
        .{ .legacy = .{ .type = 1 }, .want = -1 },
        .{ .legacy = .{ .type = 3 }, .want = 1 },
        .{ .legacy = .{ .type = 4 }, .want = 1 },
        .{ .legacy = .{ .type = 2, .conformant = false }, .want = 1 },
        .{ .legacy = .{ .type = 2, .feature_capable = false }, .want = 1 },
    };
    for (cases) |case| {
        const devices = [_]VulkanCandidate{ case.legacy, integrated };
        try std.testing.expectEqual(case.want, gk_vulkan_rank_devices(&devices, devices.len));
        const reversed = [_]VulkanCandidate{ integrated, case.legacy };
        try std.testing.expectEqual(case.want, gk_vulkan_rank_devices(&reversed, reversed.len));
    }
    const legacy = [_]VulkanCandidate{.{ .type = 2 }};
    try std.testing.expectEqual(0, gk_vulkan_rank_devices(&legacy, legacy.len));
}

/// `GkVulkanDevices`: a count and that many candidates.
fn ProbeOf(comptime n: usize) type {
    return extern struct { count: usize = n, devices: [n]VulkanCandidate };
}

test "the wading clip is requested only when every feature-capable, conformant Vulkan device has clip distance" {
    if (builtin.os.tag == .ios) return error.SkipZigTest;
    const ok: VulkanCandidate = .{ .type = 2 };
    const lacking: VulkanCandidate = .{ .type = 2, .clip_distance = false };
    const all = ProbeOf(2){ .devices = .{ ok, .{ .type = 1 } } };
    try std.testing.expect(gk_vulkan_clip_distance(@ptrCast(&all)));
    const one_lacks = ProbeOf(2){ .devices = .{ ok, lacking } };
    try std.testing.expect(!gk_vulkan_clip_distance(@ptrCast(&one_lacks)));
    // A device SDL would not pick (not feature capable, or not conformant) does not count.
    var incapable = lacking;
    incapable.feature_capable = false;
    var nonconformant = lacking;
    nonconformant.conformant = false;
    const ignored = ProbeOf(3){ .devices = .{ ok, incapable, nonconformant } };
    try std.testing.expect(gk_vulkan_clip_distance(@ptrCast(&ignored)));
    // With nothing eligible there is nothing to ask the feature of.
    const none = ProbeOf(0){ .devices = .{} };
    try std.testing.expect(!gk_vulkan_clip_distance(@ptrCast(&none)));
    const only_ineligible = ProbeOf(1){ .devices = .{incapable} };
    try std.testing.expect(!gk_vulkan_clip_distance(@ptrCast(&only_ineligible)));
}

extern fn gk_vulkan_apply_layered(candidate: *VulkanCandidate, underlying_api: u32) void;

test "Vulkan preflight ranks a layered driver like SDL: conformant virtual GPU" {
    if (builtin.os.tag == .ios) return error.SkipZigTest;
    // WSL: Dozen reports a discrete, non-conformant device layered over D3D12 (underlying API 1).
    var dozen: VulkanCandidate = .{ .type = 2, .conformant = false, .modern = true };
    gk_vulkan_apply_layered(&dozen, 1);
    try std.testing.expectEqual(@as(u32, 3), dozen.type);
    try std.testing.expect(dozen.conformant);
    const cpu_modern: VulkanCandidate = .{ .type = 4, .modern = true };
    const with_cpu = [_]VulkanCandidate{ cpu_modern, dozen };
    try std.testing.expectEqual(1, gk_vulkan_rank_devices(&with_cpu, with_cpu.len));
    // A legacy Dozen outranks a modern CPU device, so SDL would pick it: reject.
    var dozen_legacy = dozen;
    dozen_legacy.modern = false;
    const legacy_dozen = [_]VulkanCandidate{ cpu_modern, dozen_legacy };
    try std.testing.expectEqual(-1, gk_vulkan_rank_devices(&legacy_dozen, legacy_dozen.len));
    // Underlying API NONE leaves the device unchanged.
    var native: VulkanCandidate = .{ .type = 2, .conformant = false };
    gk_vulkan_apply_layered(&native, 0);
    try std.testing.expectEqual(@as(u32, 2), native.type);
    try std.testing.expect(!native.conformant);
}

test "device loss is recognised from SDL's error text and stops further GPU calls" {
    try std.testing.expect(isDeviceLoss("vkQueueSubmit(): VK_ERROR_DEVICE_LOST"));
    try std.testing.expect(isDeviceLoss("The GPU device lost its connection"));
    try std.testing.expect(!isDeviceLoss("Out of device memory"));
    Health.quiet = true;
    defer {
        Health.quiet = false;
        Health.reset();
    }
    try std.testing.expect(!Health.lost());
    Health.markLost("test");
    try std.testing.expect(Health.lost());
    const device: Device = undefined;
    try std.testing.expectError(error.DeviceLost, device.image(1, 1, 1, rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false));
}
