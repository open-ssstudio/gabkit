//! The ui plugin: owns the text engine and paints the attached GabKit UI screens into the frame, texture-first
//! (paint table and texture table). Screens attach as a stack: the first is the bottom, a later one is a popup over
//! it. Screens, their input handling and their data stay the game's. It does nothing without a host window.
const std = @import("std");
const host = @import("../../root.zig");
const gpu = host.gpu;
const Ctx = @import("app.zig").Ctx;
const hostOf = @import("app.zig").hostOf;
const Frame = @import("frame.zig").Frame;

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
};

const Slot = struct { screen: *host.ui.Screen, options: Options };

pub const State = struct {
    /// Add styles with `engine.addStyle`, and pass `engine.apiEngine()` to `Project.create`. Allocates through a
    /// counting view tagged "text".
    engine: ?host.text.Engine = null,
    counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "text" },
    /// Grows on `attach` (never per frame); `detach` keeps the capacity.
    slots: std.ArrayList(Slot) = .empty,
    gpa: std.mem.Allocator = std.heap.c_allocator,

    /// Paints `screen` over the ones already attached and lets agent control address it. The screen must outlive the
    /// attachment.
    pub fn attach(s: *State, ctx: *Ctx, screen: *host.ui.Screen, options: Options) !void {
        try s.slots.append(s.gpa, .{ .screen = screen, .options = options });
        errdefer _ = s.slots.pop();
        try s.syncAgent(ctx);
    }

    pub fn detach(s: *State, ctx: *Ctx, screen: *host.ui.Screen) void {
        s.drop(screen);
        if (hostOf(ctx)) |hc| hc.agent.removeScreen(screen);
    }

    pub fn detachAll(s: *State, ctx: *Ctx) void {
        while (s.slots.items.len != 0) s.detach(ctx, s.slots.items[s.slots.items.len - 1].screen);
    }

    fn drop(s: *State, screen: *host.ui.Screen) void {
        var kept: usize = 0;
        for (s.slots.items) |slot| {
            if (slot.screen == screen) continue;
            s.slots.items[kept] = slot;
            kept += 1;
        }
        s.slots.shrinkRetainingCapacity(kept);
    }

    /// Agent control hit-tests front to back: the top of the stack first.
    fn syncAgent(s: *State, ctx: *Ctx) !void {
        const hc = hostOf(ctx) orelse return;
        for (s.slots.items) |slot| hc.agent.removeScreen(slot.screen);
        var i = s.slots.items.len;
        while (i > 0) {
            i -= 1;
            const slot = s.slots.items[i];
            try hc.agent.addScreen(slot.options.name, slot.screen);
        }
    }
};

pub fn start(s: *State, ctx: *Ctx) !void {
    try s.slots.ensureTotalCapacity(s.gpa, reserved_screens);
    if (hostOf(ctx) == null) return;
    s.engine = try host.text.Engine.init(s.counting.allocator(), .failing, .{});
}

pub fn deinit(s: *State, ctx: *Ctx) void {
    s.detachAll(ctx);
    if (s.engine) |*engine| engine.deinit();
    s.engine = null;
    s.slots.deinit(s.gpa);
    s.slots = .empty;
}

pub fn draw(s: *State, f: *Frame) !void {
    const hc = hostOf(f.ctx) orelse return;
    if (s.slots.items.len == 0) return;
    for (s.slots.items) |slot| {
        const screen = slot.screen;
        screen.view = hc.metrics.apply(&screen.runtime);
        // Glyph uploads stay pending until every screen has painted and its textures are resident.
        const painted = try screen.collectPaint(true);
        if (slot.options.load) |load| try load(slot.options.userdata, f.ctx, painted.list, slot.options.textures);
        try f.screens.push(.{
            .commands = painted.list.commands,
            .paint_table = painted.list.paint_table,
            .mask_table = painted.list.mask_table,
            .textures = slot.options.textures,
            .canvas_scale = painted.canvas_scale,
        });
    }
    if (s.engine) |*engine| f.text = .capture(engine.apiEngine());
}

test "engine ui: screens attach without a cap, and a detach keeps the capacity so a re-attach allocates nothing" {
    var s: State = .{ .gpa = std.testing.allocator };
    defer s.slots.deinit(std.testing.allocator);
    try s.slots.ensureTotalCapacity(s.gpa, reserved_screens);
    const reserved = s.slots.capacity;
    // Only the pointers are stored; nothing here reads the screens.
    var screens: [100]*host.ui.Screen = undefined;
    for (&screens, 0..) |*screen, i| screen.* = @ptrFromInt(@alignOf(host.ui.Screen) * (i + 1));
    for (screens) |screen| try s.slots.append(s.gpa, .{ .screen = screen, .options = .{} });
    try std.testing.expectEqual(@as(usize, 100), s.slots.items.len);
    const grown = s.slots.capacity;
    try std.testing.expect(grown > reserved);
    for (screens) |screen| s.drop(screen);
    try std.testing.expectEqual(@as(usize, 0), s.slots.items.len);
    try std.testing.expectEqual(grown, s.slots.capacity);
    // From here on every allocation fails, so the second round proves the kept capacity serves it.
    s.gpa = std.testing.failing_allocator;
    for (screens) |screen| try s.slots.append(s.gpa, .{ .screen = screen, .options = .{} });
    try std.testing.expectEqual(@as(usize, 100), s.slots.items.len);
    try std.testing.expectEqual(grown, s.slots.capacity);
    s.gpa = std.testing.allocator;
}
