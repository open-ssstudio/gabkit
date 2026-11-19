const std = @import("std");
const ui = @import("gk_ui");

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
