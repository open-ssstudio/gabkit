//! What both HUD screens share: a text engine with the bench's styles, one baked screen, its textures, and the
//! frame layer that hands the screen to the host drawer.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;
const Allocator = std.mem.Allocator;

/// What a window or a script does to a screen.
pub const Input = union(enum) { press: [2]f32, primary, reset };

pub const Style = struct { name: []const u8, size: f32, weight: f32, mode: ui.text_api.GlyphMode };

pub const Panel = struct {
    a: Allocator,
    /// The text API captures this address: a panel is heap allocated and never moves.
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    textures: []?gpu.Texture,
    /// The drawer's geometry revision of this screen's layer: it advances when `collectPaint` reports changed commands.
    revision: u64 = 1,

    /// `Document` is a `screens.X` namespace of the baked bindings. `loader.load` returns one texture per path.
    pub fn create(a: Allocator, io: std.Io, bytes: []const u8, styles: []const Style, comptime Document: type, loader: anytype, pixels: [2]f32) !*Panel {
        const self = try a.create(Panel);
        errdefer a.destroy(self);
        self.a = a;
        self.engine = try host.text.Engine.init(a, io, .{});
        errdefer self.engine.deinit();
        for (styles) |style| {
            _ = try self.engine.addStyle(.{
                .name = style.name,
                .size = style.size,
                .weight = style.weight,
                .mode = style.mode,
                .fonts = host.text.bundled_fonts,
            });
        }
        self.project = try ui.Project.load(a, bytes);
        errdefer self.project.deinit();
        self.screen = try Document.create(self.project, a, .{ .pixels = pixels, .engine = self.engine.apiEngine() });
        errdefer self.screen.deinit();
        self.textures = try a.alloc(?gpu.Texture, self.project.model.textures.len);
        errdefer a.free(self.textures);
        @memset(self.textures, null);
        for (self.project.model.textures, 0..) |texture, i| {
            const loaded = try loader.load(texture.path);
            if (loaded.width != texture.width or loaded.height != texture.height) return error.HudTextureSizeChanged;
            self.textures[i] = loaded;
        }
        return self;
    }

    pub fn destroy(self: *Panel) void {
        const a = self.a;
        self.screen.deinit();
        self.engine.deinit();
        self.project.deinit();
        a.free(self.textures);
        a.destroy(self);
    }

    /// The screen's commands for this frame, with the revision and patch span the drawer's prefix cache needs. Pair it with `text()` once every screen sharing the engine is collected.
    pub fn layer(self: *Panel) !gpu.Layer {
        const frame = try self.screen.collectPaint(true);
        if (frame.changed) self.revision +%= 1;
        return .{ .ui = .{
            .commands = frame.list.commands,
            .paint_table = frame.list.paint_table,
            .mask_table = frame.list.mask_table,
            .textures = self.textures,
            .canvas_scale = frame.canvas_scale,
            // The drawer reuses and patches the geometry only when this layer comes first in the frame.
            .revision = self.revision,
            .patched = frame.patched,
        } };
    }

    pub fn text(self: *Panel) gpu.Text {
        return .capture(self.engine.apiEngine());
    }
};

pub fn setFill(node: anytype, progress: f32) !void {
    try node.set(.visible, progress > 0);
    if (progress > 0) try node.setPaintTransform(.{ .sx = @min(1, @max(0, progress)), .pivot = .{ 0, 0.5 } });
}
