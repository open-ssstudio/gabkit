//! What a game's `draw` fills. The Loop owns the storage and binds it before any `draw` hook, so plugin order does not
//! matter and a plugin can be replaced. `render` (or a replacement) reads `Frame.display()` and presents it. `draw`
//! takes a const World, so drawing cannot change the simulation.
//!
//! On screen, bottom to top: `below` world commands, `layers` in push order, the UI `screens` in attach order, then
//! `above` world commands, then `top`, the dev tools overlay. A game that needs another order pushes everything as
//! `layers`.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const Color = host.ui.draw.Color;
const app_mod = @import("app.zig");
const Ctx = app_mod.Ctx;
const gk_world = @import("gk_world");
const hostlog = @import("../log.zig");

/// Capacities of one frame's lists. A game overrides them with `pub const frame_capacity: engine.FrameCapacity`.
/// A list that fills past 80% logs one warning, and one that overflows fails the push with `error.CapacityExceeded`.
pub const Capacity = struct {
    /// World commands under the UI.
    world: usize = 4096,
    /// World commands over the UI (the profiler overlay uses up to 2048 of them, the failure line up to 1000, the dev build banner up to 1000).
    overlay: usize = 4096,
    /// Explicit `gpu.Layer`s.
    layers: usize = 16,
    /// UI screens: the screen stack and popups.
    screens: usize = 8,
    effects: usize = 4,
};

const Note = struct {
    name: [:0]const u8,
    warned: bool = false,
};

/// A fixed-capacity list in storage the Loop owns.
pub fn List(comptime T: type) type {
    return struct {
        const Self = @This();
        buf: []T = &.{},
        len: usize = 0,
        note: ?*Note = null,

        pub fn push(l: *Self, item: T) error{CapacityExceeded}!void {
            if (l.len == l.buf.len) return error.CapacityExceeded;
            l.buf[l.len] = item;
            l.len += 1;
            l.watch();
        }

        pub fn pushAll(l: *Self, items: []const T) error{CapacityExceeded}!void {
            if (items.len > l.buf.len - l.len) return error.CapacityExceeded;
            @memcpy(l.buf[l.len..][0..items.len], items);
            l.len += items.len;
            l.watch();
        }

        pub fn slice(l: *const Self) []const T {
            return l.buf[0..l.len];
        }

        fn watch(l: *Self) void {
            const note = l.note orelse return;
            if (note.warned or l.len * 5 < l.buf.len * 4) return;
            note.warned = true;
            if (builtin.is_test and @import("app.zig").quiet_in_tests) return;
            hostlog.line(.warn, "engine: frame list \"%s\" is at 80%% of its capacity (%d); raise `frame_capacity`", .{ note.name.ptr, @as(c_int, @intCast(l.buf.len)) });
        }
    };
}

/// The frame's memory: allocated once at setup by the Loop, never during a frame.
pub const Storage = struct {
    below: []gpu.World = &.{},
    above: []gpu.World = &.{},
    layers: []gpu.Layer = &.{},
    screens: []gpu.UiLayer = &.{},
    effects: []gpu.FrameEffect = &.{},
    /// `display()` composes the final layer order here.
    composed: []gpu.Layer = &.{},
    notes: [5]Note = .{
        .{ .name = "world" },
        .{ .name = "overlay" },
        .{ .name = "layers" },
        .{ .name = "screens" },
        .{ .name = "effects" },
    },

    pub fn init(gpa: std.mem.Allocator, cap: Capacity) !Storage {
        var s: Storage = .{};
        errdefer s.deinit(gpa);
        s.below = try gpa.alloc(gpu.World, cap.world);
        s.above = try gpa.alloc(gpu.World, cap.overlay);
        s.layers = try gpa.alloc(gpu.Layer, cap.layers);
        s.screens = try gpa.alloc(gpu.UiLayer, cap.screens);
        s.effects = try gpa.alloc(gpu.FrameEffect, cap.effects);
        s.composed = try gpa.alloc(gpu.Layer, cap.layers + cap.screens + 3);
        return s;
    }

    pub fn deinit(s: *Storage, gpa: std.mem.Allocator) void {
        gpa.free(s.below);
        gpa.free(s.above);
        gpa.free(s.layers);
        gpa.free(s.screens);
        gpa.free(s.effects);
        gpa.free(s.composed);
        s.* = .{};
    }

    pub fn frame(s: *Storage, ctx: *Ctx, alpha: f32, size: [2]f32) Frame {
        return .{
            .ctx = ctx,
            .alpha = alpha,
            .dt = ctx.frame_dt,
            .size = size,
            .below = .{ .buf = s.below, .note = &s.notes[0] },
            .above = .{ .buf = s.above, .note = &s.notes[1] },
            .layers = .{ .buf = s.layers, .note = &s.notes[2] },
            .screens = .{ .buf = s.screens, .note = &s.notes[3] },
            .effects = .{ .buf = s.effects, .note = &s.notes[4] },
            .composed = s.composed,
            .world_ptr = ctx.world_ptr,
            .world_id = ctx.world_id,
        };
    }
};

pub const Frame = struct {
    ctx: *Ctx,
    /// How far the frame is into the next tick, 0 to 1, for interpolating drawn positions.
    alpha: f32,
    /// Real seconds since the previous drawn frame, for UI animation and other presentation work; never for game rules
    /// (those use `ctx.dt`, the fixed step, so replays and rewinds stay deterministic). The same value as `ctx.frame_dt`,
    /// which the `frame` hooks see (0 in `tick`, like `alpha`). 0 on the first frame, capped at `host.app.max_frame_dt`
    /// after a pause or a stall, and the fixed step under a fixed-step agent run (`--gk-fixed-step`, `--gk-script`,
    /// `--gk-record`; the first frame too), so such a run is the same on any machine. It is not scaled by `gk-ctl` time
    /// controls and keeps running while the game is paused. 0 when a frame is built without a host (tests).
    dt: f32 = 0,
    /// Drawable size in pixels.
    size: [2]f32 = .{ 0, 0 },
    clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    below: Worlds = .{},
    above: Worlds = .{},
    /// Explicit layers (sprites, particles, post brackets, 3D scenes, several world layers), in push order.
    layers: List(gpu.Layer) = .{},
    /// UI screens, bottom to top; the ui plugin fills it. A `gpu.UiLayer` carries the paint table and the textures.
    screens: List(gpu.UiLayer) = .{},
    /// Frame-level effects (screen wipes), run after the last layer.
    effects: List(gpu.FrameEffect) = .{},
    /// The text engine the ui plugin owns, for text a game lays out itself in `draw` (`host.WorldText`). The Loop sets it before
    /// any `draw` hook runs, so it is there for every plugin and for the game, with or without screens attached. Null without a
    /// host window (headless runs, tests), and when the ui plugin was replaced or not added: check it. Reserve layouts at setup
    /// (`Engine.reserveText`); the glyph uploads are captured for you.
    text_engine: ?host.ui.text_api.Engine = null,
    /// The glyph atlas the UI screens and `text_engine` share. The Loop captures it once after the game's `draw`, so every
    /// glyph laid out in the frame is in it; leave it null unless the game replaced the ui plugin and owns its engine.
    text: ?gpu.Text = null,
    composed: []gpu.Layer = &.{},
    /// The layer drawn after everything else, over the UI and `above`: the dev tools overlay (`engine.devtools` sets it
    /// in its `draw`). `display()` leaves it out when `layers` already holds the same layer, so a game that still pushes
    /// the overlay itself does not draw it twice.
    top: ?gpu.Layer = null,
    /// The World, const, for `readWorld`: the Loop copies it from the Ctx before clearing it there.
    world_ptr: ?*const anyopaque = null,
    world_id: ?gk_world.TypeId = null,
    /// Set by `skipPresent`; every frame starts with it off.
    skip_present: bool = false,

    pub const Worlds = List(gpu.World);

    /// This frame runs no `present` hook: the render plugin acquires and presents nothing, so the frame does not wait
    /// for vsync and the window keeps its previous picture. A `shot` step on such a frame fails like one on a frame the
    /// game did not capture. For benchmarks that time simulation and draw work without the present; call it from `draw`.
    pub fn skipPresent(f: *Frame) void {
        f.skip_present = true;
    }

    /// Draws under the UI.
    pub fn world(f: *Frame, item: gpu.World) error{CapacityExceeded}!void {
        try f.below.push(item);
    }

    /// Draws over the UI and the layers; only the dev overlay (`f.top`) is over it.
    pub fn over(f: *Frame, item: gpu.World) error{CapacityExceeded}!void {
        try f.above.push(item);
    }

    /// A flat rectangle in drawable pixels, under the UI.
    pub fn solid(f: *Frame, x: f32, y: f32, w: f32, h: f32, tint: Color) error{CapacityExceeded}!void {
        try f.below.push(.{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = tint } });
    }

    /// Adds an explicit layer after the earlier ones and under the UI screens.
    pub fn layer(f: *Frame, item: gpu.Layer) error{CapacityExceeded}!void {
        try f.layers.push(item);
    }

    /// The state of a plugin, as `ctx.get`; a plugin that was not added panics. The plugin needs a `State`.
    pub fn get(f: *Frame, comptime P: type) *app_mod.StateOf(P) {
        if (app_mod.StateOf(P) == void) @compileError("engine: plugin " ++ app_mod.pluginName(P) ++ " has no State");
        return f.ctx.get(P) orelse @panic("engine: plugin not added: " ++ comptime app_mod.pluginName(P));
    }

    /// The game's World, read-only: the only World access a `draw` or `present` hook has, so drawing cannot write the
    /// simulation (`f.ctx.world(W)` panics there). `W` is the game's `World`; another type panics. (The name is not
    /// `world`, which pushes a draw command under the UI.)
    pub fn readWorld(f: *const Frame, comptime W: type) *const W {
        const ptr = f.world_ptr orelse @panic("Frame.readWorld: this frame has no World (built without a Loop)");
        if (f.world_id != gk_world.typeId(W)) @panic("Frame.readWorld: wrong World type " ++ @typeName(W));
        return @ptrCast(@alignCast(ptr));
    }

    pub const Mark = struct { lens: [5]usize, top: ?gpu.Layer };

    /// The lists' lengths and `top` now, for `rewind`.
    pub fn mark(f: *const Frame) Mark {
        return .{ .lens = .{ f.below.len, f.above.len, f.layers.len, f.screens.len, f.effects.len }, .top = f.top };
    }

    /// Drops what was pushed since `mark`.
    pub fn rewind(f: *Frame, m: Mark) void {
        f.below.len = m.lens[0];
        f.above.len = m.lens[1];
        f.layers.len = m.lens[2];
        f.screens.len = m.lens[3];
        f.effects.len = m.lens[4];
        f.top = m.top;
    }

    /// Whether `layers` holds `item` already (a world layer over the same commands): `display()` then skips `top`.
    fn pushed(f: *const Frame, item: gpu.Layer) bool {
        if (item != .world) return false;
        for (f.layers.slice()) |l| {
            if (l == .world and l.world.ptr == item.world.ptr and l.world.len == item.world.len) return true;
        }
        return false;
    }

    /// The frame as the drawer takes it, in the order the module doc describes. Valid until the next frame; the
    /// layer array lives in the Loop's storage.
    pub fn display(f: *Frame) gpu.Frame {
        const buf = f.composed;
        var n: usize = 0;
        if (f.below.len != 0) {
            buf[n] = .{ .world = f.below.slice() };
            n += 1;
        }
        for (f.layers.slice()) |item| {
            buf[n] = item;
            n += 1;
        }
        for (f.screens.slice()) |screen| {
            buf[n] = .{ .ui = screen };
            n += 1;
        }
        if (f.above.len != 0) {
            buf[n] = .{ .world = f.above.slice() };
            n += 1;
        }
        if (f.top) |top| if (!f.pushed(top)) {
            buf[n] = top;
            n += 1;
        };
        return .{ .layers = buf[0..n], .text = f.text, .clear = f.clear, .frame_effects = f.effects.slice() };
    }
};
