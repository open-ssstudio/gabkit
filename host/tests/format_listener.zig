//! The format listener (`Drawer.addFormatListener`, `hook.FormatListener`): what a module hears when the renderer's format slots change, and when.
//! Adding notifies once with the current formats; the swapchain's slot (a `warm` given another swapchain format, or a windowed present) and the HDR
//! slot (`enablePost`, `setPostConfig`, a config set while composing) notify at a frame boundary, never in a frame that records; no change is
//! no call; a failing `notify` is logged once and its slots reported again on the next change; removal is idempotent; a warm frame allocates and creates nothing.
//! Re-entrancy: a `notify` may remove itself or another listener (marked, dropped after the round) and its add is refused; a post config set from a
//! draw callback (the frame records) is heard at the next boundary, never inside the frame.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const hook = gpu.hook;
const modkit = @import("modkit.zig");

const Color = ui.draw.Color;
const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const picture = 64;
const invalid: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
const rgba: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
const bgra: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
const srgb: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB;
const hdr: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
const bit_rgba: u8 = 1 << hook.slot_rgba8;
const bit_swap: u8 = 1 << hook.slot_swapchain;
const bit_hdr: u8 = 1 << hook.slot_hdr;

/// Records every notification; `fail` makes `notify` return an error; `composing_seen` notes whether the compose window was open or the
/// boundary missing (creation allowed means `Guard.composing()` is false).
const Spy = struct {
    calls: u32 = 0,
    last: hook.FormatChange = undefined,
    fail: bool = false,
    saw_composing: bool = false,
    /// `Guard.frame_recording` was set during a call: never allowed.
    saw_recording: bool = false,
    log: [32]hook.FormatChange = undefined,
    /// Re-entrancy: when `armed`, the next call removes `remove_other` and itself (if `remove_self`), and tries to add `add_other`.
    drawer: ?*gpu.Drawer = null,
    armed: bool = false,
    remove_other: ?*Spy = null,
    remove_self: bool = false,
    add_other: ?*Spy = null,
    add_error: ?anyerror = null,

    fn notify(owner: *anyopaque, p: *const hook.FormatChange) hook.Error!void {
        const self: *Spy = @ptrCast(@alignCast(owner));
        if (self.calls < self.log.len) self.log[self.calls] = p.*;
        self.calls += 1;
        self.last = p.*;
        if (gpu.Guard.composing()) self.saw_composing = true;
        if (gpu.Guard.frame_recording) self.saw_recording = true;
        if (self.armed) {
            self.armed = false;
            const drawer = self.drawer.?;
            if (self.remove_other) |other| drawer.removeFormatListener(other);
            if (self.add_other) |other| drawer.addFormatListener(other.listener()) catch |err| {
                self.add_error = err;
            };
            if (self.remove_self) drawer.removeFormatListener(self);
        }
        if (self.fail) return error.EffectFailed;
    }

    fn listener(self: *Spy) hook.FormatListener {
        return .{ .owner = self, .notify = notify };
    }
};

const Rig = struct {
    device: gpu.Device,
    drawer: *gpu.Drawer,
    target: gpu.Offscreen,

    fn init(counter: *std.testing.FailingAllocator, config: ?gpu.PostConfig) !Rig {
        var device = try modkit.gpuDevice();
        errdefer {
            device.deinit();
            sdl.SDL_Quit();
        }
        const a = std.testing.allocator;
        const drawer = try a.create(gpu.Drawer);
        errdefer a.destroy(drawer);
        drawer.* = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 128 });
        errdefer drawer.deinit();
        if (config) |c| try drawer.enablePost(c);
        const target = try gpu.Offscreen.init(device, picture, picture);
        errdefer target.deinit();
        return .{ .device = device, .drawer = drawer, .target = target };
    }

    fn deinit(rig: *Rig) void {
        rig.target.deinit();
        rig.drawer.deinit();
        std.testing.allocator.destroy(rig.drawer);
        rig.device.deinit();
        sdl.SDL_Quit();
    }

    /// One frame, inside the compose window, of a plain scene (in a post bracket when `post`).
    fn frame(rig: *Rig, post: bool) !gpu.Stats {
        const world = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = picture, .h = picture }, .tint = .{ .r = 90, .g = 90, .b = 90, .a = 255 } } }};
        const bracket = [_]gpu.Layer{ .post_world, .{ .world = &world }, .{ .post = .{} } };
        const plain = [_]gpu.Layer{.{ .world = &world }};
        return modkit.composed(rig.drawer, rig.target, .{ .clear = clear, .layers = if (post) &bracket else &plain });
    }

    fn warmOn(rig: *Rig, swapchain: ?sdl.SDL_GPUTextureFormat) !void {
        try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = swapchain });
    }
};

test "adding notifies once with the current formats, and the swapchain's slot is told when a boundary knows it" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    // Before any present: RGBA8 only, a change from invalid.
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    try std.testing.expectEqual(bit_rgba, spy.last.changed);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ rgba, invalid, invalid }, &spy.last.formats);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ invalid, invalid, invalid }, &spy.last.previous);
    try std.testing.expect(spy.last.slotBuilt(hook.slot_rgba8) and !spy.last.slotBuilt(hook.slot_swapchain));
    // Frames that change nothing do not call.
    for (0..4) |_| _ = try rig.frame(false);
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    // The first boundary that has a swapchain format.
    try rig.warmOn(bgra);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_swap, spy.last.changed);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ rgba, bgra, invalid }, &spy.last.formats);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ rgba, invalid, invalid }, &spy.last.previous);
    try std.testing.expect(!spy.saw_composing);
    // A late listener hears every built slot at once.
    var late: Spy = .{};
    try rig.drawer.addFormatListener(late.listener());
    defer rig.drawer.removeFormatListener(&late);
    try std.testing.expectEqual(@as(u32, 1), late.calls);
    try std.testing.expectEqual(bit_rgba | bit_swap, late.last.changed);
    // The swapchain's format changing is told again, from the previous one.
    try rig.warmOn(rgba);
    try std.testing.expectEqual(@as(u32, 2), spy.calls); // an RGBA8 swapchain leaves its slot as it was
    try rig.warmOn(srgb);
    try std.testing.expectEqual(@as(u32, 3), spy.calls);
    try std.testing.expectEqual(bit_swap, spy.last.changed);
    try std.testing.expectEqual(bgra, spy.last.previous[hook.slot_swapchain]);
    try std.testing.expectEqual(srgb, spy.last.formats[hook.slot_swapchain]);
    try std.testing.expectEqual(@as(u32, 2), late.calls);
    try std.testing.expect(!spy.saw_composing and !late.saw_composing);
}

test "a presented window's swapchain format is told, and a change of it is told again (skipped where no window can be claimed)" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    const window = sdl.SDL_CreateWindow("format listener", picture, picture, if (@import("builtin").os.tag == .macos) sdl.SDL_WINDOW_HIDDEN else 0) orelse return error.SkipZigTest;
    defer sdl.SDL_DestroyWindow(window);
    if (!sdl.SDL_ClaimWindowForGPUDevice(rig.device.handle, window)) return error.SkipZigTest;
    defer sdl.SDL_ReleaseWindowFromGPUDevice(rig.device.handle, window);
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    const world = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = picture, .h = picture }, .tint = .{ .r = 90, .g = 90, .b = 90, .a = 255 } } }};
    const layers = [_]gpu.Layer{.{ .world = &world }};
    const present = struct {
        fn run(drawer: *gpu.Drawer, w: *sdl.SDL_Window, l: []const gpu.Layer) !void {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = drawer.present(w, .{ .clear = clear, .layers = l }) catch |err| switch (err) {
                error.SwapchainUnavailable, error.SwapchainAcquire => return error.SkipZigTest,
                else => return err,
            };
        }
    }.run;
    try present(rig.drawer, window, &layers);
    const first = rig.drawer.swapchain_format;
    if (first == invalid) {
        // An RGBA8 swapchain draws in the RGBA8 slot and has no slot of its own.
        std.debug.print("format listener window test: the swapchain is RGBA8, so its slot stays invalid\n", .{});
        try std.testing.expectEqual(@as(u32, 1), spy.calls);
        return;
    }
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(first, spy.last.formats[hook.slot_swapchain]);
    try std.testing.expectEqual(bit_swap, spy.last.changed);
    try present(rig.drawer, window, &layers);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    // Another swapchain composition may change the format (a device that offers it).
    const other: sdl.SDL_GPUSwapchainComposition = if (sdl.SDL_WindowSupportsGPUSwapchainComposition(rig.device.handle, window, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR))
        sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR_LINEAR
    else
        return;
    if (!sdl.SDL_SetGPUSwapchainParameters(rig.device.handle, window, other, sdl.SDL_GPU_PRESENTMODE_VSYNC)) return;
    try present(rig.drawer, window, &layers);
    if (rig.drawer.swapchain_format != first) {
        try std.testing.expectEqual(@as(u32, 3), spy.calls);
        try std.testing.expectEqual(first, spy.last.previous[hook.slot_swapchain]);
    } else {
        try std.testing.expectEqual(@as(u32, 2), spy.calls);
    }
}

test "the HDR slot: on notifies, off notifies with an invalid format, on again notifies again, no change is no call" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    // Post on without HDR: no slot changes.
    try rig.drawer.enablePost(.{ .quality = .medium });
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    // HDR on, between frames: told at once.
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest; // a GPU without RGBA16F targets
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_hdr, spy.last.changed);
    try std.testing.expectEqual(hdr, spy.last.formats[hook.slot_hdr]);
    try std.testing.expectEqual(invalid, spy.last.previous[hook.slot_hdr]);
    try std.testing.expectEqual(rgba, spy.last.formats[hook.slot_rgba8]);
    for (0..64) |_| _ = try rig.frame(true);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    // HDR off: the slot goes back to invalid.
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = false });
    try std.testing.expectEqual(@as(u32, 3), spy.calls);
    try std.testing.expectEqual(bit_hdr, spy.last.changed);
    try std.testing.expectEqual(invalid, spy.last.formats[hook.slot_hdr]);
    try std.testing.expectEqual(hdr, spy.last.previous[hook.slot_hdr]);
    try std.testing.expect(!spy.last.slotBuilt(hook.slot_hdr));
    _ = try rig.frame(true);
    try std.testing.expectEqual(@as(u32, 3), spy.calls);
    // On again: told again (the drawer's RGBA16F pipelines are kept, the listener decides what to keep).
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    try std.testing.expectEqual(@as(u32, 4), spy.calls);
    try std.testing.expectEqual(hdr, spy.last.formats[hook.slot_hdr]);
    // The off tier of post is the world pass in RGBA8 too.
    try rig.drawer.setPostConfig(.{ .quality = .off, .hdr = true });
    try std.testing.expectEqual(@as(u32, 5), spy.calls);
    try std.testing.expectEqual(invalid, spy.last.formats[hook.slot_hdr]);
    try std.testing.expect(!spy.saw_composing);
}

test "a post config set while composing is told at the next frame's boundary, before it records" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    }
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    _ = try rig.frame(true);
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_hdr, spy.last.changed);
    try std.testing.expect(!spy.saw_composing and !spy.saw_recording);
}

test "enablePost with HDR notifies at once, between frames" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_hdr, spy.last.changed);
    try std.testing.expectEqual(hdr, spy.last.formats[hook.slot_hdr]);
}

test "removal ends the calls and is idempotent, the registry is bounded, and adding the same owner replaces its entry" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    rig.drawer.removeFormatListener(&spy);
    rig.drawer.removeFormatListener(&spy);
    var never: Spy = .{};
    rig.drawer.removeFormatListener(&never);
    try rig.warmOn(bgra);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    try std.testing.expectEqual(@as(usize, 0), rig.drawer.format_listener_count);

    // Capacity: the error, no call for the refused one, and a slot freed by a removal.
    const capacity = gpu.Drawer.format_listener_capacity;
    var spies: [capacity + 1]Spy = @splat(.{});
    const allocations = counter.allocations;
    for (spies[0..capacity]) |*s| try rig.drawer.addFormatListener(s.listener());
    try std.testing.expectError(error.FormatListenerRegistryFull, rig.drawer.addFormatListener(spies[capacity].listener()));
    try std.testing.expectEqual(@as(u32, 0), spies[capacity].calls);
    try std.testing.expectEqual(capacity, rig.drawer.format_listener_count);
    // The same address again replaces its entry (and is told the current formats again, from invalid), even at capacity.
    try rig.drawer.addFormatListener(spies[3].listener());
    try std.testing.expectEqual(capacity, rig.drawer.format_listener_count);
    try std.testing.expectEqual(@as(u32, 2), spies[3].calls);
    rig.drawer.removeFormatListener(&spies[0]);
    try rig.drawer.addFormatListener(spies[capacity].listener());
    try std.testing.expectEqual(@as(u32, 1), spies[capacity].calls);
    try std.testing.expectEqual(allocations, counter.allocations);
    // Swap-remove keeps the others: a swapchain change reaches every one still registered, once.
    try rig.warmOn(srgb);
    for (spies[1..]) |s| try std.testing.expectEqual(bit_swap, s.last.changed);
    try std.testing.expectEqual(@as(u32, 1), spies[0].calls);
    for (spies[1..]) |*s| rig.drawer.removeFormatListener(s);
    try std.testing.expectEqual(@as(usize, 0), rig.drawer.format_listener_count);
}

test "adding is refused while composing or recording" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.FormatListenerWhileComposing, rig.drawer.addFormatListener(spy.listener()));
    try std.testing.expectEqual(@as(u32, 0), spy.calls);
    try std.testing.expectEqual(@as(usize, 0), rig.drawer.format_listener_count);
    gpu.Guard.compose_open = false;
    gpu.Guard.frame_recording = true;
    defer gpu.Guard.frame_recording = false;
    try std.testing.expectError(error.FormatListenerWhileComposing, rig.drawer.addFormatListener(spy.listener()));
}

test "a failing notify never fails the frame, is logged once per format set, and the next change reports the failed slots again" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{ .fail = true };
    // The failing notify on add is not an error of the add.
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    // Nothing retries without a change.
    for (0..8) |_| _ = try rig.frame(false);
    try rig.warmOn(null);
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    // A change is notified, still failing: the frame goes on, and RGBA8 (which the failed call never delivered) is in `changed` again.
    try rig.warmOn(bgra);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_rgba | bit_swap, spy.last.changed);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ invalid, invalid, invalid }, &spy.last.previous);
    const entry = rig.drawer.format_listeners[0];
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ rgba, bgra, invalid }, &entry.failed);
    try std.testing.expectEqualSlices(sdl.SDL_GPUTextureFormat, &.{ invalid, invalid, invalid }, &entry.seen);
    for (0..8) |_| _ = try rig.frame(false);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    // A new format set after the failures is told, with every slot not yet delivered, and succeeds.
    spy.fail = false;
    try rig.warmOn(srgb);
    try std.testing.expectEqual(@as(u32, 3), spy.calls);
    try std.testing.expectEqual(bit_rgba | bit_swap, spy.last.changed);
    try std.testing.expectEqual(srgb, rig.drawer.format_listeners[0].seen[hook.slot_swapchain]);
    try std.testing.expectEqual(rgba, rig.drawer.format_listeners[0].seen[hook.slot_rgba8]);
}

test "a notify that removes another listener, removes itself and tries to add: the removed is not called, the add is refused, the rest are told" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var a: Spy = .{ .drawer = rig.drawer };
    var b: Spy = .{};
    var c: Spy = .{};
    var d: Spy = .{};
    try rig.drawer.addFormatListener(a.listener());
    try rig.drawer.addFormatListener(b.listener());
    try rig.drawer.addFormatListener(c.listener());
    defer rig.drawer.removeFormatListener(&a);
    defer rig.drawer.removeFormatListener(&b);
    defer rig.drawer.removeFormatListener(&c);
    a.armed = true;
    a.remove_other = &b;
    a.remove_self = true;
    a.add_other = &d;
    try rig.warmOn(bgra);
    try std.testing.expectEqual(@as(u32, 2), a.calls);
    try std.testing.expectEqual(@as(u32, 1), b.calls); // removed by `a` before its turn
    try std.testing.expectEqual(@as(u32, 2), c.calls);
    try std.testing.expectEqual(@as(u32, 0), d.calls);
    try std.testing.expectEqual(error.FormatListenerWhileNotifying, a.add_error.?);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.format_listener_count);
    try std.testing.expect(!rig.drawer.format_listeners[0].dead);
    // Neither is called again; the survivor is.
    try rig.warmOn(srgb);
    try std.testing.expectEqual(@as(u32, 2), a.calls);
    try std.testing.expectEqual(@as(u32, 1), b.calls);
    try std.testing.expectEqual(@as(u32, 3), c.calls);
    // Removing from inside a notify that runs from `addFormatListener` itself.
    var e: Spy = .{ .drawer = rig.drawer, .armed = true, .remove_self = true };
    try rig.drawer.addFormatListener(e.listener());
    try std.testing.expectEqual(@as(u32, 1), e.calls);
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.format_listener_count);
}

test "a post config set from a draw callback (the frame records) is not told inside that frame, only at the next boundary" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, .{ .quality = .medium });
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    const Setter = struct {
        drawer: *gpu.Drawer,
        spy: *Spy,
        fire: bool = true,
        calls_at_set: u32 = 0,
        recording: bool = false,

        fn reserve(owner: *anyopaque) hook.Error!void {
            _ = owner;
        }
        fn prepare(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, mask: u32) hook.Error!void {
            _ = owner;
            _ = cmd;
            _ = mask;
        }
        fn finish(owner: *anyopaque, submitted: bool) void {
            _ = owner;
            _ = submitted;
        }
        fn draw(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5, target_format: sdl.SDL_GPUTextureFormat) hook.Error!u32 {
            _ = cmd;
            _ = pass;
            _ = layer;
            _ = target_format;
            const self: *@This() = @ptrCast(@alignCast(owner));
            if (!self.fire) return 0;
            self.fire = false;
            self.recording = gpu.Guard.frame_recording;
            self.drawer.setPostConfig(.{ .quality = .medium, .hdr = true }) catch |err| return hook.narrow(err);
            self.calls_at_set = self.spy.calls;
            return 0;
        }
        const vtable: gpu.ExternalLayer.VTable = .{ .reserve = reserve, .prepare = prepare, .finish = finish, .draw = draw };
    };
    var setter: Setter = .{ .drawer = rig.drawer, .spy = &spy };
    const world = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = picture, .h = picture }, .tint = .{ .r = 90, .g = 90, .b = 90, .a = 255 } } }};
    const layers = [_]gpu.Layer{ .{ .world = &world }, .{ .external = .{ .owner = &setter, .vtable = &Setter.vtable } } };
    // Not inside the compose window either: only `frame_recording` tells the drawer the frame is being recorded.
    _ = try rig.drawer.render(rig.target, .{ .clear = clear, .layers = &layers });
    try std.testing.expect(setter.recording);
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 1), setter.calls_at_set);
    try std.testing.expectEqual(@as(u32, 1), spy.calls); // nothing during or right after that frame
    try std.testing.expect(!spy.saw_recording);
    _ = try rig.frame(true);
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(bit_hdr, spy.last.changed);
    try std.testing.expect(!spy.saw_recording and !spy.saw_composing);
}

test "a listener with the HDR fallback: when the RGBA16F build fails the slot stays invalid and nothing is notified" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rig = try Rig.init(&counter, null);
    defer rig.deinit();
    var spy: Spy = .{};
    try rig.drawer.addFormatListener(spy.listener());
    defer rig.drawer.removeFormatListener(&spy);
    rig.drawer.fail_hdr_build = true;
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expect(!rig.drawer.hdr_ready);
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    for (0..4) |_| _ = try rig.frame(true);
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    try std.testing.expect(!rig.drawer.post.wantsHdr());
}

test "a headless drawer registers listeners and never notifies" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    var spy: Spy = .{};
    try headless.addFormatListener(spy.listener());
    try headless.enablePost(.{ .quality = .medium, .hdr = true });
    try std.testing.expectEqual(@as(u32, 0), spy.calls);
    headless.removeFormatListener(&spy);
    headless.removeFormatListener(&spy);
    var spies: [gpu.Drawer.format_listener_capacity + 1]Spy = @splat(.{});
    for (spies[0..gpu.Drawer.format_listener_capacity]) |*s| try headless.addFormatListener(s.listener());
    try std.testing.expectError(error.FormatListenerRegistryFull, headless.addFormatListener(spies[gpu.Drawer.format_listener_capacity].listener()));
}

test "modkit: warm frames with listeners allocate and create nothing over 64 frames, and the R1 violations stay 0" {
    for ([_]bool{ false, true }) |with_post| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var rig = try Rig.init(&counter, if (with_post) gpu.PostConfig{ .quality = .medium, .hdr = true } else null);
        defer rig.deinit();
        var spy: Spy = .{};
        var other: Spy = .{};
        const violations = gpu.gpu_counters.violations;
        try rig.drawer.addFormatListener(spy.listener());
        defer rig.drawer.removeFormatListener(&spy);
        try rig.drawer.addFormatListener(other.listener());
        defer rig.drawer.removeFormatListener(&other);
        try rig.drawer.warm(.{ .target = rig.target });
        _ = try rig.frame(with_post);
        const calls = spy.calls;
        const allocations = counter.allocations;
        const resizes = counter.resize_index;
        const counters = gpu.gpu_counters.*;
        for (0..64) |_| _ = try rig.frame(with_post);
        try rig.drawer.wait();
        try std.testing.expectEqual(calls, spy.calls);
        try std.testing.expectEqual(allocations, counter.allocations);
        try std.testing.expectEqual(resizes, counter.resize_index);
        try std.testing.expectEqual(counters.textures_created, gpu.gpu_counters.textures_created);
        try std.testing.expectEqual(counters.buffers_created, gpu.gpu_counters.buffers_created);
        try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
        try std.testing.expect(!spy.saw_recording and !other.saw_recording and !spy.saw_composing);
    }
}
