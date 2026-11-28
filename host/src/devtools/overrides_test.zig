const std = @import("std");
const tune = @import("tune.zig");
const overrides = @import("overrides.zig");

const Settings = struct {
    density: f32 = 0.5,
    count: u64 = 0,
    enabled: bool = false,
    mode: enum { low, high } = .low,
    tint: [3]f32 = .{ 0, 0, 0 },

    pub const tune = .{
        .density = .{ .min = 0, .max = 2 },
        .count = .{ .max = 18446744073709551615 },
        .tint = .color,
    };
};

test "save and reload only non-default overrides and export their diff" {
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = "tune/overrides.json";
    var value: Settings = .{};
    var registry: tune.Registry = .{};
    try tune.register(&registry, "fog", &value);
    try registry.set("fog.count", .{ .int = std.math.maxInt(u64) });
    try registry.set("fog.mode", .{ .choice = 1 });
    try std.testing.expect(registry.apply());
    try overrides.save(&registry, dir.dir, io, path, .json);

    var buffer: [512]u8 = undefined;
    const json = try dir.dir.readFile(io, path, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, json, "fog.density") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "18446744073709551615") != null);
    var copy: Settings = .{};
    var other: tune.Registry = .{};
    try tune.register(&other, "fog", &copy);
    try overrides.loadFile(&other, dir.dir, io, path, .{});
    try std.testing.expect(other.apply());
    try std.testing.expectEqual(value, copy);

    var diff: std.Io.Writer = .fixed(&buffer);
    try overrides.write(&registry, &diff, .diff);
    try std.testing.expectEqualStrings("fog.count: 0 -> 18446744073709551615\nfog.mode: \"low\" -> \"high\"\n", diff.buffered());
}

test "diagnose unknown paths and bad values, clamp numeric inputs, reset omitted fields" {
    const Reports = struct {
        unknown: usize = 0,
        invalid: usize = 0,
        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (problem == .unknown_path and std.mem.eql(u8, path, "fog.unknown")) self.unknown += 1;
            if (problem == .invalid_value and std.mem.eql(u8, path, "fog.enabled")) self.invalid += 1;
        }
    };
    var value: Settings = .{ .count = 9, .enabled = true };
    var registry: tune.Registry = .{};
    try tune.register(&registry, "fog", &value);
    var reports: Reports = .{};
    try overrides.load(&registry,
        \\{"fog.density":99,"fog.enabled":2,"fog.tint":[0.5,2,-1],"fog.unknown":0}
    , .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(f32, 0.5), value.density);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 2), value.density);
    try std.testing.expectEqual(@as(u64, 0), value.count);
    try std.testing.expect(value.enabled);
    try std.testing.expectEqual([3]f32{ 0.5, 1, 0 }, value.tint);
    try std.testing.expectEqual(@as(usize, 1), reports.unknown);
    try std.testing.expectEqual(@as(usize, 1), reports.invalid);
    try std.testing.expectError(error.InvalidOverrides, overrides.load(&registry, "{", .{}));
    try std.testing.expect(!registry.apply());
}
