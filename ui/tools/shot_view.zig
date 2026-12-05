const std = @import("std");
const ui = @import("gk_ui");
const Io = std.Io;

pub const usage = "[--scaler letterbox|constant_pixel_size|constant_physical_size|expand|shrink|match[:match]] [--safe L,T,R,B]";

pub fn parseScaler(value: []const u8) !ui.schema.CanvasScaler {
    var parts = std.mem.splitScalar(u8, value, ':');
    const mode = parts.first();
    if (ui.schema.eql(mode, "match") or ui.schema.eql(mode, "match_width_or_height")) {
        const match = if (parts.next()) |part| try std.fmt.parseFloat(f32, part) else 0;
        if (parts.next() != null or !(match >= 0 and match <= 1)) return error.InvalidScaler;
        return .{ .scale_with_screen_size = .{ .match = match } };
    }
    if (parts.next() != null) return error.InvalidScaler;
    if (ui.schema.eql(mode, "letterbox")) return .letterbox;
    if (ui.schema.eql(mode, "constant_pixel_size")) return .{ .constant_pixel_size = .{} };
    if (ui.schema.eql(mode, "constant_physical_size")) return .{ .constant_physical_size = .{} };
    if (ui.schema.eql(mode, "expand")) return .{ .scale_with_screen_size = .{ .screen_match_mode = .expand } };
    if (ui.schema.eql(mode, "shrink")) return .{ .scale_with_screen_size = .{ .screen_match_mode = .shrink } };
    return error.InvalidScaler;
}

pub fn parseSafe(value: []const u8) ![4]f32 {
    var parts = std.mem.splitScalar(u8, value, ',');
    var safe: [4]f32 = undefined;
    for (&safe) |*inset| {
        inset.* = try std.fmt.parseFloat(f32, parts.next() orelse return error.InvalidSafeArea);
        if (!std.math.isFinite(inset.*) or inset.* < 0) return error.InvalidSafeArea;
    }
    if (parts.next() != null) return error.InvalidSafeArea;
    return safe;
}

pub const RuntimeTexture = struct {
    node: []const u8,
    path: [:0]const u8,

    pub fn parse(value: [:0]const u8) !RuntimeTexture {
        const split = std.mem.indexOfScalar(u8, value, '=') orelse return error.InvalidRuntimeTexture;
        if (split == 0 or split + 1 == value.len) return error.InvalidRuntimeTexture;
        return .{ .node = value[0..split], .path = value[split + 1 ..] };
    }
};

/// Writes the path and the rectangle of every named, visible node as JSON for `ui-shot --rects`: the size of the shot, the
/// canvas scale, and `nodes`, an object from path (the names under the root joined by `/`, as `Tree.find` takes them) to
/// `[x, y, w, h]` in shot pixels. Layout must be current (call `Screen.frame` first). A node with no name, and everything
/// under one, is left out, and so is a hidden node with its subtree. The first of two siblings with one name wins.
pub fn writeRects(w: *Io.Writer, a: std.mem.Allocator, t: *const ui.tree.Tree, pixels: [2]f32) !void {
    try w.print("{{\"size\": [{d}, {d}], \"scale\": {d}, \"nodes\": {{", .{ pixels[0], pixels[1], t.scale });
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(a);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var keys = seen.keyIterator();
        while (keys.next()) |key| a.free(key.*);
        seen.deinit(a);
    }
    var first = true;
    try writeRectsUnder(w, a, t, 0, &path, &seen, &first);
    try w.writeAll(if (first) "}}\n" else "\n}}\n");
}

fn writeRectsUnder(w: *Io.Writer, a: std.mem.Allocator, t: *const ui.tree.Tree, parent: ui.tree.Index, path: *std.ArrayList(u8), seen: *std.StringHashMapUnmanaged(void), first: *bool) !void {
    var child = t.nodes[parent].first;
    while (child) |id| : (child = t.nodes[id].next) {
        const node = &t.nodes[id];
        if (node.p.name.len == 0 or !node.p.visible) continue;
        const keep = path.items.len;
        if (keep != 0) try path.append(a, '/');
        try path.appendSlice(a, node.p.name);
        defer path.shrinkRetainingCapacity(keep);
        if (seen.contains(path.items)) continue;
        try seen.put(a, try a.dupe(u8, path.items), {});
        const origin = ui.layout.canvasToDevice(t, .{ node.rect.x, node.rect.y });
        try w.writeAll(if (first.*) "\n  " else ",\n  ");
        first.* = false;
        try std.json.Stringify.encodeJsonString(path.items, .{}, w);
        try w.print(": [{d:.2}, {d:.2}, {d:.2}, {d:.2}]", .{ origin[0], origin[1], node.rect.w * t.scale, node.rect.h * t.scale });
        try writeRectsUnder(w, a, t, id, path, seen, first);
    }
}
