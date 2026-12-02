//! `engine.analytics` with a game that logs an event every frame: the plugin pumps once a frame, the steady frame
//! allocates nothing, and the `background` event flushes.
const std = @import("std");
const testing = std.testing;
const host = @import("../root.zig");
const engine = host.engine;
const Loop = @import("../src/engine/loop.zig").Loop;
const analytics = host.analytics;

const Events = analytics.Catalog(.{
    .frame_tick = struct { n: u32, label: []const u8 },
});

const Logger = struct {
    pub const config: engine.Config = .{ .title = "analytics", .hz = 30 };
    pub const World = struct { frames: u32 = 0 };

    var an: analytics.Analytics(Events) = undefined;
    var recorder: analytics.Recorder(1 << 14) = .{};
    var batches_seen: u32 = 0;

    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.analytics);
    }

    pub fn start(_: *World, _: *engine.Ctx) !void {
        recorder = .{};
        an.init(.{ .platform_sink = false, .sinks = &.{recorder.sink()} });
    }

    pub fn tick(_: *World, _: *engine.Ctx) !void {}

    pub fn frame(world: *World, _: *engine.Ctx) !void {
        world.frames += 1;
        an.log(.frame_tick, .{ .n = world.frames, .label = "steady" });
        // The plugin pumped the previous frame's event: one batch per frame, the recorder reused.
        batches_seen = recorder.batches;
        recorder.len = 0;
    }

    pub fn quit(_: *World, _: *engine.Ctx) void {
        an.deinit();
    }
};

test "engine.analytics pumps every frame, flushes on background and the steady frame does not allocate" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const loop = try testing.allocator.create(Loop(Logger));
    defer testing.allocator.destroy(loop);
    try loop.setup(counting.allocator(), null, &.{}, .{ .hz = 30 });
    defer loop.teardown();
    for (0..8) |_| try loop.frameOnce(.{ 100, 100 }, 0, 0);
    const before = counting.allocations;
    for (0..500) |_| try loop.frameOnce(.{ 100, 100 }, 0, 0);
    try testing.expectEqual(before, counting.allocations);
    // The plugin's frame hook runs before the game's: 507 pumps of one event each so far.
    try testing.expectEqual(@as(u32, 507), Logger.batches_seen);
    try testing.expectEqual(@as(u64, 508), Logger.an.stats().logged);
    Logger.an.log(.frame_tick, .{ .n = 0, .label = "last" });
    var state: engine.analytics.State = .{};
    var ctx = loop.core.context();
    try engine.analytics.event(&state, &ctx, .background);
    // The last frame's event and this one go out together.
    try testing.expectEqual(@as(u32, 508), Logger.recorder.batches);
    try testing.expectEqual(@as(u64, 509), Logger.an.stats().sent);
    try testing.expectEqual(@as(usize, 0), Logger.an.queue.len);
}
