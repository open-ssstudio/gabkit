//! The calendar clock as a host input (`Event.clock`, docs/clock.md) and device settings (`engine.settings`), headless.
const std = @import("std");
const testing = std.testing;
const engine = @import("engine.zig");
const Loop = @import("loop.zig").Loop;
const history = @import("history.zig");
const save = @import("gk_save");
const gk_clock = @import("gk_clock");

const t0: i64 = 1_735_689_600;

const ClockGame = struct {
    pub const config: engine.Config = .{ .title = "clock", .hz = 10 };
    pub const World = struct {
        cal: gk_clock.Calendar = .{},
        days_claimed: u32 = 0,
        last_claim: i64 = -1,
        offline_s: i64 = 0,
        set_backs: u32 = 0,
        ticks: u32 = 0,
    };

    pub fn start(_: *World, _: *engine.Ctx) !void {}

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.ticks += 1;
    }

    pub fn event(world: *World, _: *engine.Ctx, ev: engine.Event) !void {
        switch (ev) {
            .clock => |sample| {
                const seen = world.cal.observe(sample, .{});
                world.offline_s += seen.elapsed_s;
                if (seen.verdict == .set_back) world.set_backs += 1;
                if (world.cal.day() != world.last_claim) {
                    world.last_claim = world.cal.day();
                    world.days_claimed += 1;
                }
            },
            else => {},
        }
    }
};

const L = Loop(ClockGame);
const Ops = L.History;

fn sampleAt(unix_s: i64, boot_s: i64) engine.Event {
    return .{ .clock = .{ .unix_s = unix_s, .boot_s = boot_s, .boot_id = 5 } };
}

test "engine headless: clock, Event.clock reaches the game, and a replay sees the same samples" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try gpa.create(L);
    defer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, .{ .seed = 3, .hz = 10 });
    defer loop.teardown();
    try loop.startHistory(30, 256 << 20, 1 << 20);

    try loop.eventOnce(sampleAt(t0, 100));
    try loop.tickN(5);
    try loop.eventOnce(sampleAt(t0 + 86_400, 86_500)); // a day passes
    try loop.tickN(5);
    try loop.eventOnce(sampleAt(t0 - 86_400 * 9, 86_560)); // the clock is set back
    try loop.tickN(5);
    const world = loop.core.world;
    try testing.expectEqual(@as(u32, 2), world.days_claimed);
    try testing.expectEqual(@as(u32, 1), world.set_backs);
    try testing.expectEqual(@as(i64, 86_460), world.offline_s);

    const head = loop.hash();
    _ = try Ops.rewind(loop, 12);
    try testing.expect(loop.hash() != head);
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: clock, Event.clock is logged after finger, and a sample round-trips with and without its optionals" {
    const tags = @typeInfo(engine.Event).@"union".field_names;
    try testing.expectEqual(tags.len - 1, std.meta.fieldIndex(engine.Event, "clock").?);
    try testing.expectEqual(std.meta.fieldIndex(engine.Event, "finger").? + 1, std.meta.fieldIndex(engine.Event, "clock").?);
    const samples = [_]gk_clock.Sample{
        .{ .unix_s = t0 },
        .{ .unix_s = t0, .boot_s = 9, .boot_id = 4, .utc_offset_s = -3600, .server_s = t0 + 5 },
        .{ .unix_s = -1, .boot_s = null, .server_s = 7 },
    };
    var buf: [128]u8 = undefined;
    var store: history.EventStore = .{};
    for (samples) |sample| {
        const bytes = history.encodeEvent(&buf, .{ .clock = sample }).?;
        try testing.expectEqual(@as(u8, @intCast(std.meta.fieldIndex(engine.Event, "clock").?)), bytes[0]);
        const back = history.decodeEvent(bytes, &store).?;
        try testing.expectEqual(sample, back.clock);
    }
}

const Prefs = save.Settings(save.Module(struct { master: f32 = 1, haptics: bool = true }, .{ .id = "settings", .version = 1 }));

const SettingsGame = struct {
    pub const config: engine.Config = .{ .title = "settings", .hz = 10 };
    pub const World = struct { n: u8 = 0 };
    var root: []const u8 = "";
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(_: *World, _: *engine.Ctx) !void {}
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        app.get(engine.saves).?.root = if (root.len == 0) null else root;
    }
};

var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

test "engine headless: settings, load and save through the saves root, nothing without one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    SettingsGame.root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    {
        var h = try engine.headless(SettingsGame, testing.allocator, .{ .seed = 1 });
        defer h.deinit();
        var ctx = h.loop.core.context();
        try testing.expectEqual(save.settings.Outcome.fresh, (try engine.settings.load(Prefs, &ctx)).outcome);
        try engine.settings.save(Prefs, &ctx, .{ .master = 0.4, .haptics = false });
        const back = try engine.settings.load(Prefs, &ctx);
        try testing.expectEqual(save.settings.Outcome.loaded, back.outcome);
        try testing.expectEqual(@as(f32, 0.4), back.value.master);
        try testing.expect(!back.value.haptics);
    }
    // A headless run with no root touches no disk: defaults, and the save is dropped.
    SettingsGame.root = "";
    var h = try engine.headless(SettingsGame, testing.allocator, .{ .seed = 1 });
    defer h.deinit();
    var ctx = h.loop.core.context();
    try engine.settings.save(Prefs, &ctx, .{ .master = 0.9 });
    try testing.expectEqual(save.settings.Outcome.fresh, (try engine.settings.load(Prefs, &ctx)).outcome);
}
