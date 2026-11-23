const std = @import("std");
const rules = @import("combat.zig");
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

test "equipment swaps before battle and locks once started" {
    var battle = rules.Battle.init(42);
    try expect(!battle.swap(0, 9));
    try expect(battle.swap(0, 2));
    try eq(rules.Item.pike, battle.board[2]);
    try eq(rules.Item.empty, battle.board[0]);
    try expect(battle.start());
    try expect(!battle.swap(0, 2));
    try expect(!battle.start());
}

test "a lens next to a coil charges sooner" {
    var battle = rules.Battle.init(12);
    try eq(@as(u16, 45), battle.interval(1));
    try expect(battle.swap(1, 8));
    try eq(@as(u16, 66), battle.interval(8));
}

test "seeded replay completes three waves with identical events and outcome" {
    var a = rules.Battle.init(1234);
    var b = rules.Battle.init(1234);
    try expect(a.start() and b.start());
    var impacts: usize = 0;
    var wave_count: usize = 0;
    for (0..3600) |_| {
        const events = a.step();
        const other = b.step();
        try eq(events.len, other.len);
        for (events, other) |left, right| {
            try expect(std.meta.eql(left, right));
            impacts += @intFromBool(left.kind == .pike or left.kind == .spark);
            wave_count += @intFromBool(left.kind == .wave);
        }
        if (a.phase == .victory or a.phase == .defeat) break;
    }
    try eq(@as(u8, 2), a.wave);
    try eq(@as(usize, 2), wave_count);
    try expect(impacts > 10);
    try eq(rules.Phase.victory, a.phase);
    try eq(a.hp, b.hp);
}

test "an empty loadout can lose and a resolved battle stops changing" {
    var battle = rules.Battle.init(4);
    @memset(&battle.board, .empty);
    try expect(battle.start());
    for (0..3600) |_| {
        _ = battle.step();
        if (battle.phase == .defeat) break;
    }
    try eq(rules.Phase.defeat, battle.phase);
    try eq(@as(u16, 0), battle.hp);
    const tick = battle.tick;
    try eq(@as(usize, 0), battle.step().len);
    try eq(tick, battle.tick);
}

test "returning from the result keeps the arranged loadout" {
    const Scene = @import("scene.zig").Scene;
    var scene: Scene = .{};
    scene.chooseSlot(0);
    scene.chooseSlot(2);
    try eq(rules.Item.pike, scene.battle.board[2]);
    scene.primary();
    try eq(rules.Phase.fighting, scene.battle.phase);
    scene.battle.phase = .victory;
    scene.primary();
    try eq(rules.Phase.preparation, scene.battle.phase);
    try eq(rules.Item.pike, scene.battle.board[2]);
    scene = .{};
    try eq(rules.Item.pike, scene.battle.board[0]);
}

test "an unpowered lens can lose the same encounter" {
    var battle = rules.Battle.init(rules.default_seed);
    try expect(battle.swap(1, 8));
    try expect(!battle.powered(8));
    try expect(battle.start());
    for (0..3600) |_| {
        _ = battle.step();
        if (battle.phase == .defeat or battle.phase == .victory) break;
    }
    try eq(rules.Phase.defeat, battle.phase);
}

test {
    _ = @import("siege.zig");
}
