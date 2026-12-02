//! The rewind history (D1) in a build without agent control (release): no history in the Loop, no `--gk-history`, and an
//! image a dev build wrote with its `gk.history` carry still restores (the entry is skipped).
const std = @import("std");
const gk_host = @import("gk_host");
const engine = gk_host.engine;

const Game = struct {
    pub const config: engine.Config = .{ .title = "history release", .hz = 10 };
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        total: u64 = 0,
    };

    pub fn plugins(_: *engine.App) !void {}

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.rng = ctx.rng(.release);
    }

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.total +%= world.rng.next() >> 40;
    }
};

test "history release: compiled out, no flag, and an image with a gk.history entry restores" {
    comptime std.debug.assert(!gk_host.agent.control.enabled);
    const gpa = std.testing.allocator;
    var a = try engine.headless(Game, gpa, .{ .seed = 3 });
    defer a.deinit();
    const L = @TypeOf(a.loop.*);
    // No history: no `History` operations (so no `engine.history`/`rewind` actions) and no storage in the Loop.
    try std.testing.expect(L.History == void);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(@TypeOf(a.loop.hist)));

    // `--gk-history` is unknown here, like any other dev flag.
    var bad: []const u8 = "";
    var argv = [_][*c]u8{ @constCast("g"), @constCast("--gk-history"), @constCast("30") };
    try std.testing.expectError(error.InvalidFlag, gk_host.agent.flags.parse(&argv, &bad));
    try std.testing.expectEqualStrings("--gk-history", bad);

    // A dev build's restart image carries `gk.history`; release restores the World and ignores the entry.
    try a.tick(25);
    const carry: [32]u8 = @splat(0x5a);
    const states = [_]engine.world.snapshot.State{.{ .name = "gk.history", .bytes = &carry }};
    const image = try a.loop.core.writeSnapshotAllocWith(gpa, &states);
    defer gpa.free(image);
    const want = a.hash();
    var b = try engine.headless(Game, gpa, .{ .seed = 3 });
    defer b.deinit();
    var report: engine.world.RestoreReport = .{};
    try b.restore(image, &report);
    try std.testing.expectEqual(want, b.hash());
    try std.testing.expectEqual(@as(u64, 25), b.ticks());
}
