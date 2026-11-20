const std = @import("std");
const format = @import("set.zig");
const runtime = @import("player.zig");
const testing = std.testing;

const Fixture = extern struct {
    header: format.Header = .{ .total_size = @offsetOf(Fixture, "strings") + 5, .pages = 1, .regions = 3, .clips = 1, .frames = 3, .events = 3, .event_names = 1, .strings = 5 },
    pages: [1]format.Page = .{.{ .width = 32, .height = 32, .alpha = 0 }},
    regions: [3]format.Region = @splat(.{
        .page = 0,
        .x = 2,
        .y = 4,
        .w = 3,
        .h = 5,
        .trim_x = 1,
        .trim_y = 2,
        .source_w = 7,
        .source_h = 9,
        .pivot_x = 2,
        .pivot_y = 9,
    }),
    clips: [1]format.Clip = .{.{ .first_frame = 0, .total_ms = 10, .loop_mode = 0, .cycle_events = 3, .id = 0, .frame_count = 3 }},
    frames: [3]format.Frame = .{
        .{ .duration_ms = 2, .first_event = 0, .event_count = 1, .region = 0 },
        .{ .duration_ms = 3, .first_event = 1, .event_count = 1, .region = 1 },
        .{ .duration_ms = 5, .first_event = 2, .event_count = 1, .region = 2 },
    },
    events: [3]format.Event = .{ .{ .frame = 0, .id = 0 }, .{ .frame = 1, .id = 0 }, .{ .frame = 2, .id = 0 } },
    names: [2]format.Name = .{ .{ .offset = 0, .len = 3 }, .{ .offset = 3, .len = 2 } },
    strings: [5]u8 = "runfx".*,

    fn bytes(fixture: *const Fixture) []const u8 {
        return std.mem.asBytes(fixture)[0..fixture.header.total_size];
    }
};

test "load borrows validated tables and names" {
    const fixture: Fixture = .{};
    const set = try format.SpriteSet.load(fixture.bytes());
    try testing.expect(set.frames.ptr == &fixture.frames);
    try testing.expectEqualStrings("run", set.nameText(set.clip_names[0]));
    try testing.expectEqualStrings("fx", set.nameText(set.event_names[0]));
    for (0..fixture.bytes().len) |i| {
        try testing.expectError(error.InvalidBlob, format.SpriteSet.load(fixture.bytes()[0..i]));
    }
    var misaligned: [256]u8 align(4) = undefined;
    @memcpy(misaligned[1..][0..fixture.bytes().len], fixture.bytes());
    try testing.expectError(error.InvalidBlob, format.SpriteSet.load(misaligned[1..][0..fixture.bytes().len]));
    var incompatible = fixture;
    incompatible.header.version += 1;
    try testing.expectError(error.VersionMismatch, format.SpriteSet.load(incompatible.bytes()));
}

test "reject corrupted header, tables, bounds, counts, enumerants and strings" {
    const fixture: Fixture = .{};
    const mutations = .{
        .{ "header", "magic", "NOPE".* },
        .{ "header", "header_size", 39 },
        .{ "header", "total_size", 25 },
        .{ "header", "pages", 0 },
        .{ "header", "regions", 65537 },
        .{ "header", "clips", 0 },
        .{ "header", "frames", std.math.maxInt(u32) },
        .{ "header", "events", std.math.maxInt(u32) },
        .{ "header", "event_names", 0 },
        .{ "header", "strings", 6 },
        .{ "pages", "width", 0 },
        .{ "pages", "height", 0 },
        .{ "pages", "alpha", 2 },
        .{ "regions", "page", 1 },
        .{ "regions", "x", 65535 },
        .{ "regions", "y", 65535 },
        .{ "regions", "w", 0 },
        .{ "regions", "h", 0 },
        .{ "regions", "trim_x", 65535 },
        .{ "regions", "trim_y", 65535 },
        .{ "regions", "source_w", 3 },
        .{ "regions", "source_h", 5 },
        .{ "regions", "reserved", 1 },
        .{ "regions", "pivot_x", std.math.nan(f32) },
        .{ "regions", "pivot_y", std.math.inf(f32) },
        .{ "clips", "id", 1 },
        .{ "clips", "first_frame", std.math.maxInt(u32) },
        .{ "clips", "frame_count", 0 },
        .{ "clips", "frame_count", 4 },
        .{ "clips", "loop_mode", 3 },
        .{ "clips", "total_ms", 11 },
        .{ "clips", "cycle_events", 2 },
        .{ "frames", "duration_ms", 0 },
        .{ "frames", "region", 3 },
        .{ "frames", "first_event", std.math.maxInt(u32) },
        .{ "frames", "event_count", 4 },
        .{ "events", "frame", 1 },
        .{ "events", "id", 1 },
        .{ "names", "offset", 1 },
        .{ "names", "len", 0 },
        .{ "names", "len", std.math.maxInt(u32) },
    };
    inline for (mutations) |mutation| {
        var damaged = fixture;
        const target = &@field(damaged, mutation[0]);
        if (comptime std.mem.eql(u8, mutation[0], "header")) {
            @field(target, mutation[1]) = mutation[2];
        } else {
            @field(&target[0], mutation[1]) = mutation[2];
        }
        try testing.expectError(error.InvalidBlob, format.SpriteSet.load(std.mem.asBytes(&damaged)[0..fixture.bytes().len]));
    }
    var bad_utf8 = fixture;
    bad_utf8.strings[3] = 0xFF;
    try testing.expectError(error.InvalidBlob, format.SpriteSet.load(bad_utf8.bytes()));
}

test "quad honors source pivot, trim, and UV flip" {
    const fixture: Fixture = .{};
    const set = try format.SpriteSet.load(fixture.bytes());
    const q = set.quad(0, .{ .x = 100, .y = 200, .scale = 2 });
    try testing.expectEqual(format.SpriteSet.Rect{ .x = 2, .y = 4, .w = 3, .h = 5 }, q.src);
    try testing.expectEqual(format.SpriteSet.Rect{ .x = 98, .y = 186, .w = 6, .h = 10 }, q.dst);
    const flipped = set.quad(0, .{ .x = 100, .y = 200, .scale = 2, .flip_x = true });
    try testing.expectEqual(format.SpriteSet.Rect{ .x = 5, .y = 4, .w = -3, .h = 5 }, flipped.src);
    try testing.expectEqual(format.SpriteSet.Rect{ .x = 96, .y = 186, .w = 6, .h = 10 }, flipped.dst);
}

test "loop, once, and ping-pong crossing order and held last frame" {
    for ([_]format.Loop{ .loop, .once, .ping_pong }) |mode| {
        var fixture: Fixture = .{};
        fixture.clips[0].loop_mode = @backingInt(mode);
        if (mode == .ping_pong) fixture.clips[0].cycle_events = 4;
        const set = try format.SpriteSet.load(fixture.bytes());
        var player: runtime.Player = .{};
        try testing.expectEqual(null, player.frame(set));
        try player.play(0, .{});
        var buffer: [12]format.Event = undefined;
        var sink: runtime.EventSink = .{ .buffer = &buffer };
        player.step(set, 13, &sink);
        const expected: []const u16 = switch (mode) {
            .loop => &.{ 0, 1, 2, 0, 1 },
            .once => &.{ 0, 1, 2 },
            .ping_pong => &.{ 0, 1, 2, 1, 0 },
        };
        try testing.expectEqual(expected.len, sink.items().len);
        for (expected, sink.items()) |index, event| try testing.expectEqual(index, event.frame);
        try testing.expectEqual(expected[expected.len - 1], player.frame(set).?);
        try testing.expectEqual(mode == .once, player.finished());
    }
}

test "an out-of-range current frame returns null and leaves playback and events untouched" {
    const fixture: Fixture = .{};
    const set = try format.SpriteSet.load(fixture.bytes());
    var player: runtime.Player = .{};
    try player.play(0, .{});
    player.frame_index = set.clips[0].frame_count;
    const before = player;
    var buffer: [4]format.Event = undefined;
    var sink: runtime.EventSink = .{ .buffer = &buffer };
    try testing.expectEqual(null, player.frame(set));
    player.step(set, 10, &sink);
    try testing.expectEqualDeep(before, player);
    try testing.expectEqual(0, sink.len);
    try testing.expectEqual(0, sink.overflow);
}

test "huge dt counts overflow without visiting every wrap" {
    var fixture: Fixture = .{};
    fixture.clips[0].loop_mode = @backingInt(format.Loop.ping_pong);
    fixture.clips[0].cycle_events = 4;
    const set = try format.SpriteSet.load(fixture.bytes());
    var player: runtime.Player = .{};
    try player.play(0, .{});
    var buffer: [2]format.Event = undefined;
    var sink: runtime.EventSink = .{ .buffer = &buffer };
    player.step(set, std.math.maxInt(u32), &sink);
    try testing.expectEqualSlices(format.Event, &.{ .{ .frame = 0, .id = 0 }, .{ .frame = 1, .id = 0 } }, sink.items());
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) / 13 * 4 + 1, sink.overflow);
    try testing.expectEqual(@as(?u16, 2), player.frame(set));
}

test "zero, double and fractional speeds, restart, invalid speed" {
    const fixture: Fixture = .{};
    const set = try format.SpriteSet.load(fixture.bytes());
    var player: runtime.Player = .{};
    var buffer: [8]format.Event = undefined;
    var sink: runtime.EventSink = .{ .buffer = &buffer };
    try player.play(0, .{ .speed = 0 });
    player.step(set, 800, &sink);
    try testing.expectEqual(@as(?u16, 0), player.frame(set));
    try testing.expectEqual(1, sink.len);
    try player.play(0, .{ .speed = 2 });
    player.step(set, 1, &sink);
    try testing.expectEqual(@as(?u16, 1), player.frame(set));
    try player.play(0, .{ .restart = true, .speed = 0.5 });
    for (0..4) |_| player.step(set, 1, &sink);
    try testing.expectEqual(@as(?u16, 1), player.frame(set));
    try testing.expectEqual(4, sink.len);
    for ([_]f32{ -1, std.math.nan(f32), std.math.inf(f32), 65536 }) |speed| {
        try testing.expectError(error.InvalidSpeed, player.play(0, .{ .speed = speed }));
    }
    try testing.expectEqual(@as(u32, 1 << 15), player.speed_q16);
}
