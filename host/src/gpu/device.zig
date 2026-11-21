const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../../root.zig").sdl;

const VulkanDevices = opaque {};
extern fn gk_probe_vulkan() ?*VulkanDevices;
extern fn gk_vulkan_atlas_limit(probe: *const VulkanDevices, selected: [*:0]const u8, max_layers: *u32) bool;
extern fn gk_vulkan_compute_limit(probe: *const VulkanDevices, selected: [*:0]const u8) u32;
pub const rgba = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
pub const coverage = sdl.SDL_GPU_TEXTUREFORMAT_R8_UNORM;

pub const Device = struct {
    handle: *sdl.SDL_GPUDevice,
    metal: bool,
    max_array_layers: u32,
    /// Most threads in one compute workgroup (Vulkan guarantees only 128), 0 when unknown. Metal allows 1024.
    max_compute_threads: u32,

    /// SDL_GetError carries a diagnostic usable by the game's startup UI.
    pub fn init() !Device {
        const metal = builtin.os.tag == .ios or builtin.os.tag == .macos;
        const probe: ?*VulkanDevices = if (metal) null else gk_probe_vulkan() orelse return error.GpuUnavailable;
        defer if (probe) |devices| sdl.SDL_free(devices);
        const props = sdl.SDL_CreateProperties();
        if (props == 0) return error.GpuProperties;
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
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_CLIP_DISTANCE_BOOLEAN,
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_DEPTH_CLAMPING_BOOLEAN,
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_INDIRECT_DRAW_FIRST_INSTANCE_BOOLEAN,
                sdl.SDL_PROP_GPU_DEVICE_CREATE_FEATURE_ANISOTROPY_BOOLEAN,
            }) |feature| {
                if (!sdl.SDL_SetBooleanProperty(props, feature, false)) return error.GpuProperties;
            }
        }

        const handle = sdl.SDL_CreateGPUDeviceWithProperties(props) orelse {
            var detail: [512]u8 = undefined;
            _ = sdl.SDL_strlcpy(&detail, sdl.SDL_GetError(), detail.len);
            _ = sdl.SDL_SetError("%s required: %s", if (metal) @as([*:0]const u8, "Metal") else "Vulkan 1.1", &detail);
            return error.GpuUnavailable;
        };
        errdefer sdl.SDL_DestroyGPUDevice(handle);
        if (!sdl.SDL_GPUTextureSupportsFormat(handle, coverage, sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER) or
            !sdl.SDL_GPUTextureSupportsFormat(handle, rgba, sdl.SDL_GPU_TEXTURETYPE_2D, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER | sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET))
        {
            _ = sdl.SDL_SetError("GPU requires sampled R8 array textures and RGBA8 color targets");
            return error.GpuUnavailable;
        }
        var device: Device = .{ .handle = handle, .metal = metal, .max_array_layers = 2048, .max_compute_threads = if (metal) 1024 else 0 }; // Metal array texture limit.
        if (probe) |devices| {
            if (!gk_vulkan_atlas_limit(devices, device.name(), &device.max_array_layers)) return error.GpuUnavailable;
            device.max_compute_threads = gk_vulkan_compute_limit(devices, device.name());
        }
        return device;
    }

    pub fn deinit(device: *Device) void {
        sdl.SDL_DestroyGPUDevice(device.handle);
        device.* = undefined;
    }

    pub fn name(device: Device) [*:0]const u8 {
        return sdl.SDL_GetStringProperty(sdl.SDL_GetGPUDeviceProperties(device.handle), sdl.SDL_PROP_GPU_DEVICE_NAME_STRING, "unknown");
    }

    pub fn image(device: Device, width: u32, height: u32, layers: u32, format: sdl.SDL_GPUTextureFormat, usage: sdl.SDL_GPUTextureUsageFlags, array: bool) !*sdl.SDL_GPUTexture {
        return device.imageWithLevels(width, height, layers, format, usage, array, 1);
    }

    pub fn imageWithLevels(device: Device, width: u32, height: u32, layers: u32, format: sdl.SDL_GPUTextureFormat, usage: sdl.SDL_GPUTextureUsageFlags, array: bool, levels: u32) !*sdl.SDL_GPUTexture {
        return sdl.SDL_CreateGPUTexture(device.handle, &.{
            .type = if (array) sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY else sdl.SDL_GPU_TEXTURETYPE_2D,
            .format = format,
            .usage = usage,
            .width = width,
            .height = height,
            .layer_count_or_depth = layers,
            .num_levels = levels,
        }) orelse error.TextureCreation;
    }

    pub fn transfer(device: Device, usage: sdl.SDL_GPUTransferBufferUsage, bytes: u32) !*sdl.SDL_GPUTransferBuffer {
        return sdl.SDL_CreateGPUTransferBuffer(device.handle, &.{ .usage = usage, .size = bytes }) orelse error.TransferCreation;
    }

    pub fn command(device: Device) !*sdl.SDL_GPUCommandBuffer {
        return sdl.SDL_AcquireGPUCommandBuffer(device.handle) orelse error.GpuCommand;
    }
};

const VulkanCandidate = extern struct {
    type: u32,
    feature_capable: bool = true,
    conformant: bool = true,
    modern: bool = false,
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
