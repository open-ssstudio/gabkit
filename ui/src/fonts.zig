//! Font family resolution for the baker and a byte-only engine constructor for hosts.
const std = @import("std");
const schema = @import("schema.zig");
const text = @import("gk_ui_text_api");
const Allocator = std.mem.Allocator;

pub const Family = struct {
    name: []const u8,
    file: []const u8,
    weight: ?f32 = null,
    static_face: bool = false,
    mode: text.GlyphMode = .sdf,
    fallbacks: []const []const u8 = &.{},
    size: ?f32 = null,
};

pub const Map = struct {
    version: u32 = 1,
    families: []const Family,
    fallbacks: []const []const u8 = &.{},

    pub fn parse(options: std.zon.parse.Options) !Map {
        const map = try std.zon.parse.fromSlice(Map, options);
        const gpa = options.gpa;
        if (map.version != 1) return error.FontMapVersion;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(gpa);
        for (map.families) |f| {
            if (f.name.len == 0 or !schema.assetPath(f.file) or !positive(f.weight) or !positive(f.size)) return error.InvalidFontFamily;
            if ((try names.getOrPut(gpa, f.name)).found_existing) return error.DuplicateFontFamily;
            for (f.fallbacks) |path| if (!schema.assetPath(path)) return error.InvalidFontFamily;
        }
        for (map.fallbacks) |path| if (!schema.assetPath(path)) return error.InvalidFontFamily;
        return map;
    }

    pub fn find(map: Map, family: []const u8) ?Family {
        for (map.families) |f| if (std.mem.eql(u8, f.name, family)) return f;
        return null;
    }

    pub fn resolve(map: Map, a: Allocator, name: []const u8) !Style {
        const gum = text.gum_style.parse(name) catch return error.UnknownFontFamily;
        const family = map.find(styleFamily(name, gum)) orelse return error.UnknownFontFamily;
        const size = family.size orelse if (gum) |style| style.size else return error.MissingFontSize;
        var files: std.ArrayList([]const u8) = .empty;
        errdefer files.deinit(a);
        try files.append(a, family.file);
        for (family.fallbacks) |file| try appendUnique(a, &files, file);
        for (map.fallbacks) |file| try appendUnique(a, &files, file);
        return .{
            .name = name,
            .files = try files.toOwnedSlice(a),
            .size = size,
            .weight = family.weight orelse if (gum) |style| style.weight else 400,
            .static_face = family.static_face,
            .mode = if (gum != null and gum.?.bitmap) .bitmap else family.mode,
            .italic = gum != null and gum.?.italic,
        };
    }
};

fn positive(value: ?f32) bool {
    const v = value orelse return true;
    return std.math.isFinite(v) and v > 0;
}

fn appendUnique(a: Allocator, files: *std.ArrayList([]const u8), file: []const u8) !void {
    for (files.items) |existing| if (std.mem.eql(u8, file, existing)) return;
    try files.append(a, file);
}

fn styleFamily(name: []const u8, gum: ?text.gum_style.Style) []const u8 {
    if (gum) |style| return style.family;
    if (std.mem.startsWith(u8, name, "gum-fnt:")) return name[8..];
    return name;
}

pub fn familyName(style: []const u8) []const u8 {
    return styleFamily(style, text.gum_style.parse(style) catch null);
}

pub const Style = struct {
    name: []const u8,
    files: []const []const u8,
    size: f32,
    weight: f32 = 400,
    static_face: bool = false,
    mode: text.GlyphMode = .sdf,
    italic: bool = false,
};

pub const Catalog = struct {
    version: u32 = 2,
    binding_hash: u64,
    styles: []const Style,

    pub fn parse(options: std.zon.parse.Options) !Catalog {
        const Wire = struct {
            version: ?u32 = null,
            binding_hash: ?u64 = null,
            styles: []const Style,
        };
        const catalog = try std.zon.parse.fromSlice(Wire, options);
        const version = catalog.version orelse if (catalog.binding_hash == null) @as(u32, 1) else 2;
        if (version != 2) return error.FontCatalogVersion;
        return .{
            .version = version,
            .binding_hash = catalog.binding_hash orelse return error.MissingBindingHash,
            .styles = catalog.styles,
        };
    }

    pub fn validate(catalog: Catalog, a: Allocator, project: @import("host.zig").Project) !void {
        if (catalog.binding_hash != project.content_hash) return error.StaleFontCatalog;
        for (project.model.rich_catalog.styles) |id| {
            if (id >= catalog.styles.len) return error.UnresolvedFontStyles;
        }
        var names = try collectStyleNames(a, project.model);
        defer names.deinit(a);
        for (catalog.styles) |style| _ = names.swapRemove(style.name);
        if (names.count() != 0) return error.UnresolvedFontStyles;
    }

    /// FontAsset paths and bytes must outlive the returned engine. The engine copies the styles.
    pub fn createEngine(catalog: Catalog, comptime shaped: type, a: Allocator, project: @import("host.zig").Project, assets: []const shaped.FontAsset, options: shaped.Options) !shaped.Engine {
        try catalog.validate(a, project);
        var config = options;
        config.assets = assets;
        config.font_root = "";
        config.fallback = .none;
        config.default_fonts = &.{};
        var engine = try shaped.Engine.init(a, .failing, config);
        errdefer engine.deinit();
        var files: std.ArrayList(shaped.FontFile) = .empty;
        defer files.deinit(a);
        for (catalog.styles) |style| {
            files.clearRetainingCapacity();
            for (style.files) |path| {
                for (assets) |asset| {
                    if (std.mem.eql(u8, asset.path, path)) break;
                } else return error.MissingFontAsset;
                try files.append(a, .{ .path = path });
            }
            _ = try engine.addStyle(.{
                .name = style.name,
                .fonts = files.items,
                .size = style.size,
                // U3 synthesizes bold for static faces whose font flags report regular.
                .weight = if (style.static_face) 400 else style.weight,
                .mode = style.mode,
                .italic = style.italic,
            });
        }
        return engine;
    }
};

pub fn collectStyleNames(a: Allocator, model: @import("uib.zig").Model) Allocator.Error!std.StringArrayHashMapUnmanaged(void) {
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    errdefer names.deinit(a);
    for (model.nodes) |node| {
        if (node.local.text) |t| try names.put(a, t.style, {});
        try collectPatches(a, &names, node.local.overrides);
    }
    for (model.documents) |doc| for (doc.states) |group| for (group.states) |state| {
        try collectPatches(a, &names, state.set);
    };
    return names;
}

fn collectPatches(a: Allocator, names: *std.StringArrayHashMapUnmanaged(void), patches: []const schema.Patch) Allocator.Error!void {
    for (patches) |patch| if (patch.prop == .style) {
        try names.put(a, patch.value.string, {});
    };
}

test "font catalog v1 reports its version before checking the binding hash" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    for ([_][:0]const u8{ ".{ .version = 1, .styles = .{} }", ".{ .styles = .{} }" }) |source| {
        try std.testing.expectError(error.FontCatalogVersion, Catalog.parse(.{
            .gpa = a,
            .arena = arena.allocator(),
            .source = source,
            .diagnostics = &diag,
        }));
    }
    try std.testing.expectError(error.MissingBindingHash, Catalog.parse(.{
        .gpa = a,
        .arena = arena.allocator(),
        .source = ".{ .version = 2, .styles = .{} }",
        .diagnostics = &diag,
    }));
}
