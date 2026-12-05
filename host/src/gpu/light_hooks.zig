//! Drawer-side lifecycle for the public light contributor hook.
const std = @import("std");
const sdl = @import("../../root.zig").sdl;
const dev = @import("device.zig");
const hook = @import("hooklight.zig");
const pipeline = @import("pipeline.zig");
const hostlog = @import("../log.zig");
const builtin_shaders = @import("builtin_shaders.zig");

pub const capacity = 16;
const payload_capacity = 256;
const Formats = [hook.slot_count]sdl.SDL_GPUTextureFormat;

const Prepared = struct {
    owner: *anyopaque,
    vtable: *const hook.VTable,
    scratch_bytes: u32,
    formats: Formats = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    ready: bool = false,
};

pub const Ref = struct {
    item: hook.LightContributor,
    payload: hook.Payload,
    scratch_bytes: u32,
    ready: bool = true,
    invoked_pre_light: bool = false,
};

pub const Frame = struct {
    refs: [capacity]Ref = undefined,
    len: usize = 0,
    light: hook.AcceptParams = undefined,
    skipped: usize = 0,
    passes: usize = 0,
    pre_draws: usize = 0,
    shadow_lights_dropped: usize = 0,
    shadow_drops: hook.ShadowDrops = .{},

    pub fn entries(frame: *const Frame) []const Ref {
        return frame.refs[0..frame.len];
    }

    fn resize(frame: *Frame, device: dev.Device) void {
        if (frame.len == 0) return;
        const params: hook.ResizeParams = .{ .device = device, .size = frame.light.geometry.size, .format = frame.light.format };
        for (frame.refs[0..frame.len]) |*ref| {
            const f = ref.item.vtable.resize orelse continue;
            f(ref.item.owner, &params) catch {
                ref.ready = false;
                frame.skipped += 1;
            };
        }
    }
};

registry: [capacity]Prepared = undefined,
count: usize = 0,
invoking: bool = false,
payloads: std.ArrayListAligned(u8, .@"16") = .empty,
scratch_capacity: u32 = 0,
occluded: [hook.slot_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
/// The format each `occluded` pipeline was built for (a live shader reload builds them again).
occluded_formats: Formats = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
/// The built-in shader epoch the `occluded` pipelines were built at (live shader reload only).
occluded_epoch: if (builtin_shaders.live) u32 else void = if (builtin_shaders.live) 0 else {},
frame: Frame = .{},

const State = @This();

pub fn deinit(state: *State, a: std.mem.Allocator, device: dev.Device, scratch: []const ?*sdl.SDL_GPUTransferBuffer) void {
    state.payloads.deinit(a);
    for (state.occluded) |pipe| if (pipe) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, p);
    for (scratch) |transfer| if (transfer) |t| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, t);
}

pub fn prepare(state: *State, a: std.mem.Allocator, device: dev.Device, formats: Formats, comptime slots: usize, scratch: *[slots]?*sdl.SDL_GPUTransferBuffer, item: hook.LightContributor, hint: hook.PrepareHint, headless: bool) !void {
    if (state.invoking) return error.LightContributorReentrant;
    if (item.tag != item.vtable.tag) return error.LightContributorTag;
    const index = state.indexOf(item.owner) orelse state.count;
    if (index == capacity) return error.LightContributorRegistryFull;
    const requested = (try std.math.add(u32, hint.scratch_bytes, 3)) & ~@as(u32, 3);
    var needed: u32 = requested;
    for (state.registry[0..state.count], 0..) |entry, i| {
        if (i != index) needed = try std.math.add(u32, needed, entry.scratch_bytes);
    }
    try state.payloads.ensureTotalCapacityPrecise(a, capacity * payload_capacity);
    if (!headless and needed > state.scratch_capacity) {
        // Allocate the whole replacement before releasing any old slot.
        var next: [slots]?*sdl.SDL_GPUTransferBuffer = @splat(null);
        errdefer for (next) |transfer| if (transfer) |t| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, t);
        for (&next) |*transfer|
            transfer.* = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, needed);
        for (scratch, &next) |*old, replace| {
            if (old.*) |t| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, t);
            old.* = replace;
        }
        state.scratch_capacity = needed;
    }
    const entry = &state.registry[index];
    entry.* = .{ .owner = item.owner, .vtable = item.vtable, .scratch_bytes = requested, .ready = headless };
    if (!headless) try state.ensure(device, formats, entry);
    if (index == state.count) state.count += 1;
}

pub fn release(state: *State, owner: *anyopaque) void {
    std.debug.assert(!state.invoking);
    const at = state.indexOf(owner) orelse return;
    state.count -= 1;
    state.registry[at] = state.registry[state.count];
}

fn indexOf(state: *const State, owner: *anyopaque) ?usize {
    for (state.registry[0..state.count], 0..) |entry, i| if (entry.owner == owner) return i;
    return null;
}

fn ensure(state: *State, device: dev.Device, formats: Formats, entry: *Prepared) !void {
    state.invoking = true;
    defer state.invoking = false;
    entry.formats = formats;
    entry.ready = false;
    if (entry.vtable.preLight != null) {
        for (formats, &state.occluded, 0..) |format, *pipe, i| {
            if (format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and pipe.* == null) {
                pipe.* = try pipeline.pointOcclusion(device, format);
                state.occluded_formats[i] = format;
                if (comptime builtin_shaders.live) state.occluded_epoch = builtin_shaders.overrides.epoch;
            }
        }
    }
    try entry.vtable.ensure(entry.owner, &.{ .device = device, .formats = formats });
    entry.ready = true;
}

/// Live shader reload: builds the occluded point pipelines again (all or nothing) when a built-in shader changed since they were built, and runs
/// every contributor's `ensure` again, so the ones built from a shader that changed rebuild. A failure is logged and the old pipelines keep
/// drawing, and the rebuild is not tried again before the next change; a contributor's own state (`ready`) is not touched.
pub fn reload(state: *State, device: dev.Device) void {
    if (state.invoking) return;
    state.invoking = true;
    defer state.invoking = false;
    var fresh: [hook.slot_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null);
    var built = true;
    const stale = builtin_shaders.overrides.epoch != state.occluded_epoch;
    state.occluded_epoch = builtin_shaders.overrides.epoch;
    for (state.occluded, state.occluded_formats, &fresh) |old, format, *pipe| {
        if (old == null or !stale) continue;
        pipe.* = pipeline.pointOcclusion(device, format) catch |err| {
            hostlog.line(.warn, "GabKit occluded light pipeline not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
            built = false;
            break;
        };
    }
    for (&state.occluded, fresh) |*old, pipe| {
        const made = pipe orelse continue;
        if (built) {
            sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, old.*.?);
            old.* = made;
        } else sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, made);
    }
    for (state.registry[0..state.count]) |entry| {
        if (!entry.ready) continue;
        entry.vtable.ensure(entry.owner, &.{ .device = device, .formats = entry.formats }) catch |err|
            hostlog.line(.warn, "GabKit light contributor not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
    }
}

pub fn resize(state: *State, device: dev.Device) void {
    state.invoking = true;
    defer state.invoking = false;
    state.frame.resize(device);
}

pub fn reset(state: *State) void {
    state.frame.len = 0;
    state.frame.skipped = 0;
    state.frame.passes = 0;
    state.frame.pre_draws = 0;
    state.frame.shadow_lights_dropped = 0;
    state.frame.shadow_drops = .{};
    state.payloads.clearRetainingCapacity();
}

/// Returns whether the point vertices need row ordinals for a possible pre-light publisher.
pub fn accept(state: *State, device: dev.Device, headless: bool, formats: Formats, params: hook.AcceptParams, items: []const hook.LightContributor) bool {
    state.frame.light = params;
    var pre_light = false;
    for (items) |item| {
        switch (state.acceptOne(device, headless, formats, item)) {
            .accepted => pre_light = pre_light or item.vtable.preLight != null,
            .inactive => {},
            .skipped => state.frame.skipped += 1,
        }
    }
    return pre_light;
}

const Acceptance = enum { accepted, inactive, skipped };

fn acceptOne(state: *State, device: dev.Device, headless: bool, formats: Formats, item: hook.LightContributor) Acceptance {
    if (item.tag != item.vtable.tag or state.frame.len == capacity) return .skipped;
    const at = state.indexOf(item.owner) orelse return .skipped;
    const entry = &state.registry[at];
    if (item.vtable != entry.vtable) return .skipped;
    for (state.frame.entries()) |ref| if (ref.item.owner == item.owner) return .skipped;
    if (!headless and !std.mem.eql(sdl.SDL_GPUTextureFormat, &entry.formats, &formats)) {
        state.ensure(device, formats, entry) catch |err| {
            hostlog.line(.warn, "GabKit light contributor not rebuilt for a new format: %s", .{hostlog.errorText(err).ptr});
        };
    }
    if (!entry.ready) return .skipped;

    const start = state.payloads.items.len;
    // Fixed capacity per record with the shared payload writer. A callback cannot
    // grow the arena or use up the room reserved for its neighbours.
    var record = state.payloads;
    record.capacity = start + payload_capacity;
    state.invoking = true;
    defer state.invoking = false;
    var params = state.frame.light;
    params.shadow_drops = &state.frame.shadow_drops;
    const accepted = item.vtable.accept(item.owner, item.settings, &params, .{ .list = &record, .a = .failing }) catch return .skipped;
    if (!accepted) return .inactive;
    state.payloads.items.len = record.items.len;

    var i = state.frame.len;
    while (i > 0 and item.order < state.frame.refs[i - 1].item.order) : (i -= 1)
        state.frame.refs[i] = state.frame.refs[i - 1];
    state.frame.refs[i] = .{ .item = item, .payload = @alignCast(record.items[start..]), .scratch_bytes = entry.scratch_bytes };
    state.frame.len += 1;
    return .accepted;
}

pub fn finish(state: *State, submitted: bool) void {
    state.invoking = true;
    defer state.invoking = false;
    for (state.frame.entries()) |ref| {
        if (ref.invoked_pre_light) if (ref.item.vtable.finish) |callback|
            callback(ref.item.owner, submitted);
    }
}
