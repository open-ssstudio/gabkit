//! 2D light contributors (docs/host.md "2D lighting"). Pre-light work runs before
//! the light target opens. Contributions draw into the same pass as the built-in lights.
const std = @import("std");
const sdl = @import("../../root.zig").sdl;
const dev = @import("device.zig");
const hook = @import("hook.zig");
const post = @import("hookpost.zig");
const lighting = @import("light.zig");

pub const Device = dev.Device;
pub const EnsureParams = hook.EnsureParams;
pub const PayloadWriter = hook.PayloadWriter;
pub const Error = hook.Error;
pub const AcceptError = hook.AcceptError;
pub const Payload = []align(16) const u8;
pub const payloadAs = hook.payloadAs;
pub const slot_count = hook.slot_count;
pub const slot_rgba8 = hook.slot_rgba8;
pub const slot_hdr = hook.slot_hdr;

/// Use these to build a fullscreen contribution with additive or custom pipeline blending.
pub const FullscreenPipes = post.FullscreenPipes;
pub const additive_blend = post.additive_blend;

pub const PrepareHint = struct {
    /// Upload bytes reserved per frame for this owner. Only the pre-light callback can upload.
    scratch_bytes: u32 = 0,
};

pub const Geometry = struct {
    /// Physical light-target extent and its ratio to the logical world extent, per axis.
    size: [2]u32,
    logical_size: [2]u32,
    target_scale: [2]f32,
    /// World to physical light texels: (origin + world * scale) * target_scale.
    origin: [2]f32,
    scale: f32,
    quality: lighting.Quality,
};

pub const ShadowDrops = struct {
    occluders: usize = 0,
    segments: usize = 0,
};

pub const AcceptParams = struct {
    geometry: Geometry,
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    /// The submitting layer's points in source order, including lights the drawer culls or caps.
    point: []const lighting.PointLight,
    /// Points that draw, in source order, after culling and the tier cap.
    point_count: u32,
    /// Optional frame counters for occlusion providers. Valid only during accept.
    shadow_drops: ?*ShadowDrops = null,

    pub fn points(self: *const AcceptParams) Points {
        return .{ .light = self, .remaining = self.point, .left = self.point_count };
    }
};

pub const Points = struct {
    light: *const AcceptParams,
    remaining: []const lighting.PointLight,
    left: u32,

    /// Walks the points in the exact row order the built-in point batch draws.
    pub fn next(self: *Points) ?lighting.PointLight {
        if (self.left == 0) return null;
        const g = self.light.geometry;
        while (self.remaining.len != 0) {
            const p = self.remaining[0];
            self.remaining = self.remaining[1..];
            if (pointQuad(p, g.origin, g.scale, g.logical_size) == null) continue;
            self.left -= 1;
            return p;
        }
        return null;
    }
};

pub const PointQuad = struct { center: [2]f32, half: f32 };

/// One point's logical quad. Shared by the built-in batch and the contributor row iterator.
pub fn pointQuad(p: lighting.PointLight, origin: [2]f32, scale: f32, logical: [2]u32) ?PointQuad {
    const cx = origin[0] + p.pos[0] * scale;
    const cy = origin[1] + p.pos[1] * scale;
    const half = p.radius * scale;
    if (!std.math.isFinite(cx + cy + half)) return null;
    if (cx + half <= 0 or cy + half <= 0 or cx - half >= @as(f32, @floatFromInt(logical[0])) or cy - half >= @as(f32, @floatFromInt(logical[1]))) return null;
    return .{ .center = .{ cx, cy }, .half = half };
}

pub const ResizeParams = struct {
    device: Device,
    size: [2]u32,
    format: sdl.SDL_GPUTextureFormat,
};

/// Optional input to the built-in point shader. Rows start with the first point
/// from AcceptParams.points. An RGBA8 texel holds a 15-bit opaque distance in RG
/// (R is the high byte), an 8-bit translucent distance in B, and opacity in A.
/// The top bit of R selects hard sampling. Max distance in either field means no
/// hit. Columns divide the unit diamond into equal bins starting at +X towards
/// +Y (project a ray onto |x| + |y| = 1). Distances are in light radii.
pub const PointOcclusion = struct {
    texture: *sdl.SDL_GPUTexture,
    columns: u16,
    rows: u16,
    /// 0, 1 or 2 bins on either side of the centre tap.
    filter_radius: u8 = 0,
    /// A set bit marks an unoccluded row in the first 32. Its texels are never read.
    empty_rows: u32 = 0,
};

pub const PreLightResult = struct {
    draws: u32 = 0,
    /// Extra render passes encoded by the hook. Copy and compute passes are excluded.
    passes: u32 = 0,
    point_occlusion: ?PointOcclusion = null,
};

pub const PreLightParams = struct {
    light: *const AcceptParams,
    target: *sdl.SDL_GPUTexture,
    cmd: *sdl.SDL_GPUCommandBuffer,
    nearest: *sdl.SDL_GPUSampler,
    linear: *sdl.SDL_GPUSampler,
    scratch: *ScratchUpload,
    /// The first successful publisher wins. This texture is read-only here.
    point_occlusion: ?PointOcclusion,
};

pub const PassParams = struct {
    light: *const AcceptParams,
    target: *sdl.SDL_GPUTexture,
    cmd: *sdl.SDL_GPUCommandBuffer,
    render: *sdl.SDL_GPURenderPass,
    nearest: *sdl.SDL_GPUSampler,
    linear: *sdl.SDL_GPUSampler,
    point_occlusion: ?PointOcclusion,
};

pub const VTable = struct {
    tag: usize,
    /// CPU only. False is an intentional no-op. An error declines and counts as skipped.
    accept: *const fn (*anyopaque, *const anyopaque, *const AcceptParams, PayloadWriter) hook.AcceptError!bool,
    ensure: hook.EnsureFn,
    /// At a boundary, for each accepted entry. Cache resources by size and format.
    resize: ?*const fn (*anyopaque, *const ResizeParams) hook.Error!void = null,
    /// May record copy/compute/render passes on auxiliary targets. Return null on failure.
    preLight: ?*const fn (*anyopaque, *const anyopaque, Payload, *const PreLightParams) ?PreLightResult = null,
    /// Encode in the provided pass with the module pipeline's blend. Return the draw count,
    /// 0 for a pre-light-only contributor, or null to skip. Leave the pass open.
    draw: *const fn (*anyopaque, Payload, *const PassParams) ?u32,
    /// Bookkeeping after a pre-light callback was invoked on a command buffer.
    /// False means its recorded work may not have reached the GPU.
    finish: ?*const fn (*anyopaque, bool) void = null,
};

pub const LightContributor = struct {
    owner: *anyopaque,
    settings: *const anyopaque,
    tag: usize,
    vtable: *const VTable,
    order: i16 = 0,
};

pub fn contributor(comptime M: type, owner: *M, settings: *const M.Settings, order: i16) LightContributor {
    const vtable = hook.vtableOf(VTable, M);
    return .{ .owner = owner, .settings = settings, .tag = vtable.tag, .vtable = vtable, .order = order };
}

/// A frame slot's transfer buffer, already fenced by the drawer. Each upload uses
/// a disjoint range and records a copy with cycling disabled.
pub const ScratchUpload = struct {
    device: Device,
    cmd: *sdl.SDL_GPUCommandBuffer,
    transfer: ?*sdl.SDL_GPUTransferBuffer,
    limit: u32 = 0,
    cursor: u32 = 0,
    bytes: u32 = 0,
    uploads: u32 = 0,

    fn stage(scratch: *ScratchUpload, data: []const u8) !u32 {
        const transfer = scratch.transfer orelse return error.LightScratchFull;
        const offset = std.mem.alignForward(u32, scratch.cursor, 4);
        if (data.len > scratch.limit -| offset) return error.LightScratchFull;
        const raw = sdl.SDL_MapGPUTransferBuffer(scratch.device.handle, transfer, false) orelse return error.TransferMap;
        const mapped: [*]u8 = @ptrCast(raw);
        @memcpy(mapped[offset..][0..data.len], data);
        sdl.SDL_UnmapGPUTransferBuffer(scratch.device.handle, transfer);
        scratch.cursor = offset + @as(u32, @intCast(data.len));
        return offset;
    }

    /// Upload tightly packed RGBA8 texels to a prepared 2D texture region.
    pub fn uploadRgba8(scratch: *ScratchUpload, dest: sdl.SDL_GPUTextureRegion, data: []const u8) !void {
        if (dest.texture == null or dest.w == 0 or dest.h == 0 or dest.d != 1 or
            @as(u64, dest.w) * dest.h != data.len / 4 or data.len % 4 != 0) return error.LightScratchRegion;
        const offset = try scratch.stage(data);
        const copy = sdl.SDL_BeginGPUCopyPass(scratch.cmd) orelse return error.LightScratchCopy;
        sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = scratch.transfer, .offset = offset, .pixels_per_row = dest.w, .rows_per_layer = dest.h }, &dest, false);
        sdl.SDL_EndGPUCopyPass(copy);
        scratch.bytes += @intCast(data.len);
        scratch.uploads += 1;
    }

    /// Upload to a prepared buffer. Offsets and lengths are in bytes and 4-byte aligned.
    pub fn uploadBuffer(scratch: *ScratchUpload, dest: sdl.SDL_GPUBufferRegion, data: []const u8) !void {
        if (dest.buffer == null or dest.offset % 4 != 0 or dest.size == 0 or dest.size % 4 != 0 or dest.size != data.len) return error.LightScratchRegion;
        const offset = try scratch.stage(data);
        const copy = sdl.SDL_BeginGPUCopyPass(scratch.cmd) orelse return error.LightScratchCopy;
        sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = scratch.transfer, .offset = offset }, &dest, false);
        sdl.SDL_EndGPUCopyPass(copy);
        scratch.bytes += @intCast(data.len);
        scratch.uploads += 1;
    }
};
