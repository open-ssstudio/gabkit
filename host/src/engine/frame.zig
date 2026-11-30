//! What a game's `draw` fills. Plugins own the storage and the submit: `render` binds the buffers and presents,
//! `ui` adds the screen's commands, `profiler` adds its overlay. `draw` takes a const World, so drawing cannot change
//! the simulation.
const host = @import("../../root.zig");
const gpu = host.gpu;
const Color = host.ui.draw.Color;
const Ctx = @import("app.zig").Ctx;
const App = @import("app.zig").App;

pub const Frame = struct {
    ctx: *Ctx,
    /// How far the frame is into the next tick, 0 to 1, for interpolating drawn positions.
    alpha: f32,
    /// Drawable size in pixels; zero until the render plugin binds it.
    size: [2]f32 = .{ 0, 0 },
    clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    below: Worlds = .{},
    above: Worlds = .{},
    ui: ?Ui = null,

    /// A fixed-capacity list of world commands in storage a plugin owns.
    pub const Worlds = struct {
        buf: []gpu.World = &.{},
        len: usize = 0,

        pub fn push(w: *Worlds, item: gpu.World) error{CapacityExceeded}!void {
            if (w.len == w.buf.len) return error.CapacityExceeded;
            w.buf[w.len] = item;
            w.len += 1;
        }

        pub fn pushAll(w: *Worlds, items: []const gpu.World) error{CapacityExceeded}!void {
            if (items.len > w.buf.len - w.len) return error.CapacityExceeded;
            @memcpy(w.buf[w.len..][0..items.len], items);
            w.len += items.len;
        }

        pub fn slice(w: *const Worlds) []const gpu.World {
            return w.buf[0..w.len];
        }
    };

    /// The painted UI screen the ui plugin hands to the drawer.
    pub const Ui = struct {
        commands: []const host.ui.draw.Command,
        mask_table: []const host.ui.draw.MaskEntry,
        canvas_scale: f32,
        text: ?gpu.Text,
    };

    /// Draws under the UI.
    pub fn world(f: *Frame, item: gpu.World) error{CapacityExceeded}!void {
        try f.below.push(item);
    }

    /// Draws over the UI and over everything else.
    pub fn over(f: *Frame, item: gpu.World) error{CapacityExceeded}!void {
        try f.above.push(item);
    }

    /// A flat rectangle in drawable pixels, under the UI.
    pub fn solid(f: *Frame, x: f32, y: f32, w: f32, h: f32, tint: Color) error{CapacityExceeded}!void {
        try f.below.push(.{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = tint } });
    }

    /// The state of a plugin, as `Ctx.get`.
    pub fn get(f: *Frame, comptime P: type) *@import("app.zig").StateOf(P) {
        return f.ctx.get(P);
    }
};
