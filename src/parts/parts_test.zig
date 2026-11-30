const std = @import("std");
const parts = @import("root.zig");
const Vec2 = parts.Vec2;
const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

comptime {
    for ([_]type{ Vec2, parts.Body, parts.Sprite, parts.Health, parts.Status, parts.Lifetime, parts.Steering, parts.Hitbox, ?parts.Steering }) |T| {
        parts.plain.assertPlain(T);
    }
}

/// Field-wise equality on raw bits (floats compare by bits), independent of struct padding.
fn bitsEqual(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .float => |f| {
            const U = @Int(.unsigned, f.bits);
            return @as(U, @bitCast(a)) == @as(U, @bitCast(b));
        },
        .@"struct" => |s| {
            inline for (s.field_names) |name| if (!bitsEqual(@field(a, name), @field(b, name))) return false;
            return true;
        },
        .array => {
            for (a, b) |x, y| if (!bitsEqual(x, y)) return false;
            return true;
        },
        else => return a == b,
    }
}

test "defaults exist on every part" {
    _ = parts.Body{};
    _ = parts.Sprite{};
    _ = parts.Health{};
    _ = parts.Status{};
    _ = parts.Lifetime{};
    _ = parts.Steering{};
    _ = parts.Hitbox{};
}

test "vec2" {
    const v = Vec2.init(3, 4);
    try expectEqual(@as(f32, 5), v.len());
    try expectEqual(Vec2.init(0.6, 0.8), v.normalized());
    try expectEqual(Vec2.zero, Vec2.zero.normalized());
    try expectEqual(@as(f32, 5), v.clampLen(10).len());
    try expectEqual(@as(f32, 2), v.clampLen(2).len());
    try expectEqual(@as(f32, 5), v.dist(.{}));
}

test "body step and drag" {
    var b: parts.Body = .{ .vel = .{ .x = 10, .y = -4 } };
    parts.body.step(&b, 0.5);
    try expectEqual(Vec2.init(5, -2), b.pos);
    b.drag = 1;
    parts.body.step(&b, 0.5);
    try expectEqual(Vec2.init(5, -2), b.vel);
    try expectEqual(Vec2.init(7.5, -3), b.pos);
    b.drag = 10;
    parts.body.step(&b, 1);
    try expectEqual(Vec2.zero, b.vel);
    parts.body.accelerate(&b, .{ .x = 2 }, 0.5);
    try expectEqual(Vec2.init(1, 0), b.vel);
}

test "body gap" {
    const a: parts.Body = .{ .radius = 1 };
    const b: parts.Body = .{ .pos = .{ .x = 5 }, .radius = 2 };
    try expectEqual(@as(f32, 2), parts.body.gap(a, b));
}

test "sprite animation loops and holds" {
    var s: parts.Sprite = .{};
    parts.sprite.step(&s, 1);
    try expectEqual(@as(u16, 0), s.frame);
    parts.sprite.play(&s, 4, 10, true);
    parts.sprite.step(&s, 0.25);
    try expectEqual(@as(u16, 2), s.frame);
    parts.sprite.step(&s, 0.25);
    try expectEqual(@as(u16, 0), s.frame);
    try expect(s.time < 0.4);
    for (0..1000) |_| parts.sprite.step(&s, 0.016);
    try expect(s.frame < 4 and s.time < 0.4);
}

test "sprite one-shot ends on the last frame" {
    var s: parts.Sprite = .{};
    parts.sprite.play(&s, 3, 10, false);
    try expect(!parts.sprite.finished(s));
    parts.sprite.step(&s, 0.15);
    try expectEqual(@as(u16, 1), s.frame);
    parts.sprite.step(&s, 1);
    try expectEqual(@as(u16, 2), s.frame);
    try expect(parts.sprite.finished(s));
}

test "sprite rgba" {
    try expectEqual(@as(u32, 0x11223344), parts.sprite.rgba(0x11, 0x22, 0x33, 0x44));
}

test "health damage, shield, heal" {
    var h: parts.Health = .{ .hp = 10, .max = 10, .shield = 4 };
    try expectEqual(@as(f32, 0), parts.health.damage(&h, 3));
    try expectEqual(@as(f32, 1), h.shield);
    try expectEqual(@as(f32, 3), parts.health.damage(&h, 4));
    try expectEqual(@as(f32, 0), h.shield);
    try expectEqual(@as(f32, 7), h.hp);
    try expectEqual(@as(f32, 0), parts.health.damage(&h, -5));
    try expectEqual(@as(f32, 7), parts.health.damage(&h, 100));
    try expect(parts.health.isDead(h));
    try expectEqual(@as(f32, 0), parts.health.fraction(h));
    h.hp = 8;
    try expectEqual(@as(f32, 2), parts.health.heal(&h, 5));
    try expectEqual(@as(f32, 1), parts.health.fraction(h));
}

test "status ticks" {
    var s: parts.Status = .{};
    try expectEqual(@as(f32, 0), parts.status.step(&s));
    parts.status.apply(&s, .burn, 3, 2);
    parts.status.apply(&s, .slow, 2, 0.5);
    try expect(parts.status.has(s, .burn));
    try expectEqual(@as(f32, 0.5), parts.status.speedScale(s));
    try expectEqual(@as(f32, 2), parts.status.step(&s));
    try expectEqual(@as(f32, 2), parts.status.step(&s));
    try expect(!parts.status.has(s, .slow));
    try expectEqual(@as(f32, 1), parts.status.speedScale(s));
    try expectEqual(@as(f32, 2), parts.status.step(&s));
    try expect(!parts.status.has(s, .burn));
    try expectEqual(@as(f32, 0), s.burn.power);
    try expectEqual(@as(f32, 0), parts.status.step(&s));
}

test "status stacking compares whole effects" {
    var s: parts.Status = .{};
    parts.status.apply(&s, .burn, 5, 1);
    parts.status.apply(&s, .burn, 2, 3);
    try expectEqual(@as(u16, 2), s.burn.ticks);
    try expectEqual(@as(f32, 3), s.burn.power);
    parts.status.apply(&s, .burn, 9, 1);
    try expectEqual(@as(u16, 2), s.burn.ticks);
    parts.status.apply(&s, .burn, 4, 3);
    try expectEqual(@as(u16, 4), s.burn.ticks);
    parts.status.apply(&s, .stun, 1, 0);
    try expectEqual(@as(f32, 0), parts.status.speedScale(s));
    parts.status.clear(&s);
    try expectEqual(@as(f32, 1), parts.status.speedScale(s));
}

test "status: stun power is ignored, only ticks compare" {
    var s: parts.Status = .{};
    parts.status.apply(&s, .stun, 50, 0);
    parts.status.apply(&s, .stun, 5, 1);
    try expectEqual(@as(u16, 50), s.stun.ticks);
    parts.status.apply(&s, .stun, 80, 7);
    try expectEqual(@as(u16, 80), s.stun.ticks);
}

test "lifetime" {
    var l: parts.Lifetime = .{ .life = 1 };
    try expect(!parts.lifetime.step(&l, 0.5));
    try expectEqual(@as(f32, 0.5), parts.lifetime.remaining(l));
    try expectEqual(@as(f32, 0.5), parts.lifetime.progress(l));
    try expect(parts.lifetime.step(&l, 0.5));
    try expectEqual(@as(f32, 0), parts.lifetime.remaining(l));
}

test "steering seek, arrive, flee" {
    const s: parts.Steering = .{ .max_speed = 10, .max_force = 100, .arrive_radius = 10 };
    const b: parts.Body = .{};
    const f = parts.steering.seek(s, b, .{ .x = 50 });
    try expectEqual(Vec2.init(10, 0), f);
    const clamped = parts.steering.seek(.{ .max_speed = 10, .max_force = 4 }, b, .{ .x = 50 });
    try expectEqual(Vec2.init(4, 0), clamped);
    const near = parts.steering.arrive(s, b, .{ .x = 5 });
    try expectEqual(Vec2.init(5, 0), near);
    const at = parts.steering.arrive(s, b, .{});
    try expectEqual(Vec2.zero, at);
    const away = parts.steering.flee(s, b, .{ .x = 50 });
    try expectEqual(Vec2.init(-10, 0), away);
    var mover: parts.Body = .{};
    parts.steering.apply(s, &mover, .{ .x = 1000 }, 1);
    try expectEqual(Vec2.init(10, 0), mover.vel);
}

test "steering separation" {
    const s: parts.Steering = .{ .separation_radius = 10, .max_force = 100 };
    const a: parts.Body = .{};
    const b: parts.Body = .{ .pos = .{ .x = 5 } };
    try expectEqual(Vec2.init(-50, 0), parts.steering.separate(s, a, b, 1));
    try expectEqual(Vec2.zero, parts.steering.separate(s, a, .{ .pos = .{ .x = 10 } }, 1));
    try expectEqual(Vec2.init(100, 0), parts.steering.separate(s, a, a, 1));
    try expectEqual(Vec2.init(-100, 0), parts.steering.separate(s, a, a, -1));
}

test "hitbox overlap" {
    const c: parts.Hitbox = .{ .radius = 2 };
    const box: parts.Hitbox = .{ .shape = .box, .half = .{ .x = 1, .y = 1 } };
    try expect(parts.hitbox.overlaps(c, .{}, c, .{ .x = 4 }));
    try expect(!parts.hitbox.overlaps(c, .{}, c, .{ .x = 4.5 }));
    try expect(parts.hitbox.overlaps(box, .{}, box, .{ .x = 2, .y = 2 }));
    try expect(!parts.hitbox.overlaps(box, .{}, box, .{ .x = 2.5 }));
    try expect(parts.hitbox.overlaps(c, .{ .x = 3 }, box, .{}));
    try expect(parts.hitbox.overlaps(box, .{}, c, .{ .x = 3 }));
    try expect(!parts.hitbox.overlaps(c, .{ .x = 3, .y = 3 }, box, .{}));
    var off = box;
    off.offset = .{ .x = 10 };
    try expect(parts.hitbox.overlaps(off, .{}, c, .{ .x = 10 }));
    try expect(parts.hitbox.contains(off, .{}, .{ .x = 10.5 }));
    try expect(!parts.hitbox.contains(off, .{}, .{}));
}

test "hitbox layers" {
    const bullet: parts.Hitbox = .{ .layer = 0b01, .mask = 0b10 };
    const enemy: parts.Hitbox = .{ .layer = 0b10, .mask = 0b01 };
    const friend: parts.Hitbox = .{ .layer = 0b01, .mask = 0b01 };
    try expect(parts.hitbox.canHit(bullet, enemy));
    try expect(!parts.hitbox.canHit(bullet, friend));
}

const Unit = struct {
    body: parts.Body = .{},
    sprite: parts.Sprite = .{},
    health: parts.Health = .{},
    status: parts.Status = .{},
    life: parts.Lifetime = .{},
    steer: parts.Steering = .{},
    hit: parts.Hitbox = .{},
};

// Wyhash of the final bits of `simulate`; changes only when the simulation maths change on purpose.
const golden_hash: u64 = 6765333858774294813;

fn hashBits(h: *std.hash.Wyhash, v: anytype) void {
    switch (@typeInfo(@TypeOf(v))) {
        .float => |f| h.update(std.mem.asBytes(&@as(@Int(.unsigned, f.bits), @bitCast(v)))),
        .@"struct" => |s| inline for (s.field_names) |name| hashBits(h, @field(v, name)),
        .array => for (v) |x| hashBits(h, x),
        .@"enum" => hashBits(h, @backingInt(v)),
        .bool => hashBits(h, @as(u8, @intFromBool(v))),
        .int => h.update(std.mem.asBytes(&v)),
        else => @compileError("unsupported"),
    }
}

fn simulate(units: []Unit) void {
    for (0..200) |t| {
        for (units, 0..) |*u, i| {
            if (t == 10) parts.status.apply(&u.status, .burn, 50, 0.25);
            const target: Vec2 = .{ .x = 100, .y = @floatFromInt(i) };
            var force = parts.steering.arrive(u.steer, u.body, target);
            for (units, 0..) |o, j| {
                if (i != j) force = force.add(parts.steering.separate(u.steer, u.body, o.body, if (i < j) 1 else -1));
            }
            parts.steering.apply(u.steer, &u.body, force, 1.0 / 60.0);
            parts.body.step(&u.body, parts.status.speedScale(u.status) / 60.0);
            u.health.hp -= parts.status.step(&u.status);
            parts.sprite.step(&u.sprite, 1.0 / 60.0);
            _ = parts.lifetime.step(&u.life, 1.0 / 60.0);
        }
    }
}

test "determinism: the same inputs give the same bytes" {
    var a: [8]Unit = @splat(.{ .health = .{ .hp = 100, .max = 100 }, .sprite = .{ .frames = 4, .fps = 8 } });
    for (&a, 0..) |*u, i| u.body.pos = .{ .x = @floatFromInt(i), .y = @floatFromInt(i * 2) };
    var b = a;
    simulate(&a);
    simulate(&b);
    for (a, b) |x, y| try expect(bitsEqual(x, y));
    var hasher = std.hash.Wyhash.init(0);
    for (a) |u| hashBits(&hasher, u);
    try expectEqual(golden_hash, hasher.final());
    try expect(a[0].body.pos.x > 0);
    try expect(a[0].health.hp < 100);
}

test "status: a long weak effect and a short strong one never combine" {
    var s: parts.Status = .{};
    parts.status.apply(&s, .burn, 100, 0.1);
    parts.status.apply(&s, .burn, 1, 1000);
    var total: f32 = 0;
    while (parts.status.has(s, .burn)) total += parts.status.step(&s);
    try expectEqual(@as(f32, 1000), total);
}

test "status slow power is clamped" {
    var s: parts.Status = .{};
    parts.status.apply(&s, .slow, 3, 5);
    try expectEqual(@as(f32, 1), s.slow.power);
    try expectEqual(@as(f32, 0), parts.status.speedScale(s));
}

test "sprite looping wrap never goes negative" {
    var s: parts.Sprite = .{};
    parts.sprite.play(&s, 2, 15, true);
    parts.sprite.step(&s, 0.4);
    try expect(s.time >= 0 and s.frame < 2);
}

test "sprite non-looping with negative dt" {
    var s: parts.Sprite = .{};
    parts.sprite.play(&s, 3, 10, false);
    parts.sprite.step(&s, -0.1);
    try expectEqual(@as(u16, 0), s.frame);
}

test "sprite non-looping single frame finishes" {
    var s: parts.Sprite = .{};
    parts.sprite.play(&s, 1, 10, false);
    try expect(!parts.sprite.finished(s));
    parts.sprite.step(&s, 0.05);
    try expect(!parts.sprite.finished(s));
    parts.sprite.step(&s, 0.06);
    try expect(parts.sprite.finished(s));
    try expectEqual(@as(u16, 0), s.frame);
}

test "health damage on dead or odd values" {
    var h: parts.Health = .{ .hp = -3, .max = 10, .shield = -2 };
    try expectEqual(@as(f32, 0), parts.health.damage(&h, 5));
    try expectEqual(@as(f32, -3), h.hp);
    var g: parts.Health = .{ .hp = 5, .max = 5, .shield = std.math.inf(f32) };
    try expectEqual(@as(f32, 0), parts.health.damage(&g, std.math.inf(f32)));
    try expectEqual(@as(f32, 0), g.shield);
    try expectEqual(@as(f32, 5), g.hp);
    try expectEqual(@as(f32, 5), parts.health.damage(&g, std.math.inf(f32)));
    try expectEqual(@as(f32, 0), g.hp);
    try expectEqual(@as(f32, 0), parts.health.damage(&g, std.math.nan(f32)));
}
