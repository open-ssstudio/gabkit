//! Effects (particles, VFX) on the vendored Effekseer runtime, through the C wrapper in `gk_efk.h`.
//! The manager (load, play, transform, update, counts) works headless. With `Options.drawer` it also draws:
//! `prepare` records and uploads, `draw` replays one layer inside a render pass.
//! See docs/host.md "Effects (Effekseer)".
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const c = @import("efk_c");
/// The SDL GPU half; public for the tests.
pub const render = @import("render.zig");
const hostlog = @import("../log.zig");

pub const RenderStats = render.Stats;
/// The key of a draw's pipeline on a target format; exposed so tests can check that no two pipelines share one.
pub const pipelineKey = render.pipelineKey;

/// Dev hot reload helper (desktop only): see `Watch.poll` and `Manager.reloadEffect`.
pub const Watch = if (builtin.abi.isAndroid() or builtin.os.tag == .ios) void else @import("../file_watch.zig").Watch;

/// Features of an effect's rendered nodes that are not drawn. See `Effect.unsupported`.
pub const Unsupported = packed struct(u32) {
    /// Back distortion and refraction need a copy of the target behind the effect.
    distortion: bool = false,
    /// Custom node materials (.efkmat files).
    material: bool = false,
    /// Depth fade: there is no depth buffer, so the particles do not fade.
    soft_particles: bool = false,
    /// GPU particle nodes, in a manager that does not run them (no drawer, `Options.gpu_particles` off or a device without
    /// compute workgroups of 256 threads).
    gpu_particles: bool = false,
    /// The effect has sounds; the host plays none.
    sound: bool = false,
    _: u27 = 0,

    pub fn any(self: Unsupported) bool {
        return @as(u32, @bitCast(self)) != 0;
    }

    /// Writes the names of the set features, comma separated.
    pub fn format(self: Unsupported, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        for ([_]struct { bool, []const u8 }{
            .{ self.distortion, "distortion" },
            .{ self.material, "material" },
            .{ self.soft_particles, "soft_particles" },
            .{ self.gpu_particles, "gpu_particles" },
            .{ self.sound, "sound" },
        }) |feature| {
            if (!feature[0]) continue;
            if (!first) try w.writeAll(", ");
            try w.writeAll(feature[1]);
            first = false;
        }
    }
};

pub const Error = error{
    InvalidArgument,
    OutOfMemory,
    /// The blob is not an effect this runtime can read.
    BadEffect,
    /// The instance pool could not be created, or another manager already installed a different allocator.
    ManagerUnavailable,
    /// An unexpected exception inside Effekseer or the recorder.
    Internal,
    /// `prepare`, `draw` and `warm` need `Options.drawer`.
    NoRenderer,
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
    /// new/malloc. Blocks up to 2 KiB are recycled through size-class free lists (`Pool`), so a warm frame makes no
    /// allocator call; the pool grows only past its high-water mark and is counted in the profiler under "effects"
    /// (a counting view passed here is unwrapped, so its own tag does not count it again). Effekseer keeps its
    /// allocator process-wide, so every live manager and loaded effect must agree on one (or none). Effekseer does not
    /// check for failure, so running out of memory panics. Only called from the thread that drives the manager.
    allocator: ?std.mem.Allocator = null,
    /// Enables drawing and effect textures. The drawer provides the device and the allocator for the renderer's own
    /// state. It must not move and must outlive the manager and every effect loaded from it (their textures are
    /// GPU resources). Effects are released with `Effect.release` before the drawer goes away, before or after the manager.
    drawer: ?*host.gpu.Drawer = null,
    /// Run GPU particle nodes. They need compute shaders with 256 threads per workgroup; a device that cannot (see
    /// `Manager.gpuParticlesSupported`) skips those nodes, and setting this to false does the same.
    gpu_particles: bool = true,
    /// Particles the GPU particle pool holds, shared by every playing effect (trails get four times as many slots). A
    /// pool of this size costs about 100 bytes of GPU memory per particle.
    gpu_particle_capacity: u32 = 64 * 1024,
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
    /// The renderer state the effect's textures were loaded through (null without `Options.drawer`); it outlives the
    /// manager until the last such effect is released.
    state: ?*render.State = null,

    /// What this effect uses that is not drawn, found when it loaded (or last reloaded). Distortion, custom materials,
    /// GPU particles and soft particles are skipped or approximated at draw time; this tells you before you play it.
    pub fn unsupported(self: Effect) Unsupported {
        return @bitCast(c.gk_efk_effect_unsupported(self.ptr));
    }

    /// Replaces the soft particle distances of every rendered node (world units): the fade is `distance` deep where a particle meets
    /// the scene's geometry, `near` and `near_offset` fade it out in front of the camera as in the Effekseer editor. All zero turns
    /// the fade off. It only draws when the manager's camera was set with `Manager.setSceneCamera`.
    pub fn setSoftDistance(self: Effect, far: f32, near: f32, near_offset: f32) void {
        c.gk_efk_effect_set_soft_distance(self.ptr, far, near, near_offset);
    }

    /// The effect file's format version. Effekseer applies `LoadOptions.magnification` to a node's parameters only from
    /// version 8 (a few, like a model's size, follow it earlier); for older files scale the playing instance with
    /// `Manager.setScale` or re-export the effect from a current editor.
    pub fn version(self: Effect) i32 {
        return c.gk_efk_effect_version(self.ptr);
    }

    /// The name stored in the effect file, possibly empty. Valid until the effect is reloaded or released.
    pub fn name(self: Effect) []const u8 {
        return std.mem.span(c.gk_efk_effect_name(self.ptr));
    }

    /// Valid before or after `Manager.deinit`; an unreleased effect keeps the allocator in force, and with a drawer the
    /// renderer state (which Effekseer's texture hooks use) until the last effect is released. The drawer itself must
    /// outlive that last release.
    pub fn release(self: Effect) void {
        if (self.state) |s| s.forget(self.ptr);
        c.gk_efk_effect_release(self.ptr);
        if (self.state) |s| s.releaseEffect();
        dropAllocatorRef();
    }
};

// Effekseer's allocator is a process-wide pair of hooks, so the Zig allocator behind it is too. Every live manager
// and effect holds a reference, mirroring the wrapper, so memory is never freed after the allocator is dropped.
var hook_allocator: ?std.mem.Allocator = null;
var allocator_refs: usize = 0;
/// What the pool grows from: the game's allocator, counted under "effects" (a counting view the game passed is
/// unwrapped, so a block is not counted twice).
var hook_counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "effects" };
var hook_pool: Pool = .{};
/// Tests only: the next `Manager.init` fails after Effekseer created (and freed) its manager.
pub var testing_fail_create: bool = false;

fn dropAllocatorRef() void {
    allocator_refs -= 1;
    if (allocator_refs == 0) {
        if (hook_allocator != null) hook_pool.deinit(hook_counting.allocator());
        hook_allocator = null;
    }
}

/// Size-class free lists in front of the hooks. Every `update` Effekseer frees and re-inserts the nodes of its draw-set
/// map, and every `play` allocates an instance global and a node; recycling their blocks keeps a warm frame free of
/// allocator calls (GKIT-D101). A class grows by a chunk when its list is empty, which happens only when more blocks are
/// live than ever before, and the chunks are kept until the last manager and effect are gone. Blocks over `max_block`
/// bytes or with a wider alignment go to the backing allocator. Single-threaded, like the hooks (no Effekseer worker
/// threads).
pub const Pool = struct {
    /// Class width and block alignment: every block is a multiple of it from a chunk aligned to it.
    pub const granule = 64;
    pub const max_block = 2048;
    const classes = max_block / granule;
    /// A chunk holds about this many bytes of blocks, and at least `min_blocks` of them.
    const chunk_bytes = 16 * 1024;
    const min_blocks = 4;

    const FreeBlock = struct { next: ?*FreeBlock };
    /// Kept in the first `granule` bytes of each chunk.
    const Chunk = struct { next: ?*Chunk, len: usize };

    lists: [classes]?*FreeBlock = @splat(null),
    chunks: ?*Chunk = null,
    /// Chunk allocations and backing calls for blocks outside the classes, for the tests.
    grows: usize = 0,
    passed: usize = 0,
    /// Safety builds: blocks handed out and not yet freed, per class and (last) for the blocks passed through. The pool
    /// trusts the size it is given on free, so these catch the double frees, size mismatches and leaks a leak-checking
    /// allocator would otherwise have caught, and `deinit` refuses to free chunks with a block still out.
    live: if (safety) [classes + 1]usize else void = if (safety) @splat(0) else {},

    const safety = std.debug.runtime_safety;

    fn class(size: usize, alignment: usize) ?usize {
        if (size == 0 or size > max_block or alignment > granule) return null;
        return (size - 1) / granule;
    }

    pub fn alloc(p: *Pool, backing: std.mem.Allocator, size: usize, alignment: usize) ?[*]u8 {
        const k = class(size, alignment) orelse {
            p.passed += 1;
            const bytes = backing.rawAlloc(size, .fromByteUnits(alignment), @returnAddress()) orelse return null;
            if (safety) p.live[classes] += 1;
            return bytes;
        };
        if (p.lists[k] == null and !p.grow(backing, k)) return null;
        const block = p.lists[k].?;
        p.lists[k] = block.next;
        if (safety) p.live[k] += 1;
        return @ptrCast(block);
    }

    /// `size` and `alignment` are those the block was allocated with.
    pub fn free(p: *Pool, backing: std.mem.Allocator, ptr: [*]u8, size: usize, alignment: usize) void {
        const k = class(size, alignment) orelse {
            if (safety) {
                std.debug.assert(p.live[classes] > 0);
                p.live[classes] -= 1;
            }
            return backing.rawFree(ptr[0..size], .fromByteUnits(alignment), @returnAddress());
        };
        if (safety) {
            std.debug.assert(p.live[k] > 0); // a double free, or a size that is not the allocated one
            p.live[k] -= 1;
            // A use after free reads 0xaa instead of a stale value.
            @memset(ptr[0 .. (k + 1) * granule], undefined);
        }
        const block: *FreeBlock = @ptrCast(@alignCast(ptr));
        block.* = .{ .next = p.lists[k] };
        p.lists[k] = block;
    }

    fn grow(p: *Pool, backing: std.mem.Allocator, k: usize) bool {
        const block = (k + 1) * granule;
        const count = @max(min_blocks, chunk_bytes / block);
        const len = granule + count * block;
        const bytes = backing.rawAlloc(len, .fromByteUnits(granule), @returnAddress()) orelse return false;
        const chunk: *Chunk = @ptrCast(@alignCast(bytes));
        chunk.* = .{ .next = p.chunks, .len = len };
        p.chunks = chunk;
        p.grows += 1;
        var i = count;
        while (i > 0) {
            i -= 1;
            const b: *FreeBlock = @ptrCast(@alignCast(bytes + granule + i * block));
            b.* = .{ .next = p.lists[k] };
            p.lists[k] = b;
        }
        return true;
    }

    /// Frees every chunk; blocks handed out from them must all have been freed.
    pub fn deinit(p: *Pool, backing: std.mem.Allocator) void {
        if (safety) for (p.live) |n| std.debug.assert(n == 0); // a block still out would be used after free
        var it = p.chunks;
        while (it) |chunk| {
            it = chunk.next;
            backing.rawFree(@as([*]u8, @ptrCast(chunk))[0..chunk.len], .fromByteUnits(granule), @returnAddress());
        }
        p.* = .{};
    }
};

/// Chunk allocations and backing calls for large blocks the hook pool made since the allocator was installed: steady
/// after warm-up, so a test can check that a warm frame made none.
pub fn hookPoolStats() struct { grows: usize, passed: usize } {
    return .{ .grows = hook_pool.grows, .passed = hook_pool.passed };
}

fn hookAlloc(_: ?*anyopaque, size: usize, alignment: usize) callconv(.c) ?*anyopaque {
    // Effekseer dereferences the result unchecked, so failure cannot be reported.
    return hook_pool.alloc(hook_counting.allocator(), size, alignment) orelse
        @panic("Effekseer allocation failed: OutOfMemory");
}

fn hookFree(_: ?*anyopaque, ptr: ?*anyopaque, size: usize, alignment: usize) callconv(.c) void {
    const bytes: [*]u8 = @ptrCast(ptr orelse return);
    hook_pool.free(hook_counting.allocator(), bytes, size, alignment);
}

const c_allocator: c.gk_efk_allocator = .{ .user = null, .alloc = hookAlloc, .free = hookFree };

fn readTrampoline(user: ?*anyopaque, path: [*c]const u8, data: [*c]?*const anyopaque, size: [*c]usize) callconv(.c) bool {
    const loader: *const FileLoader = @ptrCast(@alignCast(user.?));
    const bytes = loader.read(loader.context, std.mem.span(path)) orelse return false;
    data.* = bytes.ptr;
    size.* = bytes.len;
    return true;
}

fn textureCreate(user: ?*anyopaque, data: ?*const anyopaque, size: usize, mipmaps: bool, width: [*c]i32, height: [*c]i32) callconv(.c) ?*anyopaque {
    const state: *render.State = @ptrCast(@alignCast(user.?));
    const bytes = @as([*]const u8, @ptrCast(data.?))[0..size];
    const record = state.allocator.create(render.EffectTexture) catch return null;
    // Inside `Game.frame` the drawer defers the load: the texture is a token until the frame boundary, which every draw
    // resolves (`render.State.textureFor`), so Effekseer's handle is our record, never a raw SDL texture.
    const texture = state.drawer.loadImage(bytes, .{ .mips = mipmaps }) catch |err| {
        state.allocator.destroy(record);
        hostlog.line(.warn, "Effekseer: texture not loaded: %s", .{hostlog.errorText(err).ptr});
        return null;
    };
    record.* = .{ .texture = texture };
    width.* = @intCast(texture.width);
    height.* = @intCast(texture.height);
    return record;
}

fn textureDestroy(user: ?*anyopaque, texture: ?*anyopaque) callconv(.c) void {
    const state: *render.State = @ptrCast(@alignCast(user.?));
    const record: *render.EffectTexture = @ptrCast(@alignCast(texture.?));
    state.drawer.releaseTexture(record.texture);
    state.allocator.destroy(record);
}

fn logMessage(_: ?*anyopaque, message: [*c]const u8) callconv(.c) void {
    hostlog.line(.warn, "%s", .{message});
}

pub const Manager = struct {
    ptr: *c.gk_efk_manager,
    /// Null without `Options.drawer`.
    state: ?*render.State = null,

    pub fn init(options: Options) Error!Manager {
        if (options.max_instances == 0) return error.InvalidArgument;
        const same = if (hook_allocator) |held|
            if (options.allocator) |wanted| held.ptr == wanted.ptr and held.vtable == wanted.vtable else false
        else
            options.allocator == null;
        if (allocator_refs > 0 and !same) return error.ManagerUnavailable;
        const state: ?*render.State = if (options.drawer) |drawer| render.State.create(drawer, options.gpu_particles) catch return error.ManagerUnavailable else null;
        errdefer if (state) |s| s.destroy();
        const first = allocator_refs == 0;
        if (first) {
            // The pool was emptied when the last reference dropped (or a first create failed): its chunks belong to the
            // allocator being replaced.
            std.debug.assert(hook_pool.chunks == null);
            hook_allocator = options.allocator;
            if (options.allocator) |a| hook_counting.backing = host.profiler.CountingAllocator.unwrap(a);
        }
        var gpu: c.gk_efk_gpu = undefined;
        if (state) |s| gpu = .{
            .texture_create = textureCreate,
            .create_user = s,
            .texture_destroy = textureDestroy,
            .destroy_user = s,
            .log = logMessage,
            .log_user = null,
            .gpu_particles = s.gpu_particles,
            .particle_capacity = options.gpu_particle_capacity,
        };
        const c_options: c.gk_efk_options = .{
            .max_instances = options.max_instances,
            .allocator = if (options.allocator != null) &c_allocator else null,
            .gpu = if (state != null) &gpu else null,
        };
        var created = c.gk_efk_manager_create(&c_options);
        if (builtin.is_test and testing_fail_create) {
            // Like the wrapper's own failure after Effekseer allocated: everything freed, the pool's chunks still held.
            testing_fail_create = false;
            if (created) |made| c.gk_efk_manager_destroy(made);
            created = null;
        }
        const ptr = created orelse {
            if (first) {
                // The failed create grew the pool from this allocator; the next first init may bring another.
                if (hook_allocator != null) hook_pool.deinit(hook_counting.allocator());
                hook_allocator = null;
            }
            return error.ManagerUnavailable;
        };
        allocator_refs += 1;
        if (state) |s| s.manager = ptr;
        return .{ .ptr = ptr, .state = state };
    }

    /// Effects loaded from this manager may be released before or after it. With `Options.drawer` the renderer state
    /// lives on until the last of them is released, so the drawer must outlive that release.
    pub fn deinit(self: Manager) void {
        // Always: the drawer outlives the manager, and a listener left behind would call a freed state.
        self.unlistenFormats();
        c.gk_efk_manager_destroy(self.ptr);
        if (self.state) |s| s.managerGone();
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
        const effect: Effect = .{ .ptr = out.?, .state = self.state };
        if (self.state) |s| s.effects += 1;
        if (options.magnification != 1 and effect.version() < 8)
            hostlog.line(.info, "Effekseer: effect '%s' is format version %d, where the load magnification only scales some parameters; use Manager.setScale or re-export it", .{ @as([*:0]const u8, c.gk_efk_effect_name(effect.ptr)), effect.version() });
        if (builtin.mode == .debug and effect.unsupported().any())
            hostlog.line(.info, "Effekseer: effect '%s' uses features that are not drawn: %s", .{ @as([*:0]const u8, c.gk_efk_effect_name(effect.ptr)), unsupportedText(effect).ptr });
        return effect;
    }

    /// Hot reload for development: replaces the effect's data in place. Playing instances are rebuilt from the new data
    /// and fast-forwarded to the frame they had reached, so handles stay valid and the effect keeps running from where
    /// it was (it does not restart). Textures, models and curves are read again through `loader`; the old ones are
    /// released. Bad data returns `BadEffect` and leaves the old effect as it was. Call it between `update` and
    /// `prepare`, from the thread that drives the manager. Not for shipping builds: it allocates.
    pub fn reloadEffect(self: Manager, effect: Effect, bytes: []const u8, loader: ?FileLoader) Error!void {
        var c_loader: c.gk_efk_file_loader = undefined;
        if (loader) |*l| c_loader = .{ .user = @constCast(l), .read = readTrampoline };
        try check(c.gk_efk_effect_reload(self.ptr, effect.ptr, bytes.ptr, bytes.len, if (loader != null) &c_loader else null));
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

    /// Matrices in Effekseer's layout; build them with `orthographic` and `lookAt`. Culling treats the view as right-handed
    /// (as `lookAt` makes it) and takes the winding from the sign of view times projection; see docs/effects.md.
    pub fn setCamera(self: Manager, view: *const [16]f32, projection: *const [16]f32) void {
        c.gk_efk_set_camera(self.ptr, view, projection);
    }

    /// Sets the camera from a 3D scene's `Camera` and turns on soft particles: effects whose nodes have a soft particle
    /// distance fade where they meet the geometry of the scene drawn under them. The scene must have
    /// `Scene3d.soft_particles` set, the effects' layer must come after the scene's in the frame, and the scene must fill
    /// the target (docs/effects.md "Soft particles"); with no such scene in the frame the effects draw without the fade.
    /// `width` x `height` is the scene's viewport (the target's logical size, as `Scene3d.viewport` resolves): the camera takes its
    /// aspect from it the way `Drawer` does for the scene, so both project alike. `setCamera` and `setPixelCamera` turn the fade
    /// off again.
    pub fn setSceneCamera(self: Manager, camera: host.scene3d.Camera, width: f32, height: f32) void {
        // Effekseer's vertex shaders negate clip y (see `setPixelCamera`), so the matrix is the Vulkan-clip one: the same
        // reversed-Z depth as the scene's, with y flipped.
        var cam = camera;
        cam.clip = .vulkan;
        if (width > 0 and height > 0) cam.setAspect(width / height);
        const view = cam.viewMatrix().m;
        const projection = cam.projectionMatrix().m;
        c.gk_efk_set_camera(self.ptr, &view, &projection);
        c.gk_efk_set_soft_particles(self.ptr, true);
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

    /// Hidden effects keep playing but are not drawn.
    pub fn setShown(self: Manager, handle: Handle, shown: bool) void {
        c.gk_efk_set_shown(self.ptr, @intFromEnum(handle), shown);
    }

    /// Light for the lit shaders: `direction` points toward the light, colours are 0xRRGGBBAA.
    pub fn setLight(self: Manager, direction: [3]f32, color: u32, ambient: u32) void {
        c.gk_efk_set_light(self.ptr, &direction, color, ambient);
    }

    /// An orthographic camera in the pixel space of the target: world x and y are pixels, y down, with `x`, `y` at the
    /// top left corner of a `width` by `height` target like the drawer's sprite layers. An effect played at a sprite's
    /// position therefore draws there. Effekseer's +y points down the screen with it: flip an effect with
    /// `setScale(handle, 1, -1, 1)` if it was authored y-up and must look upright. Depth runs over z in -499 to 500.
    pub fn setPixelCamera(self: Manager, width: f32, height: f32, x: f32, y: f32) void {
        const center = [3]f32{ x + width / 2, y + height / 2, 0 };
        const view = lookAt(.{ center[0], center[1], -500 }, center, .{ 0, -1, 0 });
        // Effekseer's Vulkan shaders negate clip y, so the height is negative to land upright.
        const projection = orthographic(width, -height, 1, 1000);
        self.setCamera(&view, &projection);
    }

    /// Whether GPU particle nodes run: the manager has a drawer, `Options.gpu_particles` is set and the device allows
    /// compute workgroups of 256 threads. Otherwise those nodes are skipped and `Effect.unsupported` reports them.
    pub fn gpuParticlesSupported(self: Manager) bool {
        return if (self.state) |s| s.gpu_particles else false;
    }

    /// Alive GPU particle emitters, and the particles they hold (Effekseer's estimate from emitter time, not a readback).
    pub fn gpuParticles(self: Manager) struct { emitters: u32, particles: u32 } {
        return .{ .emitters = c.gk_efk_gpu_emitters(self.ptr), .particles = @intCast(@max(0, c.gk_efk_gpu_particles(self.ptr))) };
    }

    /// Runs the compute step of GPU particle emitters for every `update` since the last call, in compute passes on `cmd`:
    /// clear new emitters, spawn, update. Call it outside any render pass, before `prepare`; the drawer does for a frame's
    /// effects layers. Does nothing when GPU particles are unsupported or nothing was updated. It runs at most the last
    /// four updates' steps: a host that skips frames drops older ones and its particles lag, rather than simulating an
    /// unbounded burst. The steps are consumed when recorded, so if this or the submit then fails they are not retried.
    pub fn compute(self: Manager, cmd: *sdl.SDL_GPUCommandBuffer) !void {
        const state = self.state orelse return error.NoRenderer;
        if (!state.gpu_particles) return;
        var frame: c.gk_efk_compute_frame = undefined;
        if (state.reserved) |reserved| {
            frame = reserved;
            state.reserved = null;
        } else {
            // Not reserved: the data textures are created now, inside the command buffer being recorded.
            try check(c.gk_efk_record_compute(self.ptr, &frame));
            try state.createDataTextures(&frame);
        }
        try state.runCompute(self.ptr, cmd, &frame);
    }

    /// Records the GPU particle compute steps and creates the textures they sample, before the frame's command buffer
    /// exists: a texture is not created while a command buffer is being recorded. The drawer calls it for every effects
    /// layer before it acquires the frame's command buffer; code that drives `compute` itself should call it before
    /// acquiring its own. `compute` then uses what this recorded.
    pub fn reserve(self: Manager) !void {
        const state = self.state orelse return error.NoRenderer;
        if (!state.gpu_particles or state.reserved != null) return;
        var frame: c.gk_efk_compute_frame = undefined;
        try check(c.gk_efk_record_compute(self.ptr, &frame));
        state.reserved = frame;
        try state.createDataTextures(&frame);
    }

    /// Colour format of the render pass `draw` records into; the drawer sets it for its own passes. The default is the
    /// RGBA8 offscreen format.
    pub fn setTargetFormat(self: Manager, format: sdl.SDL_GPUTextureFormat) void {
        if (self.state) |s| s.format = format;
    }

    /// Runs Effekseer's draw once per layer in `layer_mask` (bit n selects effects set to layer n) with the current
    /// camera and records the result, then uploads the vertices in a copy pass on `cmd`. Call it outside any render
    /// pass of `cmd`, after `update` and `setCamera`. The drawer calls it for a frame's effects layers.
    pub fn prepare(self: Manager, cmd: *sdl.SDL_GPUCommandBuffer, layer_mask: u32) !void {
        const state = self.state orelse return error.NoRenderer;
        var frame: c.gk_efk_frame = undefined;
        try check(c.gk_efk_record(self.ptr, layer_mask, c.GK_EFK_INVALID_HANDLE, &frame));
        try state.upload(self.ptr, cmd, &frame, true);
    }

    /// Replays one layer of the last `prepare` inside `pass` (a render pass of `cmd`) and returns the number
    /// of draws. The pass must target `setTargetFormat`'s format. It binds its own pipelines, buffers, uniforms and
    /// samplers and leaves them bound: rebind what you need afterwards.
    pub fn draw(self: Manager, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5) !u32 {
        const state = self.state orelse return error.NoRenderer;
        return state.draw(cmd, pass, layer);
    }

    /// The `gpu.Layer.external` payload that draws this manager's effects set to Effekseer layer `layer` (0..31, see
    /// `setLayer`) where it sits in a drawer frame: the drawer runs `compute` and `prepare` once per manager before the
    /// frame's first pass, with every layer the manager has in the frame, and `draw` in place. Set the manager's camera
    /// for the target first, for example with `setPixelCamera`. Fails with `NoRenderer` when the manager has no drawer.
    pub fn externalLayer(self: Manager, layer: u5) error{NoRenderer}!host.gpu.ExternalLayer {
        const state = self.state orelse return error.NoRenderer;
        return .{ .owner = state, .layer = layer, .vtable = &external_vtable };
    }

    const external_vtable: host.gpu.ExternalLayer.VTable = .{ .reserve = externalReserve, .prepare = externalPrepare, .finish = externalFinish, .draw = externalDraw };

    fn externalReserve(owner: *anyopaque) host.gpu.hook.Error!void {
        const state: *render.State = @ptrCast(@alignCast(owner));
        const manager: Manager = .{ .ptr = state.manager.?, .state = state };
        manager.reserve() catch |err| return host.gpu.hook.narrow(err);
    }

    fn externalPrepare(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, layer_mask: u32) host.gpu.hook.Error!void {
        const state: *render.State = @ptrCast(@alignCast(owner));
        const manager: Manager = .{ .ptr = state.manager.?, .state = state };
        manager.compute(cmd) catch |err| return host.gpu.hook.narrow(err);
        manager.prepare(cmd, layer_mask) catch |err| return host.gpu.hook.narrow(err);
    }

    fn externalFinish(owner: *anyopaque, submitted: bool) void {
        const state: *render.State = @ptrCast(@alignCast(owner));
        // A reservation `compute` did not consume (the frame failed before it) names data of effects that may be
        // released before the next frame: drop it. Its steps are lost, like any recorded step whose submit fails.
        state.reserved = null;
        if (submitted) state.fresh.clearRetainingCapacity() else state.discardUploads();
    }

    /// For code that calls `compute` and `prepare` itself instead of using `gpu.Layer.external` (which the drawer does for
    /// you): tell the manager whether the command buffer they recorded into was submitted. When it was cancelled instead,
    /// the buffers and textures they created hold no data, and passing false makes the next `prepare` upload them again.
    /// Call it once per command buffer, after the submit or cancel; skipping it only grows a list of ids.
    pub fn finish(self: Manager, submitted: bool) void {
        if (self.state) |state| externalFinish(state, submitted);
    }

    fn externalDraw(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5, target_format: sdl.SDL_GPUTextureFormat) host.gpu.hook.Error!u32 {
        const state: *render.State = @ptrCast(@alignCast(owner));
        state.format = target_format;
        return state.draw(cmd, pass, layer) catch |err| host.gpu.hook.narrow(err);
    }

    pub const WarmOptions = struct {
        /// Effekseer frames (1/60 s) to step through each effect.
        frames: u32 = 90,
        /// Target format to create pipelines for. Null keeps `setTargetFormat`'s.
        format: ?sdl.SDL_GPUTextureFormat = null,
    };

    /// Creates the pipelines and model buffers `effects` need by playing each one aside and stepping it through its
    /// first `frames`, so the first real draw does not hitch. Other playing effects are not advanced or drawn.
    /// Effects that start drawing something new after `frames` still create a pipeline on first use. Set the camera
    /// (`setPixelCamera`, `setCamera`) and the target format first: a pipeline's front-face winding follows the camera, so
    /// warming under another camera leaves the real draws to create theirs.
    pub fn warm(self: Manager, effects: []const Effect, options: WarmOptions) !void {
        const state = self.state orelse return error.NoRenderer;
        // Remembered before the work, so a failed warm is still re-run by the format listener (`listenFormats`).
        var ptrs: [render.warm_memory]*c.gk_efk_effect = undefined;
        const kept = @min(effects.len, ptrs.len);
        for (effects[0..kept], ptrs[0..kept]) |effect, *out| out.* = effect.ptr;
        state.remember(ptrs[0..kept], effects.len, options.frames);
        const format = options.format orelse state.format;
        var first: ?anyerror = null;
        self.warmEffects(state, effects, .{ .frames = options.frames, .format = format }) catch |err| {
            first = err;
        };
        // With the format listener registered, the other formats the drawer has built are warmed too (it announced them before this call, so it
        // will not announce them again): `listenFormats` then `warm` ends with every built format warmed once, as `warm` then `listenFormats` does.
        // These extra warms leave the random stream where the plain warm left it, so both call orders draw the same stream.
        const rand = c.gk_efk_rand_state(self.ptr);
        defer c.gk_efk_set_rand_state(self.ptr, rand);
        for (state.known) |known| {
            if (known == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or state.isWarmed(known)) continue;
            self.warmEffects(state, effects, .{ .frames = options.frames, .format = known }) catch |err| {
                if (first == null) first = err;
            };
        }
        state.format = format;
        if (first) |err| return err;
    }

    fn warmEffects(self: Manager, state: *render.State, effects: []const Effect, options: WarmOptions) !void {
        if (options.format) |format| state.format = format;
        state.warm_runs += 1;
        if (state.format == state.fail_warm_format) return error.InjectedWarmFailure;
        state.fresh.clearRetainingCapacity();
        const device = state.drawer.device;
        const cmd = try device.command();
        var submitted = false;
        errdefer if (!submitted) {
            state.discardUploads();
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
        };
        for (effects) |effect| {
            try self.warmGpuParticles(state, effect);
            const handle = self.play(effect, 0, 0, 0);
            defer {
                self.setShown(handle, false);
                self.stop(handle);
            }
            for (0..options.frames) |_| {
                c.gk_efk_update_handle(self.ptr, @intFromEnum(handle), 1);
                var frame: c.gk_efk_frame = undefined;
                try check(c.gk_efk_record(self.ptr, 0xffff_ffff, @intFromEnum(handle), &frame));
                try state.upload(self.ptr, cmd, &frame, false);
            }
        }
        submitted = true;
        if (!device.submit(cmd)) {
            state.discardUploads();
            return error.GpuSubmit;
        }
        state.fresh.clearRetainingCapacity();
        state.markWarmed(state.format);
    }

    /// Registers this manager with the drawer it was made with (`Drawer.addFormatListener`), so the pipelines of the effects it was last warmed with
    /// (`warm`) are created at the frame boundary for every colour format the drawer starts to render an effects layer in: the swapchain's format once a
    /// frame presents (or `Drawer.warm` is given one) and the HDR world's RGBA16F when post turns HDR on, which today is the manual
    /// `warm(effects, .{ .format = drawer.postWorldFormat() })`. The first frame in a new format then creates no pipeline mid-frame.
    ///
    /// Either order works and ends with every built format warmed once for the remembered effects: `warm` then `listenFormats` (registering announces the
    /// formats already built, and the ones `warm` did are skipped), or `listenFormats` then `warm` (the call also warms the built formats the drawer
    /// announced before it). A format the manager already warmed for the remembered set is never warmed again; a new `warm` call starts the set over.
    /// The manual `warm(.., .{ .format = .. })` keeps working, listener or not, and the listener is optional: a game that warms per format itself is
    /// correct without it, and the first frame in a format it missed only creates its pipeline there (counted as a violation, never a failure).
    ///
    /// A listener-driven warm uses the manager's current camera (the pipelines' winding follows it, so set it first) and the `WarmOptions.frames` of
    /// the remembered call, restores `setTargetFormat`'s format and the manager's random stream (so the seeds of the effects played after it are the ones
    /// they would have had without it), and does **not** leave live effects untouched in three small ways: each warm instance takes one handle id from
    /// Effekseer's counter (ids are opaque; the counter is private, and reusing the id of a stopped effect that is not collected yet would clash) and keeps
    /// its particles in the `Options.max_instances` pool until the next `update` removes the stopped set (a pool nearly full at a format change can lose
    /// spawns in that frame; the manual `warm` does the same), and its `Flip` refreshes the rendering copy of every live effect, so a change made to one after its last `update` (`setLocation`, a play not yet updated) is
    /// drawn in the frame of the warm instead of the next one. It happens only in a frame that follows a format change.
    ///
    /// The manager remembers the effects as pointers copied into a fixed array of `render.warm_memory` (64; more are logged once and not re-warmed on a
    /// format change: warm them by hand) when `warm` is called, and forgets one on `Effect.release`: no slice has to outlive the call. A format change with
    /// nothing remembered warms nothing. A warm that fails (an out-of-memory, a lost device) does not stop the other formats of the same change; the
    /// first error is returned to the drawer, which logs it once and reports the failed format again at the next change.
    /// `Manager.deinit` removes the listener (the drawer outlives the manager). Adding twice is harmless. Frame boundary only: it fails while composing or
    /// recording, and with `NoRenderer` without a drawer. A headless drawer never notifies.
    pub fn listenFormats(self: Manager) !void {
        const state = self.state orelse return error.NoRenderer;
        try state.drawer.addFormatListener(.{ .owner = state, .notify = notifyFormats });
    }

    /// Removes what `listenFormats` registered; a no-op when it was not. Safe after the effects are released.
    pub fn unlistenFormats(self: Manager) void {
        const state = self.state orelse return;
        state.drawer.removeFormatListener(state);
        state.known = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
    }

    fn notifyFormats(owner: *anyopaque, p: *const host.gpu.hook.FormatChange) host.gpu.hook.Error!void {
        const state: *render.State = @ptrCast(@alignCast(owner));
        if (state.manager_gone) return;
        state.known = p.formats;
        if (state.warmed_len == 0) return;
        const manager: Manager = .{ .ptr = state.manager.?, .state = state };
        var effects: [render.warm_memory]Effect = undefined;
        for (state.warmed[0..state.warmed_len], effects[0..state.warmed_len]) |ptr, *out| out.* = .{ .ptr = ptr, .state = state };
        const saved_format = state.format;
        defer state.format = saved_format;
        // Each warm instance plays from the manager's random stream: put it back, so the live effects played later get the seeds they would have had.
        const rand = c.gk_efk_rand_state(manager.ptr);
        defer c.gk_efk_set_rand_state(manager.ptr, rand);
        var first: ?host.gpu.hook.Error = null;
        for (0..host.gpu.hook.slot_count) |slot| {
            if (!p.slotBuilt(slot) or state.isWarmed(p.formats[slot])) continue;
            manager.warmEffects(state, effects[0..state.warmed_len], .{ .frames = state.warm_frames, .format = p.formats[slot] }) catch |err| {
                if (first == null) first = host.gpu.hook.narrow(err);
            };
        }
        if (first) |err| return err;
    }

    /// GPU particle render pipelines the effects will need (their blend types), made by `warm` too.
    fn warmGpuParticles(self: Manager, state: *render.State, effect: Effect) !void {
        if (!state.gpu_particles) return;
        const blends = c.gk_efk_effect_gpu_blends(effect.ptr);
        for (0..8) |blend| {
            if (blends & (@as(u32, 1) << @intCast(blend)) == 0) continue;
            var probe = std.mem.zeroes(c.gk_efk_draw);
            probe.shader = c.GK_EFK_SHADER_GPU_PARTICLES;
            probe.blend = @intCast(blend);
            probe.cull = 2;
            _ = try state.pipeline(&probe);
        }
        _ = self;
    }

    pub fn stats(self: Manager) RenderStats {
        return if (self.state) |s| s.stats else .{};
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

var unsupported_text: [96:0]u8 = undefined;

fn unsupportedText(effect: Effect) [:0]const u8 {
    const text = std.fmt.bufPrint(unsupported_text[0 .. unsupported_text.len - 1], "{f}", .{effect.unsupported()}) catch return "many";
    unsupported_text[text.len] = 0;
    return unsupported_text[0..text.len :0];
}

fn check(status: c.gk_efk_status) Error!void {
    return switch (status) {
        c.GK_EFK_OK => {},
        c.GK_EFK_INVALID_ARGUMENT => error.InvalidArgument,
        c.GK_EFK_OUT_OF_MEMORY => error.OutOfMemory,
        c.GK_EFK_BAD_EFFECT => error.BadEffect,
        c.GK_EFK_NO_RENDERER => error.NoRenderer,
        c.GK_EFK_INTERNAL => error.Internal,
        else => unreachable,
    };
}
