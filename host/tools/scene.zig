const std = @import("std");
const host = @import("gk_host");
const fonts = @import("gk_ui_font_assets");
const ui = host.ui;
const gpu = host.gpu;

pub const Scene = struct {
    a: std.mem.Allocator,
    io: std.Io,
    assets: []const u8,
    asset_memory: std.heap.ArenaAllocator,
    project: ui.Project,
    engine: host.text.Engine,
    screen: ui.Screen,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer,
    geometry_revision: u64,
    uncached: bool,

    pub fn init(scene: *Scene, process: std.process.Init, a: std.mem.Allocator, blob: []const u8, element: []const u8, font_root: []const u8, assets: []const u8, pixels: [2]f32, mode: ?ui.text_api.GlyphMode) !void {
        scene.a = a;
        scene.geometry_revision = 0;
        scene.uncached = false;
        scene.io = process.io;
        scene.assets = assets;
        scene.asset_memory = .init(a);
        errdefer scene.asset_memory.deinit();
        var init_args = process;
        init_args.arena = &scene.asset_memory;
        var stderr = std.Io.File.stderr().writerStreaming(scene.io, &.{});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(scene.io, blob, scene.asset_memory.allocator(), .limited(1 << 30));
        const catalog = try fonts.readCatalog(init_args, blob, mode, &stderr.interface);
        scene.project = try ui.Project.loadWithCatalog(a, bytes, catalog);
        errdefer scene.project.deinit();
        scene.engine = try fonts.load(init_args, a, scene.project, catalog, font_root, &stderr.interface);
        errdefer scene.engine.deinit();
        scene.screen = try scene.project.create(a, element, .{ .pixels = pixels, .engine = scene.engine.apiEngine() });
        errdefer scene.screen.deinit();
        scene.textures = try a.alloc(?gpu.Texture, scene.screen.runtime.textureTableLen());
        @memset(scene.textures, null);
    }

    pub fn deinit(scene: *Scene, drawer: *gpu.Drawer) void {
        for (scene.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        scene.a.free(scene.textures);
        scene.screen.deinit();
        scene.engine.deinit();
        scene.project.deinit();
        scene.asset_memory.deinit();
    }

    pub fn frame(scene: *Scene, drawer: *gpu.Drawer) !gpu.Frame {
        const screen = &scene.screen;
        // Keep glyph uploads pending until any newly visible textures have loaded.
        const display = try screen.collectPaint(true);
        if (display.changed or scene.uncached) scene.geometry_revision +%= 1;
        var patched = display.patched;
        const list = display.list;
        for (list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (try scene.ensureTexture(drawer, list, id)) patched = null;
        }
        // A soft mask's sprite loads like any other, even when no command draws it.
        for (list.mask_table) |entry| {
            if (try scene.ensureTexture(drawer, list, entry.texture orelse continue)) patched = null;
        }
        scene.layer[0] = .{ .ui = .{
            .commands = list.commands,
            .paint_table = list.paint_table,
            .mask_table = list.mask_table,
            .textures = scene.textures,
            .canvas_scale = display.canvas_scale,
            .revision = scene.geometry_revision,
            .patched = patched,
        } };
        return .{ .layers = &scene.layer, .text = .capture(scene.engine.apiEngine()) };
    }

    /// Loads texture `id` when it is not resident; true when it did, which invalidates cached geometry.
    fn ensureTexture(scene: *Scene, drawer: *gpu.Drawer, list: ui.draw.CommandList, id: ui.draw.TextureId) !bool {
        if (id >= scene.textures.len) return error.BadTextureId;
        if (scene.textures[id] != null) return false;
        if (id >= list.textures.len) return error.BadTextureId;
        const path = try std.fs.path.join(scene.a, &.{ scene.assets, list.textures[id].path });
        defer scene.a.free(path);
        scene.textures[id] = scene.load(drawer, path) catch |failure| {
            std.debug.print("Texture {s}: {s}\n", .{ path, @errorName(failure) });
            return failure;
        };
        scene.geometry_revision +%= 1;
        return true;
    }

    pub fn registerTexture(scene: *Scene, drawer: *gpu.Drawer, node_path: []const u8, path: []const u8) !void {
        const node = scene.screen.runtime.find(node_path) orelse return error.UnknownNode;
        const texture = try scene.load(drawer, path);
        errdefer drawer.releaseTexture(texture);
        const id = try scene.screen.registerTexture("runtime/shot-image", texture.width, texture.height, null);
        errdefer scene.screen.unregisterTexture(id) catch unreachable;
        const old_len = scene.textures.len;
        const new_len = scene.screen.runtime.textureTableLen();
        if (new_len > old_len) {
            scene.textures = try scene.a.realloc(scene.textures, new_len);
            @memset(scene.textures[old_len..], null);
        }
        try scene.screen.runtime.setTexture(node, id);
        if (scene.textures[id]) |old| drawer.releaseTexture(old);
        scene.textures[id] = texture;
    }

    fn load(scene: *Scene, drawer: *gpu.Drawer, path: []const u8) !gpu.Texture {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(scene.io, path, scene.a, .limited(128 * 1024 * 1024));
        defer scene.a.free(bytes);
        return drawer.loadImage(bytes, .{});
    }
};
