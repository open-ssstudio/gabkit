//! Effects (particles, VFX) on the vendored Effekseer runtime, through the C wrapper in `gk_efk.h`.
//! Step 1: manager only (load, play, transform, update, counts). Drawing is step 2.
//! See docs/host.md "Effects (Effekseer)".
const std = @import("std");
const c = @import("efk_c");

pub const Error = error{
    InvalidArgument,
    OutOfMemory,
    /// The blob is not an effect this runtime can read.
    BadEffect,
    /// The instance pool could not be created, or another manager already installed a different allocator.
    ManagerUnavailable,
    NotImplemented,
};

/// A playing effect. Stale handles are harmless: `Manager.exists` is false and the setters do nothing.
pub const Handle = enum(i32) {
    invalid = -1,
    _,
};

/// Reads one dependent file (model, curve) by UTF-8 path. The returned bytes only need to stay valid until
/// the next call; the wrapper copies them. `null` means missing.
pub const FileLoader = struct {
    context: ?*anyopaque = null,
    read: *const fn (context: ?*anyopaque, path: [:0]const u8) ?[]const u8,
};

pub const Options = struct {
    /// Capacity of the instance pool (particles and nodes across all playing effects).
    max_instances: u31 = 4000,
    /// Backs Effekseer's custom-allocator containers and instance globals; the rest of Effekseer uses global
    /// new/malloc. Effekseer keeps its allocator process-wide, so every live manager and loaded effect must agree
    /// on one (or none). Effekseer does not check for failure, so running out of memory panics. Only called from
    /// the thread that drives the manager.
    allocator: ?std.mem.Allocator = null,
};

pub const LoadOptions = struct {
    magnification: f32 = 1,
    /// Prepended to the effect's relative dependency paths before they reach `loader`.
    base_path: ?[:0]const u8 = null,
    /// Only used during the call. Without one, models and curves stay empty.
    loader: ?FileLoader = null,
};

pub const Effect = struct {
    ptr: *c.gk_efk_effect,

    /// Valid before or after `Manager.deinit`; an unreleased effect keeps the allocator in force.
    pub fn release(self: Effect) void {
        c.gk_efk_effect_release(self.ptr);
        dropAllocatorRef();
    }
};

// Effekseer's allocator is a process-wide pair of hooks, so the Zig allocator behind it is too. Every live manager
// and effect holds a reference, mirroring the wrapper, so memory is never freed after the allocator is dropped.
var hook_allocator: ?std.mem.Allocator = null;
var allocator_refs: usize = 0;

fn dropAllocatorRef() void {
    allocator_refs -= 1;
    if (allocator_refs == 0) hook_allocator = null;
}

fn hookAlloc(_: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    // Effekseer dereferences the result unchecked, so failure cannot be reported.
    return hook_allocator.?.rawAlloc(size, .fromByteUnits(alignment), @returnAddress()) orelse
        @panic("Effekseer allocation failed: OutOfMemory");
}

fn hookFree(_: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
    const bytes: [*]u8 = @ptrCast(ptr orelse return);
    hook_allocator.?.rawFree(bytes[0..size], .fromByteUnits(alignment), @returnAddress());
}

const c_allocator: c.gk_efk_allocator = .{ .user = null, .alloc = hookAlloc, .free = hookFree };

fn readTrampoline(user: ?*anyopaque, path: [*c]const u8, data: [*c]?*const anyopaque, size: [*c]usize) callconv(.c) bool {
    const loader: *const FileLoader = @ptrCast(@alignCast(user.?));
    const bytes = loader.read(loader.context, std.mem.span(path)) orelse return false;
    data.* = bytes.ptr;
    size.* = bytes.len;
    return true;
}

pub const Manager = struct {
    ptr: *c.gk_efk_manager,

    pub fn init(options: Options) Error!Manager {
        if (options.max_instances == 0) return error.InvalidArgument;
        const same = if (hook_allocator) |held|
            if (options.allocator) |wanted| held.ptr == wanted.ptr and held.vtable == wanted.vtable else false
        else
            options.allocator == null;
        if (allocator_refs > 0 and !same) return error.ManagerUnavailable;
        const first = allocator_refs == 0;
        if (first) hook_allocator = options.allocator;
        const c_options: c.gk_efk_options = .{
            .max_instances = options.max_instances,
            .allocator = if (options.allocator != null) &c_allocator else null,
        };
        const ptr = c.gk_efk_manager_create(&c_options) orelse {
            if (first) hook_allocator = null;
            return error.ManagerUnavailable;
        };
        allocator_refs += 1;
        return .{ .ptr = ptr };
    }

    /// Effects loaded from this manager may be released before or after it.
    pub fn deinit(self: Manager) void {
        c.gk_efk_manager_destroy(self.ptr);
        dropAllocatorRef();
    }

    pub fn loadEffect(self: Manager, bytes: []const u8, options: LoadOptions) Error!Effect {
        var c_loader: c.gk_efk_file_loader = undefined;
        if (options.loader) |*loader| c_loader = .{ .user = @constCast(loader), .read = readTrampoline };
        var out: ?*c.gk_efk_effect = null;
        const status = c.gk_efk_effect_load(
            self.ptr,
            bytes.ptr,
            bytes.len,
            options.magnification,
            if (options.base_path) |p| p.ptr else null,
            if (options.loader != null) &c_loader else null,
            &out,
        );
        try check(status);
        allocator_refs += 1;
        return .{ .ptr = out.? };
    }

    /// Starts an effect. A full instance pool still returns a valid handle that spawns nothing.
    pub fn play(self: Manager, effect: Effect, x: f32, y: f32, z: f32) Handle {
        return @enumFromInt(c.gk_efk_play(self.ptr, effect.ptr, x, y, z));
    }

    pub fn stop(self: Manager, handle: Handle) void {
        c.gk_efk_stop(self.ptr, @intFromEnum(handle));
    }

    pub fn stopAll(self: Manager) void {
        c.gk_efk_stop_all(self.ptr);
    }

    /// False once the effect has finished or been stopped.
    pub fn exists(self: Manager, handle: Handle) bool {
        return c.gk_efk_exists(self.ptr, @intFromEnum(handle));
    }

    pub fn setLocation(self: Manager, handle: Handle, x: f32, y: f32, z: f32) void {
        c.gk_efk_set_location(self.ptr, @intFromEnum(handle), x, y, z);
    }

    /// Euler angles in radians.
    pub fn setRotation(self: Manager, handle: Handle, x: f32, y: f32, z: f32) void {
        c.gk_efk_set_rotation(self.ptr, @intFromEnum(handle), x, y, z);
    }

    pub fn setScale(self: Manager, handle: Handle, x: f32, y: f32, z: f32) void {
        c.gk_efk_set_scale(self.ptr, @intFromEnum(handle), x, y, z);
    }

    pub fn setSpeed(self: Manager, handle: Handle, speed: f32) void {
        c.gk_efk_set_speed(self.ptr, @intFromEnum(handle), speed);
    }

    pub fn setPaused(self: Manager, handle: Handle, paused: bool) void {
        c.gk_efk_set_paused(self.ptr, @intFromEnum(handle), paused);
    }

    /// Layers (0..31) select which effects a draw call renders.
    pub fn setLayer(self: Manager, handle: Handle, layer: i32) void {
        c.gk_efk_set_layer(self.ptr, @intFromEnum(handle), layer);
    }

    /// Matrices in Effekseer's layout; build them with `orthographic` and `lookAt`.
    pub fn setCamera(self: Manager, view: *const [16]f32, projection: *const [16]f32) void {
        c.gk_efk_set_camera(self.ptr, view, projection);
    }

    /// Advances every playing effect by `delta_seconds` (Effekseer counts 60 frames per second).
    pub fn update(self: Manager, delta_seconds: f32) void {
        c.gk_efk_update(self.ptr, delta_seconds);
    }

    /// Live particles and nodes of one effect (0 when it has ended).
    pub fn instanceCount(self: Manager, handle: Handle) u32 {
        return @intCast(@max(0, c.gk_efk_instance_count(self.ptr, @intFromEnum(handle))));
    }

    pub fn totalInstanceCount(self: Manager) u32 {
        return @intCast(@max(0, c.gk_efk_total_instance_count(self.ptr)));
    }

    /// Step 2.
    pub fn compute(self: Manager) Error!void {
        try check(c.gk_efk_compute(self.ptr));
    }

    /// Step 2.
    pub fn prepare(self: Manager) Error!void {
        try check(c.gk_efk_prepare(self.ptr));
    }

    /// Step 2.
    pub fn draw(self: Manager, layer: i32) Error!void {
        try check(c.gk_efk_draw(self.ptr, layer));
    }
};

pub fn orthographic(width: f32, height: f32, near: f32, far: f32) [16]f32 {
    var out: [16]f32 = undefined;
    c.gk_efk_matrix_orthographic_rh(width, height, near, far, &out);
    return out;
}

pub fn lookAt(eye: [3]f32, at: [3]f32, up: [3]f32) [16]f32 {
    var out: [16]f32 = undefined;
    c.gk_efk_matrix_look_at_rh(&eye, &at, &up, &out);
    return out;
}

fn check(status: c.gk_efk_status) Error!void {
    return switch (status) {
        c.GK_EFK_OK => {},
        c.GK_EFK_INVALID_ARGUMENT => error.InvalidArgument,
        c.GK_EFK_OUT_OF_MEMORY => error.OutOfMemory,
        c.GK_EFK_BAD_EFFECT => error.BadEffect,
        c.GK_EFK_NOT_IMPLEMENTED => error.NotImplemented,
        else => unreachable,
    };
}
