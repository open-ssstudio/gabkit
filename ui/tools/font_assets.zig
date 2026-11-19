const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");

pub fn readCatalog(init: std.process.Init, uib_path: []const u8, mode: ?ui.text_api.GlyphMode, err: *std.Io.Writer) !ui.fonts.Catalog {
    const a = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, "{s}.fonts.zon", .{uib_path});
    const bytes = try cwd.readFileAlloc(init.io, path, a, .limited(16 << 20));
    var diag: std.zon.parse.Diagnostics = undefined;
    var catalog = ui.fonts.Catalog.parse(.{
        .gpa = init.gpa,
        .arena = a,
        .source = try a.dupeSentinel(u8, bytes, 0),
        .diagnostics = &diag,
    }) catch |e| {
        if (e == error.ParseZon) try err.print("{f}\n", .{diag.fmt(path)});
        return e;
    };
    if (mode) |value| {
        const styles = try a.dupe(ui.fonts.Style, catalog.styles);
        for (styles) |*style| style.mode = value;
        catalog.styles = styles;
    }
    return catalog;
}

pub fn load(init: std.process.Init, engine_allocator: std.mem.Allocator, project: ui.Project, catalog: ui.fonts.Catalog, root: []const u8, err: *std.Io.Writer) !shaped.Engine {
    const a = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var font_dir = try cwd.openDir(init.io, root, .{});
    defer font_dir.close(init.io);
    var files: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (catalog.styles) |style| for (style.files) |file| {
        if (!ui.schema.assetPath(file)) return error.InvalidFontPath;
        const entry = try files.getOrPut(a, file);
        if (!entry.found_existing) entry.value_ptr.* = font_dir.readFileAlloc(init.io, file, a, .limited(128 << 20)) catch |e| {
            try err.print("{s}/{s}: {s}\n", .{ root, file, @errorName(e) });
            return e;
        };
    };
    const assets = try a.alloc(shaped.FontAsset, files.count());
    for (assets, files.keys(), files.values()) |*asset, file, data| asset.* = .{ .path = file, .bytes = data };
    return catalog.createEngine(shaped, engine_allocator, project, assets, .{});
}
