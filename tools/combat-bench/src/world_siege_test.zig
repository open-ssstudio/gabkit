//! The World siege against the array siege: same seed, same state after every tick.
const std = @import("std");
const rules = @import("siege.zig");
const golden = @import("golden.zig");
const ws = @import("world_siege.zig");

const testing = std.testing;
const seed = 0x5eed6745; // siege_view.default_seed: the replay's siege

/// Every field of both sieges, enemies, shots and effects in container order.
fn expectSame(arrays: anytype, w: anytype) !void {
    try testing.expectEqual(arrays.tick, w.tick);
    try testing.expectEqual(arrays.hp, w.hp);
    try testing.expectEqual(arrays.ward, w.ward);
    try testing.expectEqual(arrays.spawn_serial, w.spawn_serial);
    try testing.expect(std.meta.eql(arrays.stats, w.stats));
    try testing.expect(std.meta.eql(arrays.rng, w.rng));
    try testing.expectEqual(arrays.liveEnemies().len, w.enemyCount());
    for (arrays.liveEnemies(), 0..) |enemy, i| try testing.expect(std.meta.eql(enemy, w.enemies.read(@intCast(i)).?));
    try testing.expectEqual(arrays.liveShots().len, w.shotCount());
    for (arrays.liveShots(), 0..) |shot, i| try testing.expect(std.meta.eql(shot, w.shots.read(@intCast(i)).?));
    try testing.expectEqual(arrays.liveEffects().len, w.effectCount());
    for (arrays.liveEffects(), 0..) |effect, i| try testing.expect(std.meta.eql(effect, w.effects.read(@intCast(i)).?));
}

/// Steps both sieges `ticks` times, comparing them after every tick; returns the two replay digests.
fn replayBoth(comptime caps: rules.Caps, comptime layout: @import("gabkit").world.Layout, crowd: usize, pattern: rules.Pattern, ticks: u32) ![2]u64 {
    const Arrays = rules.SiegeOf(caps);
    const World = ws.WorldSiegeOf(caps, .{ .layout = layout });
    const arrays = try testing.allocator.create(Arrays);
    defer testing.allocator.destroy(arrays);
    const w = try testing.allocator.create(World);
    defer testing.allocator.destroy(w);
    arrays.reset(seed, crowd, pattern);
    w.reset(seed, crowd, pattern);
    try expectSame(arrays, w);
    var da: ws.Digest = .{};
    var dw: ws.Digest = .{};
    for (0..ticks) |_| {
        arrays.step();
        w.step();
        try expectSame(arrays, w);
        da.fold(arrays);
        dw.fold(w);
    }
    return .{ da.final(), dw.final() };
}

test "World List siege replays the stock array siege tick for tick and reaches the replay's golden hash" {
    inline for (.{ .columns, .rows }) |layout| {
        const d = try replayBoth(rules.stock, layout, rules.max_enemies, .cascade, rules.duration);
        try testing.expectEqual(golden.siege.state_hash, d[0]);
        try testing.expectEqual(golden.siege.state_hash, d[1]);
    }
}

test "World List siege matches the arrays in every pattern and at a smaller crowd" {
    inline for (.{ .columns, .rows }) |layout| {
        for ([_]rules.Pattern{ .bulwark, .overdrive }) |pattern| {
            const d = try replayBoth(rules.stock, layout, rules.max_enemies, pattern, rules.duration);
            try testing.expectEqual(d[0], d[1]);
        }
        const d = try replayBoth(rules.stock, layout, 240, .cascade, rules.duration);
        try testing.expectEqual(d[0], d[1]);
    }
}

test "World List siege matches the arrays at a stress scale" {
    const caps = comptime rules.stress(2048);
    inline for (.{ .columns, .rows }) |layout| {
        const d = try replayBoth(caps, layout, caps.enemies, .cascade, 300);
        try testing.expectEqual(d[0], d[1]);
    }
}

test "World Table siege is deterministic, layout and sweep independent and a full battle" {
    const Forms = .{
        ws.WorldSiegeOf(rules.stock, .{ .layout = .columns, .enemies = .table }),
        ws.WorldSiegeOf(rules.stock, .{ .layout = .rows, .enemies = .table }),
        ws.WorldSiegeOf(rules.stock, .{ .layout = .columns, .enemies = .table, .sweep = .dense }),
        ws.WorldSiegeOf(rules.stock, .{ .layout = .rows, .enemies = .table, .sweep = .dense }),
    };
    const a = try testing.allocator.create(Forms[0]);
    defer testing.allocator.destroy(a);
    a.reset(seed, rules.max_enemies, .cascade);
    var da: ws.Digest = .{};
    var others: @Tuple(&.{ *Forms[1], *Forms[2], *Forms[3] }) = undefined;
    var digests: [3]ws.Digest = @splat(.{});
    inline for (0..3) |k| {
        others[k] = try testing.allocator.create(Forms[k + 1]);
        others[k].reset(seed, rules.max_enemies, .cascade);
    }
    defer inline for (0..3) |k| testing.allocator.destroy(others[k]);
    for (0..rules.duration) |_| {
        a.step();
        da.fold(a);
        inline for (0..3) |k| {
            const b = others[k];
            b.step();
            digests[k].fold(b);
            try testing.expect(std.meta.eql(a.stats, b.stats));
            try testing.expectEqual(a.enemies.count(), b.enemies.count());
            try testing.expectEqual(a.enemies.len, b.enemies.len);
            var i: u32 = 0;
            while (i < a.enemies.len) : (i += 1) {
                const id = a.enemies.idAt(i) orelse {
                    try testing.expect(b.enemies.idAt(i) == null);
                    continue;
                };
                const other = b.enemies.idAt(i).?;
                try testing.expectEqual(id.generation, other.generation);
                try testing.expect(std.meta.eql(a.enemies.read(id).?, b.enemies.read(other).?));
            }
        }
    }
    const want = da.final();
    for (&digests) |*d| try testing.expectEqual(want, d.final());
    // Pinned, so a defect every Table form shares (removeCurrent in the cleanup, say) still fails. Its battle totals
    // equal those of the idAt/remove cleanup at 303714a (kills 1483, launched 7122, reflects 5827, core 561).
    try testing.expectEqual(@as(u64, 0xb904c08bef23c4b5), want);
    try testing.expectEqual(rules.duration, a.tick);
    try testing.expect(a.hp > 0);
    try testing.expectEqual(@as(u32, 0), a.stats.dropped);
    try testing.expectEqual(@as(usize, rules.max_enemies), a.enemyCount());
    try testing.expect(a.stats.kills > 1000 and a.stats.chains > 0 and a.stats.shatters > 0 and a.stats.reflects > 0);
}
