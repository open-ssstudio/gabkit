//! GabCore golden scenarios ported to the GabKit stat store (`NumericStores/Tests/native-*.json`).
//!
//! Ported: the 7.125 formula trace, Set priority/tie/next, sweeps and source removal, request cancel/flush,
//! synergy, stat overflow, and the 256-step stress trace (same LCG, seed 937) compared on everything that does
//! not depend on .NET internals or GabCore bugs. See the per-test comments for what is skipped and why.

const std = @import("std");
const testing = std.testing;
const stats = @import("stats.zig");
const data = @import("stress_data.zig");

const TS = enum(u8) { attack, health, speed };
const TL = enum(u8) { permanent, turn, battle };
const Store = stats.StatStore(TS, TL);
const Source = stats.Source;

fn bits(x: f32) u32 {
    return if (std.math.isNan(x)) 0x7FC00000 else @bitCast(x);
}

test "golden: stats.* basic trace" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    _ = try s.addModifier(e, .attack, .base_add, 5, .{});
    _ = try s.addModifier(e, .attack, .base_mul, 0.5, .{});
    _ = try s.addModifier(e, .attack, .final_add, 6, .{});
    _ = try s.addModifier(e, .attack, .final_mul, 0.25, .{});
    try testing.expectEqual(@as(u32, 1088684032), bits(try s.get(e, .attack))); // stats.formula: 7.125

    const a = try s.addModifier(e, .attack, .set, 21, .{ .priority = 4 });
    const b = try s.addModifier(e, .attack, .set, 32, .{ .priority = 4 });
    const c = try s.addModifier(e, .attack, .set, 43, .{ .priority = 5 });
    try testing.expectEqual(@as(u32, 1110179840), bits(try s.get(e, .attack))); // set-priority 43
    try s.removeModifier(c);
    try testing.expectEqual(@as(u32, 1101529088), bits(try s.get(e, .attack))); // set-tie 21
    try s.removeModifier(a);
    try testing.expectEqual(@as(u32, 1107296256), bits(try s.get(e, .attack))); // set-next 32
    try testing.expectError(error.StaleHandle, s.removeModifier(a)); // stale-modifier

    const reused = try s.addModifier(e, .health, .base_add, 2, .{ .lifetime = .turn, .source = Source.fromKey("turn") });
    try testing.expectEqual(a.index, reused.index); // modifier-reuse: slot 4... here slot of `a`
    try testing.expectEqual(a.generation + 1, reused.generation);
    try s.removeModifier(b);

    // zero-factor-remove: GabCore keeps 0 after removing a x0 factor (accumulator quirk); GabKit recomputes.
    const zero = try s.addModifier(e, .attack, .final_mul, 0, .{});
    try testing.expectEqual(@as(f32, 0), try s.get(e, .attack));
    try s.removeModifier(zero);
    try testing.expectEqual(@as(f32, 7.125), try s.get(e, .attack));

    const other = try s.createEntity();
    _ = try s.addModifier(other, .health, .base_add, 3, .{ .lifetime = .turn, .source = Source.fromKey("turn") });
    try testing.expectEqual(@as(u32, 1), try s.sweepEntity(e, .turn)); // owner-sweep
    try testing.expectEqual(@as(u32, 1), s.removeBySource(Source.fromKey("turn"))); // source-removal
    _ = try s.addModifier(e, .health, .base_add, 4, .{ .lifetime = .battle, .source = Source.fromKey("battle") });
    try testing.expectEqual(@as(u32, 1), s.sweep(.battle)); // lifetime-sweep
    try testing.expectEqual(@as(u32, 0), s.removeBySource(.none)); // none-source

    // snapshot-isolated (GabCore's 0 for the source store is the zero-factor quirk; here it stays 7.125).
    var snap = try s.snapshotEntity(testing.allocator, e);
    defer snap.deinit(testing.allocator);
    var preview = Store.init(testing.allocator);
    defer preview.deinit();
    const pe = try preview.createEntity();
    try preview.restoreSnapshot(pe, snap);
    try preview.setBase(pe, .attack, 100);
    try testing.expectEqual(@as(f32, 40.875), try preview.get(pe, .attack)); // ((100 + 5) * 1.5 + 6) * 0.25
    try testing.expectEqual(@as(f32, 7.125), try s.get(e, .attack));

    // entity-reuse / stale-get / stale-add
    try s.destroyEntity(e);
    const next = try s.createEntity();
    try testing.expectEqual(e.index, next.index);
    try testing.expect(!s.isValid(e));
    try testing.expectEqual(@as(u32, 2), s.aliveCount());
    try testing.expectError(error.StaleHandle, s.get(e, .attack));
    try testing.expectError(error.StaleHandle, s.addModifier(e, .attack, .set, 1, .{}));
}

const Transform = struct {
    factor: f32,
    cancel: bool = false,
    fn modify(ctx: ?*anyopaque, req: Store.Request) ?Store.Request {
        const self: *Transform = @ptrCast(@alignCast(ctx.?));
        if (self.cancel) return null;
        var r = req;
        r.value *= self.factor;
        return r;
    }
};

const Synergy = struct {
    fn contribution(_: ?*anyopaque, _: Store.Entity, stat: TS) f32 {
        return if (stat == .attack) 3 else 0;
    }
};

// stats.request-* and stats.synergy*. Skipped: `request-cached` (GabCore's NewValue is the pre-recompute cached
// value; GabKit's `update` always reports the flushed value) and the JSON persistence bytes (GabKit has its own
// binary format, covered in stats.zig).
test "golden: request pipeline and synergy" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    try s.setBase(e, .attack, 10);
    var transform: Transform = .{ .factor = 2 };
    var cancel: Transform = .{ .factor = 2, .cancel = true };
    try s.registerRequestModifier(.{ .ctx = &transform, .priority = 1, .modifyFn = Transform.modify });
    try s.registerRequestModifier(.{ .ctx = &transform, .priority = 1, .modifyFn = Transform.modify });
    var c = try s.update(Store.Request.setBase(e, .attack, 7));
    try testing.expectEqual(@as(f32, 14), try s.getBase(e, .attack));
    try s.registerRequestModifier(.{ .ctx = &cancel, .priority = 2, .modifyFn = Transform.modify });
    c = try s.update(Store.Request.setBase(e, .attack, 3));
    try testing.expect(!c.applied); // request-cancel
    _ = s.unregisterRequestModifier(&cancel, Transform.modify);
    c = try s.update(Store.Request.setBase(e, .attack, 8));
    try testing.expectEqual(@as(u32, 1098907648), bits(c.new_value)); // request-flush 16

    try s.registerSynergyProvider(.{ .contributionFn = Synergy.contribution });
    s.recompute();
    try testing.expectEqual(@as(u32, 1100480512), bits(try s.get(e, .attack))); // synergy 19
    try testing.expect(s.unregisterSynergyProvider(null, Synergy.contribution));
    s.recompute();
    try testing.expectEqual(@as(u32, 1098907648), bits(try s.get(e, .attack))); // synergy-remove 16
}

// growth golden: stats-overflow. Skipped: `source-growth-*` (slot numbers depend on Unity.Collections' multimap
// reversal at capacity doubling; the attack value depends on its float subtraction order, GabKit re-sums) and
// `request-order-*` (equal-priority order comes from .NET's unstable List.Sort; GabKit keeps registration order,
// tested in stats.zig).
test "golden: stats-overflow" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    const max = std.math.floatMax(f32);
    try s.setBase(e, .attack, max);
    _ = try s.addModifier(e, .attack, .base_add, max, .{});
    try testing.expectEqual(@as(u32, 2139095040), bits(try s.get(e, .attack))); // +inf
    _ = try s.addModifier(e, .attack, .final_mul, 0, .{});
    try testing.expect(std.math.isNan(try s.get(e, .attack))); // inf * 0
}

fn countMods(s: *Store, e: Store.Entity) u8 {
    var n: u8 = 0;
    var it = s.mods.iterator();
    while (it.next()) |m| {
        if (m.ptr.entity == e.index and m.ptr.lifetime == 0) n += 1;
    }
    return n;
}

// The 256-step stress trace. Compared per step: the operation's result for ops that do not return a modifier
// slot (removals, sweeps, entity re-creation), the six stat values, and each entity's persisted base values and
// permanent-modifier count. Skipped: ops 1-3 results (`slot * 65536 + generation`: slot reuse order depends on
// GabCore's removal order and multimap). The trace never adds a x0 `final_mul`, so the GabCore zero-factor bug
// does not show and every step matches exactly.
test "golden: 256-step stress trace" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    var entities = [2]Store.Entity{ try s.createEntity(), try s.createEntity() };
    var handles: std.ArrayList(Store.ModifierId) = .empty;
    defer handles.deinit(testing.allocator);
    var random: u32 = 937;

    for (data.steps, 0..) |want, step| {
        random = random *% 1664525 +% 1013904223;
        const op = random % 10;
        const owner = (random >> 8) % 2;
        const stat: TS = @enumFromInt((random >> 12) % 3);
        const kind: stats.ModifierKind = @enumFromInt((random >> 16) % 5);
        const e = entities[owner];
        const value: f32 = @as(f32, @floatFromInt((random >> 20) % 9)) * 0.5;
        var result: i32 = 0;
        try testing.expectEqual(@as(u8, @intCast(op)), want.op);
        switch (op) {
            0 => try s.setBase(e, stat, value),
            1, 2, 3 => {
                const life: TL = @enumFromInt((random >> 5) % 3);
                var name: [2]u8 = .{ 's', '0' + @as(u8, @intCast((random >> 2) % 4)) };
                const h = try s.addModifier(e, stat, kind, value, .{
                    .lifetime = life,
                    .source = Source.fromKey(&name),
                    .priority = @as(i32, @intCast(random % 5)) - 2,
                });
                try handles.append(testing.allocator, h);
            },
            4 => if (handles.items.len > 0) {
                const h = handles.items[random % handles.items.len];
                result = if (s.removeModifier(h)) 1 else |_| 0;
            } else {
                result = 0;
            },
            5 => {
                var name: [2]u8 = .{ 's', '0' + @as(u8, @intCast((random >> 2) % 4)) };
                result = @intCast(s.removeBySource(Source.fromKey(&name)));
            },
            6 => result = @intCast(try s.sweepEntity(e, @enumFromInt((random >> 5) % 3))),
            7 => result = @intCast(s.sweep(@enumFromInt((random >> 5) % 3))),
            8 => {
                try s.destroyEntity(e);
                entities[owner] = try s.createEntity();
                // GabCore generations start at 0, GabKit's at 1.
                result = @intCast(entities[owner].index * 65536 + entities[owner].generation - 1);
            },
            9 => try s.flushEntity(e),
            else => unreachable,
        }
        s.recompute();

        if (want.result >= 0) {
            // Removal counts of a destroyed-and-recreated owner and handle outcomes are exact.
            try testing.expectEqual(want.result, result);
        }
        for (0..2) |ei| {
            for (0..3) |si| {
                const got = bits(try s.get(entities[ei], @enumFromInt(si)));
                if (got != want.vals[ei * 3 + si]) {
                    std.debug.print("step {d} op {d}: entity {d} stat {d}: got {x} want {x}\n", .{ step, op, ei, si, got, want.vals[ei * 3 + si] });
                    return error.TestExpectedEqual;
                }
                try testing.expectEqual(want.base[ei][si], bits(try s.getBase(entities[ei], @enumFromInt(si))));
            }
            try testing.expectEqual(want.mods[ei], countMods(&s, entities[ei]));
        }
    }

    // bundle-apply / bundle-values / bundle-remove, on the state the trace ended in.
    const bundle: stats.Bundle = .{ .source = Source.fromKey("bundle"), .templates = &.{
        .{ .stat = 0, .kind = .base_add, .value = 3 },
        .{ .stat = 1, .kind = .set, .value = 17, .lifetime = 2, .priority = 4 },
    } };
    try testing.expectEqual(@as(u32, 2), try s.applyBundle(entities[0], bundle));
    try testing.expectEqual(@as(u32, 1077936128), bits(try s.get(entities[0], .attack)));
    try testing.expectEqual(@as(u32, 1099431936), bits(try s.get(entities[0], .health)));
    try testing.expectEqual(@as(u32, 2), s.removeBundle(bundle));
}
