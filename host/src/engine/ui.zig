//! The ui plugin: owns the text engine and paints the attached GabKit UI screens into the frame, texture-first
//! (paint table and texture table). Screens attach as a stack: the first is the bottom, a later one is a popup over
//! it. Screens, their input handling and their data stay the game's. Every frame it steps the attached screens
//! (`Options.step`); it paints nothing without a host window.
const std = @import("std");
const host = @import("../../root.zig");
const gpu = host.gpu;
const Ctx = @import("app.zig").Ctx;
const hostOf = @import("app.zig").hostOf;
const appOf = @import("app.zig").appOf;
const sdl = host.sdl;
const Frame = @import("frame.zig").Frame;
const hostlog = @import("../log.zig");
const render = @import("render.zig");

pub const name = "ui";
pub const transient = true;

/// Slots `start` reserves, so a game with up to this many attached screens never allocates for them.
const reserved_screens = 16;

/// Makes every texture the painted commands name resident in `textures`; called after each paint.
pub const Loader = *const fn (userdata: ?*anyopaque, ctx: *Ctx, list: host.ui.draw.CommandList, textures: []?gpu.Texture) anyerror!void;

pub const Options = struct {
    /// The agent path prefix (`gk-ctl` addresses `name/Node`); null addresses the root.
    name: ?[]const u8 = null,
    /// The screen's texture table, indexed by `TextureId`. The game owns and fills it, with `load` or before attaching.
    textures: []?gpu.Texture = &.{},
    load: ?Loader = null,
    userdata: ?*anyopaque = null,
    /// Whether the plugin advances the screen: `Screen.step(ctx.frame_dt)` in its `frame` hook, before the game's `frame`,
    /// so transitions, clips and text effects move with no game code, and the game's `frame` reads that step's clip events
    /// and cues. False leaves the screen to a game that calls `Screen.step` itself (by its own clock): stepping both ways
    /// plays it twice as fast, and the plugin logs a warning once when it sees the screen stepped (or its effect clock moved
    /// forward, as `setFxClock` can) outside the plugin. A clip the game poses by `seek` is
    /// paused, and a step never moves a paused clip, so it needs neither.
    step: bool = true,
};

const Slot = struct {
    screen: *host.ui.Screen,
    options: Options,
    /// The screen's materials (its `.materials`), resolved in the render plugin's drawer at the first paint that has them
    /// and again when a reload changes the presets.
    materials: ?gpu.UiMaterials = null,
    /// `Tree.identity` of the screen `materials` was resolved for.
    materials_identity: u32 = 0,
    /// The screen's text-effect clock after the plugin's last step: a later clock at the next step means the game stepped
    /// it too (or moved the clock).
    clock: ?f64 = null,
    /// Set, and warned about, the first time that happened.
    stepped_twice: bool = false,
};

pub const State = struct {
    /// How `start` builds the text engine: the fonts (`assets`, `default_fonts`, `font_root`), the atlas, the interface
    /// language and the rest of `host.text.Options`. Set it in `plugins` after `add`, before the plugins start, and
    /// keep what it points at (font assets and bytes) alive for the whole run. The default is the bundled fonts.
    text_options: host.text.Options = .{},
    /// Add styles with `engine.addStyle`, and pass `engine.apiEngine()` to `Project.create`. Allocates through a
    /// counting view tagged "text".
    engine: ?host.text.Engine = null,
    counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "text" },
    /// Grows on `attach` (never per frame); `detach` keeps the capacity. Allocates through a counting view tagged "ui".
    slots: std.ArrayList(Slot) = .empty,
    slot_counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "ui" },
    /// `low_memory` gives back the text engine's unpinned atlas pages and layout scratch (`Engine.trim`); glyphs
    /// rasterize again when next needed.
    trim_on_low_memory: bool = true,
    /// The layers `draw` reserved in `Frame.screens` for this frame, from index `first`; `paint` fills them.
    first: usize = 0,
    /// How many layers `draw` reserved from `first`.
    reserved: usize = 0,

    fn gpa(s: *State) std.mem.Allocator {
        return s.slot_counting.allocator();
    }

    /// Paints `screen` over the ones already attached and lets agent control address it. The screen must outlive the
    /// attachment.
    pub fn attach(s: *State, ctx: *Ctx, screen: *host.ui.Screen, options: Options) !void {
        screen.setReducedMotion(host.accessibility.reducedMotion());
        try s.attachTo(if (hostOf(ctx)) |hc| &hc.agent else null, screen, options);
    }

    pub fn detach(s: *State, ctx: *Ctx, screen: *host.ui.Screen) void {
        s.drop(screen);
        if (hostOf(ctx)) |hc| hc.agent.removeScreen(screen);
    }

    fn attachTo(s: *State, agent: ?*host.agent.Agent, screen: *host.ui.Screen, options: Options) !void {
        // Reserve everything that can fail before anything changes, so an out-of-memory leaves both lists as they were:
        // `syncAgent` removes this plugin's screens from the agent and re-adds them all, so the agent needs room for
        // the screens it does not hold yet.
        try s.slots.ensureUnusedCapacity(s.gpa(), 1);
        if (agent) |a| {
            var unregistered: usize = 1;
            for (s.slots.items) |slot| {
                if (!a.hasScreen(slot.screen)) unregistered += 1;
            }
            try a.reserveScreens(unregistered);
        }
        s.slots.appendAssumeCapacity(.{ .screen = screen, .options = options });
        if (agent) |a| s.syncAgent(a);
    }

    pub fn detachAll(s: *State, ctx: *Ctx) void {
        while (s.slots.items.len != 0) s.detach(ctx, s.slots.items[s.slots.items.len - 1].screen);
    }

    fn drop(s: *State, screen: *host.ui.Screen) void {
        var kept: usize = 0;
        for (s.slots.items) |*slot| {
            if (slot.screen == screen) {
                if (slot.materials) |*m| m.deinit(s.gpa());
                continue;
            }
            s.slots.items[kept] = slot.*;
            kept += 1;
        }
        s.slots.shrinkRetainingCapacity(kept);
    }

    /// Agent control hit-tests front to back: the top of the stack first.
    fn syncAgent(s: *State, agent: *host.agent.Agent) void {
        for (s.slots.items) |slot| agent.removeScreen(slot.screen);
        var i = s.slots.items.len;
        while (i > 0) {
            i -= 1;
            const slot = s.slots.items[i];
            agent.addScreenAssumeCapacity(slot.options.name, slot.screen);
        }
    }
};

pub fn start(s: *State, ctx: *Ctx) !void {
    if (hostOf(ctx) != null) s.engine = try host.text.Engine.init(s.counting.allocator(), .failing, s.text_options);
    try s.slots.ensureTotalCapacity(s.gpa(), reserved_screens);
}

/// Steps every attached screen that steps (`Options.step`) by the frame time, before the game's `frame`. Not while a logged
/// frame replays (rewind history): the screens are presentation, not the World, and the replay is the past. Allocation-free.
pub fn frame(s: *State, ctx: *Ctx) !void {
    if (appOf(ctx).past) return;
    for (s.slots.items) |*slot| {
        if (!slot.options.step) continue;
        const runtime = &slot.screen.runtime;
        if (slot.clock) |clock| if (runtime.fx_clock > clock and !slot.stepped_twice) {
            slot.stepped_twice = true;
            const label = slot.options.name orelse "(unnamed)";
            hostlog.line(.warn, "engine: ui screen '%.*s' was stepped (or its effect clock moved forward) outside the ui plugin, which steps it too, so it moves too fast; attach it with .step = false or drop the game's Screen.step", .{ @as(c_int, @intCast(label.len)), label.ptr });
        };
        _ = slot.screen.step(ctx.frame_dt);
        slot.clock = runtime.fx_clock;
    }
}

pub fn event(s: *State, ctx: *Ctx, ev: host.app.Event) void {
    if (ev != .low_memory or !s.trim_on_low_memory or appOf(ctx).past) return;
    const engine = &(s.engine orelse return);
    const freed = engine.trim();
    if (freed != 0) hostlog.line(.info, "engine: low memory: the text engine released %d KiB", .{@as(c_int, @intCast(freed / 1024))});
}

pub fn deinit(s: *State, ctx: *Ctx) void {
    s.detachAll(ctx);
    if (s.engine) |*engine| engine.deinit();
    s.engine = null;
    s.slots.deinit(s.gpa());
    s.slots = .empty;
}

/// Reserves the screens' place in `f.screens`, so a screen the game's `draw` pushes lands over them as before. The
/// painting waits for `paint`, which the Loop runs after the game's `draw` unless it called `skipPresent`.
pub fn draw(s: *State, f: *Frame) !void {
    s.reserved = 0;
    if (hostOf(f.ctx) == null) return;
    const first = f.screens.len;
    for (s.slots.items) |_| try f.screens.push(.{ .commands = &.{} });
    s.first = first;
    s.reserved = s.slots.items.len;
}

/// Paints the reserved screens into the frame. The Loop calls it after the game's `draw`, only on a frame that presents,
/// so a skipped frame lays out and paints nothing. A failure leaves the layers empty.
pub fn paint(s: *State, f: *Frame) !void {
    const hc = hostOf(f.ctx) orelse return;
    const count = @min(s.reserved, s.slots.items.len);
    s.reserved = 0;
    const layers = f.screens.buf[s.first..][0..count];
    errdefer for (layers) |*layer| {
        layer.* = .{ .commands = &.{} };
    };
    for (s.slots.items[0..count], layers) |*slot, *layer| {
        const screen = slot.screen;
        screen.setReducedMotion(host.accessibility.reducedMotion());
        screen.view = hc.metrics.apply(&screen.runtime);
        // Glyph uploads stay pending until the Loop captures them, after every screen and the game's `draw`.
        const painted = try screen.collectPaint(true);
        if (slot.options.load) |load| try load(slot.options.userdata, f.ctx, painted.list, slot.options.textures);
        const materials = if (painted.list.material_table.len == 0) &.{} else try materialsOf(s, f.ctx, slot, painted.list);
        layer.* = layerOf(slot.options, painted.list, painted.canvas_scale, materials);
    }
}

/// The draw materials of a paint: resolves the screen's presets in the render plugin's drawer when they are new (the first
/// paint with materials, or a reload), then fills this frame's.
fn materialsOf(s: *State, ctx: *Ctx, slot: *Slot, list: host.ui.draw.CommandList) ![]const gpu.Material {
    const presets = slot.screen.runtime.model.materials;
    // A hot reload swaps the screen's tree (a new identity), which may reuse the old model's address.
    const identity = slot.screen.runtime.identity;
    if (slot.materials) |*m| if (slot.materials_identity != identity) {
        m.deinit(s.gpa());
        slot.materials = null;
    };
    if (slot.materials == null) {
        // Headless (no render plugin or drawer): nothing draws, so the layer needs no materials.
        const r = ctx.get(render) orelse return &.{};
        const drawer = &(r.drawer orelse return &.{});
        slot.materials = try gpu.UiMaterials.init(s.gpa(), &drawer.materials, presets);
        slot.materials_identity = identity;
    }
    return slot.materials.?.fill(s.gpa(), list, slot.options.textures, @floatCast(slot.screen.runtime.fx_clock));
}

fn layerOf(options: Options, list: host.ui.draw.CommandList, canvas_scale: f32, materials: []const gpu.Material) gpu.UiLayer {
    return .{
        .commands = list.commands,
        .paint_table = list.paint_table,
        .mask_table = list.mask_table,
        .materials = materials,
        .textures = options.textures,
        .canvas_scale = canvas_scale,
    };
}

test "engine ui: the layer carries the screen's tables, the material table included" {
    const materials = [_]gpu.Material{.grayscale(1)};
    var textures: [1]?gpu.Texture = .{null};
    const list: host.ui.draw.CommandList = .{ .textures = &.{}, .commands = &.{} };
    const layer = layerOf(.{ .textures = &textures }, list, 2, &materials);
    try std.testing.expectEqual(@as(usize, 1), layer.materials.len);
    try std.testing.expectEqual(@as(usize, 1), layer.textures.len);
    try std.testing.expectEqual(@as(f32, 2), layer.canvas_scale);
    try std.testing.expectEqual(@as(usize, 0), layerOf(.{}, list, 1, &.{}).materials.len);
}

test "engine ui: screens attach without a cap, and a detach keeps the capacity so a re-attach allocates nothing" {
    var s: State = .{ .slot_counting = .{ .backing = std.testing.allocator, .tag = "ui" } };
    defer s.slots.deinit(s.gpa());
    try s.slots.ensureTotalCapacity(s.gpa(), reserved_screens);
    const reserved = s.slots.capacity;
    // Only the pointers are stored; nothing here reads the screens.
    var screens: [100]*host.ui.Screen = undefined;
    for (&screens, 0..) |*screen, i| screen.* = @ptrFromInt(@alignOf(host.ui.Screen) * (i + 1));
    for (screens) |screen| try s.attachTo(null, screen, .{});
    try std.testing.expectEqual(@as(usize, 100), s.slots.items.len);
    const grown = s.slots.capacity;
    try std.testing.expect(grown > reserved);
    for (screens) |screen| s.drop(screen);
    try std.testing.expectEqual(@as(usize, 0), s.slots.items.len);
    try std.testing.expectEqual(grown, s.slots.capacity);
    // From here on every allocation fails, so the second round proves the kept capacity serves it.
    s.slot_counting.backing = std.testing.failing_allocator;
    for (screens) |screen| try s.attachTo(null, screen, .{});
    try std.testing.expectEqual(@as(usize, 100), s.slots.items.len);
    try std.testing.expectEqual(grown, s.slots.capacity);
    s.slot_counting.backing = std.testing.allocator;
}

test "engine ui: an attach that cannot grow the agent's list changes neither list" {
    const agent = try std.testing.allocator.create(host.agent.Agent);
    defer std.testing.allocator.destroy(agent);
    agent.* = .{ .gpa = std.testing.allocator };
    defer agent.screens.deinit(std.testing.allocator);
    var s: State = .{ .slot_counting = .{ .backing = std.testing.allocator, .tag = "ui" } };
    defer s.slots.deinit(s.gpa());
    // Fill the agent exactly: a plugin screen is registered and the list is at capacity.
    try agent.reserveScreens(2);
    const first: *host.ui.Screen = @ptrFromInt(@alignOf(host.ui.Screen));
    const second: *host.ui.Screen = @ptrFromInt(@alignOf(host.ui.Screen) * 2);
    const third: *host.ui.Screen = @ptrFromInt(@alignOf(host.ui.Screen) * 3);
    try s.attachTo(agent, first, .{ .name = "first" });
    try s.attachTo(agent, second, .{ .name = "second" });
    // Agent entries are front to back: the top of the stack first.
    try std.testing.expectEqual(second, agent.screens.items[0].screen);
    try std.testing.expectEqual(first, agent.screens.items[1].screen);
    try s.slots.ensureTotalCapacity(s.gpa(), 8);
    agent.screens.shrinkAndFree(agent.gpa, agent.screens.items.len);
    // `std.testing.failing_allocator` cannot remap a live block, so wrap the testing allocator, failing every grow.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    agent.gpa = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, s.attachTo(agent, third, .{ .name = "third" }));
    try std.testing.expectEqual(@as(usize, 2), s.slots.items.len);
    try std.testing.expectEqual(@as(usize, 2), agent.screens.items.len);
    try std.testing.expectEqual(second, agent.screens.items[0].screen);
    try std.testing.expectEqual(first, agent.screens.items[1].screen);
    // The slots list failing first is just as clean.
    s.slot_counting.backing = failing.allocator();
    s.slots.shrinkAndFree(std.testing.allocator, s.slots.items.len);
    agent.gpa = std.testing.allocator;
    try std.testing.expectError(error.OutOfMemory, s.attachTo(agent, third, .{ .name = "third" }));
    try std.testing.expectEqual(@as(usize, 2), s.slots.items.len);
    try std.testing.expectEqual(@as(usize, 2), agent.screens.items.len);
    s.slot_counting.backing = std.testing.allocator;
    try s.attachTo(agent, third, .{ .name = "third" });
    try std.testing.expectEqual(third, agent.screens.items[0].screen);
}
