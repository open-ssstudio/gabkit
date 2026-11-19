const std = @import("std");
const ui = @import("gk_ui");
const Allocator = std.mem.Allocator;

pub fn readMap(init: std.process.Init, path: []const u8, err: *std.Io.Writer) !ui.fonts.Map {
    const a = init.arena.allocator();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(16 << 20));
    var diag: std.zon.parse.Diagnostics = undefined;
    return ui.fonts.Map.parse(.{
        .gpa = init.gpa,
        .arena = a,
        .source = try a.dupeSentinel(u8, bytes, 0),
        .diagnostics = &diag,
    }) catch |e| {
        if (e == error.ParseZon) try err.print("{f}\n", .{diag.fmt(path)}) else try err.print("{s}: {s}\n", .{ path, @errorName(e) });
        return e;
    };
}

pub fn collect(a: Allocator, model: ui.uib.Model, map: ui.fonts.Map, diagnostic: *std.Io.Writer) !ui.fonts.Catalog {
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (model.nodes) |node| {
        if (node.local.text) |t| try names.put(a, t.style, {});
        try collectPatches(a, &names, node.local.overrides);
    }
    for (model.documents) |doc| for (doc.states) |group| for (group.states) |state| {
        try collectPatches(a, &names, state.set);
    };

    var missing = false;
    var styles: std.ArrayList(ui.fonts.Style) = .empty;
    for (names.keys()) |name| {
        const style = map.resolve(a, name) catch |e| switch (e) {
            error.UnknownFontFamily, error.MissingFontSize => {
                try diagnostic.print("font style \"{s}\" ({s}): {s}\n", .{ name, ui.fonts.familyName(name), @errorName(e) });
                missing = true;
                continue;
            },
            else => return e,
        };
        try styles.append(a, style);
    }
    if (missing) return error.UnresolvedFontStyles;
    return .{ .styles = styles.items };
}

fn collectPatches(a: Allocator, names: *std.StringArrayHashMapUnmanaged(void), patches: []const ui.schema.Patch) !void {
    for (patches) |patch| if (patch.prop == .style) {
        try names.put(a, patch.value.string, {});
    };
}
