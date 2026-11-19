const std = @import("std");
const host = @import("gk_host");
const bmfont = @import("gk_ui_bmfont");
const ui = host.ui;
const gpu = host.gpu;

pub const Scene = struct {
    a: std.mem.Allocator,
    io: std.Io,
    assets: []const u8,
    document: ui.uib.Loaded,
    font_dir: std.Io.Dir,
    font: bmfont.BMFont,
    tree: ui.tree.Tree,
    cache: ui.emit.Cache,
    textures: []?gpu.Texture,

    pub fn init(scene: *Scene, a: std.mem.Allocator, io: std.Io, blob: []const u8, element: []const u8, font_project: []const u8, assets: []const u8) !void {
        scene.a = a;
        scene.io = io;
        scene.assets = assets;
        const cwd = std.Io.Dir.cwd();
        scene.document = try ui.uib.load(a, io, cwd, blob);
        errdefer scene.document.deinit();
        scene.font_dir = try cwd.openDir(io, font_project, .{});
        errdefer scene.font_dir.close(io);
        scene.font = bmfont.BMFont.init(a, io, scene.font_dir);
        errdefer scene.font.deinit();
        scene.tree = try ui.tree.Tree.init(a, scene.document.model, element, scene.font.engine());
        errdefer scene.tree.deinit();
        scene.cache = ui.emit.Cache.init(a);
        scene.textures = try a.alloc(?gpu.Texture, scene.document.model.textures.len);
        @memset(scene.textures, null);
    }

    pub fn deinit(scene: *Scene, drawer: *gpu.Drawer) void {
        for (scene.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        scene.a.free(scene.textures);
        scene.cache.deinit();
        scene.tree.deinit();
        scene.font.deinit();
        scene.font_dir.close(scene.io);
        scene.document.deinit();
    }

    pub fn frame(scene: *Scene, drawer: *gpu.Drawer, view: ui.tree.Tree.View) !gpu.Frame {
        _ = ui.layout.ensure(&scene.tree, view) catch |failure| {
            if (scene.font.failedFile()) |path| std.debug.print("FontCache: {s}\n", .{path});
            return failure;
        };
        const list = (try scene.cache.get(&scene.tree)).list;
        for (list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (id >= scene.textures.len) return error.BadTextureId;
            if (scene.textures[id] != null) continue;
            const path = try std.fs.path.join(scene.a, &.{ scene.assets, list.textures[id].path });
            defer scene.a.free(path);
            scene.textures[id] = scene.load(drawer, path) catch |failure| {
                std.debug.print("Texture {s}: {s}\n", .{ path, @errorName(failure) });
                return failure;
            };
        }
        const engine = scene.font.engine();
        return .{
            .ui_commands = list.commands,
            .ui_textures = scene.textures,
            .text = .{ .engine = engine, .uploads = engine.takeUploads(), .canvas_scale = scene.tree.scale },
        };
    }

    fn load(scene: *Scene, drawer: *gpu.Drawer, path: []const u8) !gpu.Texture {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(scene.io, path, scene.a, .limited(128 * 1024 * 1024));
        defer scene.a.free(bytes);
        return drawer.loadPng(bytes);
    }
};

pub const drawer_options: gpu.Options = .{
    .bitmap = .{ .width = 2048, .height = 2048, .layers = 32 },
    .upload_bytes = 48 * 1024 * 1024,
};
