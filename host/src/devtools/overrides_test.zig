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
        .tint = .{ .color = true, .min = 0, .max = 1 },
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
    var cache: overrides.Cache = .{};
    var buffer: [512]u8 = undefined;
    if (try cache.saveFile(&registry, dir.dir, io, path, &buffer)) |stat|
        try std.testing.expectEqual(stat.inode, (try dir.dir.statFile(io, path, .{})).inode);
    try std.testing.expect(registry.find("fog.count").?.from_file);
    try std.testing.expect(registry.find("fog.mode").?.from_file);
    try std.testing.expect(!registry.find("fog.density").?.from_file);
    try std.testing.expectEqualStrings("18446744073709551615", cache.values.get("fog.count").?.number_string);
    try std.testing.expectEqualStrings("high", cache.values.get("fog.mode").?.string);
    const json = try dir.dir.readFile(io, path, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, json, "fog.density") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "18446744073709551615") != null);
    var copy: Settings = .{};
    var other: tune.Registry = .{};
    try tune.register(&other, "fog", &copy);
    try cache.loadFile(&other, dir.dir, io, path, &buffer, .{});
    try std.testing.expect(other.apply());
    try std.testing.expectEqual(value, copy);

    var diff: std.Io.Writer = .fixed(&buffer);
    try overrides.write(&registry, &diff, .{ .format = .diff });
    try std.testing.expectEqualStrings("fog.count: 0 -> 18446744073709551615\nfog.mode: \"low\" -> \"high\"\n", diff.buffered());
}

test "diagnose JSON writes and reset only omitted rows owned by the previous file" {
    const Reports = struct {
        unknown: usize = 0,
        invalid: usize = 0,
        clamped: usize = 0,
        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (problem == .clamped_value) self.clamped += 1;
            if (problem == .unknown_path and std.mem.eql(u8, path, "fog.unknown")) self.unknown += 1;
            if (problem == .invalid_value and std.mem.eql(u8, path, "fog.enabled")) self.invalid += 1;
        }
    };
    var value: Settings = .{ .count = 9, .enabled = true };
    var registry: tune.Registry = .{};
    try tune.register(&registry, "fog", &value);
    var reports: Reports = .{};
    var cache: overrides.Cache = .{};
    try cache.load(&registry,
        \\{"fog.density":99,"fog.enabled":2,"fog.tint":[0.5,2,-1],"fog.unknown":0}
    , .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(f32, 0.5), value.density);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 2), value.density);
    try std.testing.expectEqual(@as(u64, 9), value.count);
    try std.testing.expect(value.enabled);
    try std.testing.expectEqual([3]f32{ 0.5, 1, 0 }, value.tint);
    try std.testing.expectEqual(@as(usize, 0), reports.unknown);
    cache.reportUnknown(&registry, .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(usize, 1), reports.unknown);
    cache.reportUnknown(&registry, .{ .ctx = &reports, .report = Reports.notify });
    try std.testing.expectEqual(@as(usize, 1), reports.unknown);
    try std.testing.expectEqual(@as(usize, 1), reports.invalid);
    try std.testing.expectError(error.InvalidOverrides, cache.load(&registry, "{", .{}));
    try std.testing.expect(!registry.apply());
    try std.testing.expectEqual(@as(usize, 2), reports.clamped);
    value.count = 1000;
    value.density = 1.25;
    try cache.load(&registry, "{}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 0.5), value.density);
    try std.testing.expectEqual(@as(u64, 1000), value.count);
    value.density = 1.25;
    try cache.load(&registry, "{\"fog.count\":100000}", .{});
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(f32, 1.25), value.density);
    try std.testing.expectEqual(@as(u64, 100000), value.count);
}

test "unknown overrides are reported once per load content and retained for late registration" {
    const Reports = struct {
        unknown: usize = 0,
        fn notify(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            if (problem != .unknown_path or !std.mem.eql(u8, path, "late.count")) return;
            const reports: *@This() = @ptrCast(@alignCast(ctx.?));
            reports.unknown += 1;
        }
    };
    var cache: overrides.Cache = .{};
    var registry: tune.Registry = .{};
    var reports: Reports = .{};
    const diagnostics: overrides.Diagnostics = .{ .ctx = &reports, .report = Reports.notify };
    for ([_][]const u8{ "{\"late.count\":7}", "{\"late.count\":7}", "{\"late.count\":8}" }, [_]usize{ 1, 1, 2 }) |source, count| {
        try cache.load(&registry, source, diagnostics);
        cache.reportUnknown(&registry, diagnostics);
        try std.testing.expectEqual(count, reports.unknown);
    }
    var late: struct { count: u32 = 0 } = .{};
    try registry.addTunables("late", &late);
    cache.stageNewRows(registry.storage[0..registry.count], diagnostics);
    try std.testing.expect(registry.apply());
    try std.testing.expectEqual(@as(u32, 8), late.count);
}

test "JSON saves shortest field-width floats and skips non-finite changes" {
    var values: struct {
        scalar: f32 = 0,
        vector: [2]f32 = .{ 0, 0 },
        unchanged_nan: f32 = @bitCast(@as(u32, 0x7fc00001)),
        bad: f64 = 0,
        large: f64 = 0,
    } = .{ .scalar = 0.6, .vector = .{ 0.6, 0.7 }, .bad = std.math.inf(f64), .large = 1e200 };
    var registry: tune.Registry = .{};
    try registry.addTunables("game", &values);
    try std.testing.expect(!registry.find("game.unchanged_nan").?.changed());
    values.unchanged_nan = @bitCast(@as(u32, 0x7fc00002));
    try std.testing.expect(registry.find("game.unchanged_nan").?.changed());
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const Reports = struct {
        nan: bool = false,
        inf: bool = false,

        fn report(ctx: ?*anyopaque, path: []const u8, problem: overrides.Problem) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (problem != .non_finite) return;
            if (std.mem.eql(u8, path, "game.unchanged_nan")) self.nan = true;
            if (std.mem.eql(u8, path, "game.bad")) self.inf = true;
        }
    };
    var reports: Reports = .{};
    try overrides.write(&registry, &out, .{ .format = .json, .diagnostics = .{ .ctx = &reports, .report = Reports.report } });
    try std.testing.expect(reports.nan and reports.inf);
    try std.testing.expectEqualStrings("{\n  \"game.scalar\": 0.6,\n  \"game.vector\": [0.6,0.7],\n  \"game.large\": 1e200\n}\n", out.buffered());
}
