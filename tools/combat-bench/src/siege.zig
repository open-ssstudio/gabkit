const std = @import("std");
const gabkit = @import("gabkit");
const dmath = gabkit.numeric.dmath;

pub const Vec = struct { x: f32, y: f32 };
pub const core: Vec = .{ .x = 300, .y = 263 };
pub const field_width = 600;
pub const field_height = 526;
pub const duration: u32 = 1200;
pub const max_hp: u16 = 1000;
pub const max_ward: u16 = 240;

pub const Pattern = enum { cascade, bulwark, overdrive };
pub const EnemyKind = enum { scarab, sentinel, orrery };
pub const ShotKind = enum { frost, arc, shell, hostile, reflected, shard };
pub const EffectKind = enum { chain, shatter, reflect, blast };

pub const max_enemies = 480;
pub const max_shots = 2048;
pub const max_effects = 128;

pub const Enemy = struct {
    pos: Vec,
    kind: EnemyKind,
    hp: u16,
    max_hp: u16,
    serial: u32 = 0,
    chilled: u16 = 0,
    charged: u16 = 0,
    flash: u8 = 0,
    age: u32 = 0,
    attack_ready: u32 = 0,
    sway_phase: f32 = 0,
};

pub const Shot = struct {
    pos: Vec,
    vel: Vec,
    kind: ShotKind,
    damage: u16,
    life: u16,
    born_tick: u32 = 0,
    ignore_enemy: ?u32 = null,
};

pub const Effect = struct {
    from: Vec,
    to: Vec,
    kind: EffectKind,
    life: u8,
};

pub const Stats = struct {
    kills: u32 = 0,
    launched: u32 = 0,
    chains: u32 = 0,
    shatters: u32 = 0,
    reflects: u32 = 0,
    dropped: u32 = 0,
    core_hits: u32 = 0,
    shards_launched: u32 = 0,
    shard_hits: u32 = 0,
    peak_enemies: usize = 0,
    peak_shots: usize = 0,
};

pub const Siege = struct {
    rng: gabkit.Rng,
    tick: u32 = 0,
    hp: u16 = max_hp,
    ward: u16 = max_ward,
    pattern: Pattern,
    stats: Stats = .{},

    enemies: [max_enemies]Enemy = undefined,
    enemy_count: usize = 0,
    shots: [max_shots]Shot = undefined,
    shot_count: usize = 0,
    effects: [max_effects]Effect = undefined,
    effect_count: usize = 0,

    target_population: usize = 0,
    spawn_serial: u32 = 0,
    next_frost: u32 = 1,
    next_arc: u32 = 5,
    next_shell: u32 = 9,

    pub fn init(seed: u64, enemy_count: usize, pattern: Pattern) Siege {
        var siege = Siege{
            .rng = gabkit.Rng.init(seed),
            .pattern = pattern,
            .target_population = @min(enemy_count, max_enemies),
            .ward = wardCapacity(pattern),
        };
        while (siege.enemy_count < siege.target_population) siege.spawnEnemy();
        siege.updatePeaks();
        return siege;
    }

    pub fn step(self: *Siege) void {
        if (self.tick >= duration or self.hp == 0) return;
        self.tick += 1;
        self.ageEffects();
        self.rechargeWard();
        self.advanceEnemies();
        self.advanceShots();
        self.firePlayerWeapons();
        self.removeDefeatedEnemies();
        while (self.enemy_count < self.target_population) self.spawnEnemy();
        self.updatePeaks();
    }

    pub fn liveEnemies(self: *const Siege) []const Enemy {
        return self.enemies[0..self.enemy_count];
    }

    pub fn liveShots(self: *const Siege) []const Shot {
        return self.shots[0..self.shot_count];
    }

    pub fn liveEffects(self: *const Siege) []const Effect {
        return self.effects[0..self.effect_count];
    }

    pub fn setPattern(self: *Siege, pattern: Pattern) void {
        self.pattern = pattern;
        const capacity = wardCapacity(pattern);
        self.ward = if (self.tick == 0) capacity else @min(self.ward, capacity);
    }

    pub fn wardFraction(self: *const Siege) f32 {
        return @as(f32, @floatFromInt(self.ward)) / @as(f32, @floatFromInt(wardCapacity(self.pattern)));
    }

    fn spawnEnemy(self: *Siege) void {
        if (self.enemy_count >= max_enemies) return;

        const serial = self.spawn_serial;
        const group: usize = @intCast(serial % 4);
        const formation_slot: usize = @intCast((serial / 4) % 120);
        const cycle = (serial / 4) / 120;
        const col: f32 = @floatFromInt(formation_slot % 15);
        const row: f32 = @floatFromInt(formation_slot / 15);
        const cycle_offset: f32 = @as(f32, @floatFromInt(cycle % 3)) * 2.5;
        const jitter_x = self.randomSigned() * 2.8;
        const jitter_y = self.randomSigned() * 2.8;

        var pos: Vec = switch (group) {
            0 => .{ .x = 35 + col * 9.4, .y = 42 + row * 11.4 },
            1 => .{ .x = 423 + col * 9.2, .y = 44 + row * 11.2 },
            2 => .{ .x = 37 + col * 9.3, .y = 371 + row * 10.6 },
            else => .{ .x = 420 + col * 9.2, .y = 369 + row * 10.7 },
        };
        if (group == 0 or group == 2) {
            pos.x += cycle_offset;
        } else {
            pos.x -= cycle_offset;
        }
        if (group < 2) {
            pos.y += cycle_offset;
        } else {
            pos.y -= cycle_offset;
        }
        pos.x = clamp(pos.x + jitter_x, 12, field_width - 12);
        pos.y = clamp(pos.y + jitter_y, 12, field_height - 12);

        const roll = self.rng.below(100);
        const kind: EnemyKind = if (roll < 50) .scarab else if (roll < 80) .sentinel else .orrery;
        const hp: u16 = switch (kind) {
            .scarab => 38,
            .sentinel => 68,
            .orrery => 112,
        };
        const interval = enemyInterval(kind);
        const sway_phase: f32 = @as(f32, @floatFromInt(self.rng.below(6284))) / 1000;

        self.enemies[self.enemy_count] = .{
            .pos = pos,
            .kind = kind,
            .hp = hp,
            .max_hp = hp,
            .serial = serial,
            .attack_ready = self.tick + interval / 3 + @as(u32, @intCast(self.rng.below(interval))),
            .sway_phase = sway_phase,
        };
        self.enemy_count += 1;
        self.spawn_serial +%= 1;
    }

    fn advanceEnemies(self: *Siege) void {
        for (self.enemies[0..self.enemy_count]) |*enemy| {
            if (enemy.hp == 0) continue;
            enemy.age +%= 1;
            if (enemy.chilled > 0) enemy.chilled -= 1;
            if (enemy.charged > 0) enemy.charged -= 1;
            if (enemy.flash > 0) enemy.flash -= 1;

            const toward = normalize(sub(core, enemy.pos));
            const side = Vec{ .x = -toward.y, .y = toward.x };
            const base_pace: f32 = switch (enemy.kind) {
                .scarab => 0.19,
                .sentinel => 0.12,
                .orrery => 0.075,
            };
            const chill_multiplier: f32 = if (enemy.chilled > 0) 0.42 else 1.0;
            const pace = base_pace * chill_multiplier;
            const sway = dmath.sin(@as(f32, @floatFromInt(enemy.age)) * 0.035 + enemy.sway_phase) * 0.025;
            enemy.pos = add(enemy.pos, add(mul(toward, pace), mul(side, sway)));
            enemy.pos.x = clamp(enemy.pos.x, 9, field_width - 9);
            enemy.pos.y = clamp(enemy.pos.y, 9, field_height - 9);

            if (self.tick < enemy.attack_ready) continue;
            enemy.attack_ready = self.tick + enemyInterval(enemy.kind);
            const speed: f32 = switch (enemy.kind) {
                .scarab => 1.75,
                .sentinel => 2.1,
                .orrery => 2.65,
            };
            const damage: u16 = if (enemy.kind == .orrery) 2 else 1;
            const sweep: f32 = if (enemy.kind == .sentinel and (self.tick / 78 + enemy.serial) % 2 == 0)
                0.17 * dmath.sin(enemy.sway_phase)
            else
                0;
            _ = self.launch(.{
                .pos = enemy.pos,
                .vel = mul(normalize(add(toward, mul(side, sweep))), speed),
                .kind = .hostile,
                .damage = damage,
                .life = 240,
                .born_tick = self.tick,
            });
        }
    }

    fn advanceShots(self: *Siege) void {
        var i: usize = 0;
        while (i < self.shot_count) {
            var shot = &self.shots[i];
            if (shot.born_tick == self.tick) {
                i += 1;
                continue;
            }
            shot.pos = add(shot.pos, shot.vel);
            if (shot.life > 0) shot.life -= 1;

            var remove = shot.life == 0 or shot.pos.x < -24 or shot.pos.x > field_width + 24 or
                shot.pos.y < -24 or shot.pos.y > field_height + 24;

            if (!remove and shot.kind == .hostile and distanceSq(shot.pos, core) <= 46 * 46) {
                if (self.reflectHostile(shot)) {
                    i += 1;
                    continue;
                }
            }

            if (!remove and shot.kind == .hostile and distanceSq(shot.pos, core) <= 15 * 15) {
                const actual = @min(self.hp, shot.damage);
                self.hp -= actual;
                if (actual > 0) {
                    self.stats.core_hits += 1;
                    self.addEffect(shot.pos, core, .blast, 10);
                }
                remove = true;
            } else if (!remove and shot.kind != .hostile) {
                if (self.collideWithEnemy(shot.*)) |target| {
                    self.hitEnemy(target, shot.*);
                    remove = true;
                }
            }

            if (remove) {
                self.removeShot(i);
            } else {
                i += 1;
            }
        }
    }

    fn firePlayerWeapons(self: *Siege) void {
        if (self.enemy_count == 0) return;
        const intervals: [3]u32 = switch (self.pattern) {
            .cascade => .{ 7, 10, 15 },
            .bulwark => .{ 11, 16, 25 },
            .overdrive => .{ 5, 8, 12 },
        };
        const frost_interval = intervals[0];
        const arc_interval = intervals[1];
        const shell_interval = intervals[2];

        if (self.tick >= self.next_frost) {
            self.next_frost = self.tick + frost_interval;
            self.launchAtTarget(.frost);
        }
        if (self.tick >= self.next_arc) {
            self.next_arc = self.tick + arc_interval;
            self.launchAtTarget(.arc);
        }
        if (self.tick >= self.next_shell) {
            self.next_shell = self.tick + shell_interval;
            self.launchAtTarget(.shell);
        }
    }

    fn launchAtTarget(self: *Siege, kind: ShotKind) void {
        const target = self.chooseTarget(kind) orelse return;
        const foe = self.enemies[target];
        const speed: f32 = switch (kind) {
            .frost => 7.8,
            .arc => 9.6,
            .shell => 5.8,
            else => unreachable,
        };
        const damage: u16 = switch (kind) {
            .frost => 19,
            .arc => 15,
            .shell => 27,
            else => unreachable,
        };
        _ = self.launch(.{
            .pos = core,
            .vel = mul(normalize(sub(foe.pos, core)), speed),
            .kind = kind,
            .damage = damage,
            .life = 120,
            .born_tick = self.tick,
        });
    }

    fn chooseTarget(self: *const Siege, kind: ShotKind) ?usize {
        var best: ?usize = null;
        var best_score: f32 = std.math.floatMax(f32);
        for (self.enemies[0..self.enemy_count], 0..) |enemy, i| {
            if (enemy.hp == 0) continue;
            var score = distanceSq(enemy.pos, core);
            switch (kind) {
                .frost => if (enemy.chilled != 0) {
                    score += 60_000;
                },
                .arc => {
                    if (enemy.charged != 0) score -= 58_000;
                    if (enemy.chilled != 0) score -= 32_000;
                },
                .shell => if (enemy.chilled == 0) {
                    score += 85_000;
                } else {
                    score -= 25_000;
                },
                else => {},
            }
            if (best == null or score < best_score) {
                best = i;
                best_score = score;
            }
        }
        return best;
    }

    fn collideWithEnemy(self: *const Siege, shot: Shot) ?usize {
        for (self.enemies[0..self.enemy_count], 0..) |enemy, i| {
            if (enemy.hp == 0) continue;
            if (shot.ignore_enemy) |serial| {
                if (enemy.serial == serial) continue;
            }
            const radius: f32 = switch (enemy.kind) {
                .scarab => 9,
                .sentinel => 12,
                .orrery => 17,
            };
            const reach = radius + 4;
            if (distanceSq(shot.pos, enemy.pos) <= reach * reach) return i;
        }
        return null;
    }

    fn hitEnemy(self: *Siege, index: usize, shot: Shot) void {
        const was_chilled = self.enemies[index].chilled != 0;
        const was_charged = self.enemies[index].charged != 0;
        const impact = self.enemies[index].pos;
        const dealt = self.damageEnemy(index, shot.damage);
        if (dealt == 0) return;

        switch (shot.kind) {
            .frost => {
                if (self.enemies[index].hp != 0) self.enemies[index].chilled = @max(self.enemies[index].chilled, 135);
            },
            .arc => {
                if (self.enemies[index].hp != 0) self.enemies[index].charged = @max(self.enemies[index].charged, 150);
                self.chainFrom(index, impact, if (was_charged) 4 else 3);
            },
            .shell => {
                self.addEffect(shot.pos, impact, .blast, 13);
                if (was_chilled) {
                    self.enemies[index].chilled = 0;
                    self.stats.shatters += 1;
                    self.addEffect(impact, impact, .shatter, 18);
                    if (self.enemies[index].hp != 0) _ = self.damageEnemy(index, 19);
                    self.launchShards(index, impact);
                }
            },
            .reflected => {
                if (self.enemies[index].hp != 0) self.enemies[index].charged = @max(self.enemies[index].charged, 150);
            },
            .shard => {
                if (self.enemies[index].hp != 0) self.enemies[index].chilled = @max(self.enemies[index].chilled, 75);
                self.stats.shard_hits += 1;
            },
            .hostile => unreachable,
        }
    }

    fn chainFrom(self: *Siege, source: usize, source_pos: Vec, jumps: usize) void {
        var cursor = source_pos;
        var from = source_pos;
        var chained: usize = 0;
        while (chained < jumps) : (chained += 1) {
            var next: ?usize = null;
            var best_score: f32 = 88 * 88;
            for (self.enemies[0..self.enemy_count], 0..) |enemy, i| {
                if (i == source or enemy.hp == 0 or enemy.charged != 0) continue;
                const d2 = distanceSq(cursor, enemy.pos);
                if (d2 < best_score) {
                    best_score = d2;
                    next = i;
                }
            }
            const target = next orelse break;
            const target_pos = self.enemies[target].pos;
            const dealt = self.damageEnemy(target, 11);
            if (dealt == 0) break;
            if (self.enemies[target].hp != 0) self.enemies[target].charged = 150;
            self.stats.chains += 1;
            self.addEffect(from, target_pos, .chain, 14);
            cursor = target_pos;
            from = target_pos;
        }
    }

    fn launchShards(self: *Siege, source: usize, origin: Vec) void {
        const source_serial = self.enemies[source].serial;
        var selected: [2]?u32 = .{ null, null };
        var emitted: usize = 0;
        while (emitted < 2) : (emitted += 1) {
            var target: ?usize = null;
            var best: f32 = 110 * 110;
            for (self.enemies[0..self.enemy_count], 0..) |enemy, i| {
                if (enemy.serial == source_serial or enemy.hp == 0) continue;
                if (selected[0] == enemy.serial or selected[1] == enemy.serial) continue;
                const d2 = distanceSq(origin, enemy.pos);
                if (d2 < best) {
                    best = d2;
                    target = i;
                }
            }
            const target_index = target orelse break;
            const target_pos = self.enemies[target_index].pos;
            selected[emitted] = self.enemies[target_index].serial;
            if (self.launch(.{
                .pos = origin,
                .vel = mul(normalize(sub(target_pos, origin)), 7.4),
                .kind = .shard,
                .damage = 13,
                .life = 80,
                .born_tick = self.tick,
                .ignore_enemy = source_serial,
            })) self.stats.shards_launched += 1;
        }
    }

    fn damageEnemy(self: *Siege, index: usize, damage: u16) u16 {
        const enemy = &self.enemies[index];
        if (enemy.hp == 0) return 0;
        const actual = @min(enemy.hp, damage);
        enemy.hp -= actual;
        enemy.flash = 7;
        if (enemy.hp == 0) self.stats.kills += 1;
        return actual;
    }

    fn reflectHostile(self: *Siege, shot: *Shot) bool {
        if (self.ward < shot.damage) return false;
        self.ward -= shot.damage;
        const start = shot.pos;
        const outward = normalize(mul(shot.vel, -1));
        const target = self.outwardTarget(outward);
        const aimed = if (target) |i| self.enemies[i].pos else add(core, mul(outward, 200));
        shot.kind = .reflected;
        shot.damage = @max(shot.damage, 15);
        shot.vel = mul(normalize(sub(aimed, shot.pos)), 6.2);
        shot.life = 110;
        self.stats.reflects += 1;
        self.addEffect(start, core, .reflect, 9);
        return true;
    }

    fn outwardTarget(self: *const Siege, direction: Vec) ?usize {
        var best: ?usize = null;
        var best_score: f32 = -std.math.floatMax(f32);
        for (self.enemies[0..self.enemy_count], 0..) |enemy, i| {
            if (enemy.hp == 0) continue;
            const radial = sub(enemy.pos, core);
            const radius = dmath.sqrt(lengthSq(radial));
            if (radius < 1) continue;
            const alignment = dot(mul(radial, 1 / radius), direction);
            const score = alignment * 100 - @abs(radius - 210) * 0.12;
            if (best == null or score > best_score) {
                best = i;
                best_score = score;
            }
        }
        return best;
    }

    fn rechargeWard(self: *Siege) void {
        const gain: u16 = switch (self.pattern) {
            .cascade => 7,
            .bulwark => 13,
            .overdrive => 4,
        };
        self.ward = @min(wardCapacity(self.pattern), self.ward + gain);
    }

    fn ageEffects(self: *Siege) void {
        var i: usize = 0;
        while (i < self.effect_count) {
            if (self.effects[i].life > 0) self.effects[i].life -= 1;
            if (self.effects[i].life == 0) {
                self.effect_count -= 1;
                self.effects[i] = self.effects[self.effect_count];
            } else {
                i += 1;
            }
        }
    }

    fn addEffect(self: *Siege, from: Vec, to: Vec, kind: EffectKind, life: u8) void {
        if (life == 0) return;
        const effect = Effect{ .from = from, .to = to, .kind = kind, .life = life };
        if (self.effect_count < max_effects) {
            self.effects[self.effect_count] = effect;
            self.effect_count += 1;
            return;
        }
        var shortest: usize = 0;
        for (self.effects[1..self.effect_count], 1..) |existing, i| {
            if (existing.life < self.effects[shortest].life) shortest = i;
        }
        self.effects[shortest] = effect;
    }

    fn launch(self: *Siege, shot: Shot) bool {
        if (self.shot_count == max_shots) {
            self.stats.dropped += 1;
            return false;
        }
        self.shots[self.shot_count] = shot;
        self.shot_count += 1;
        self.stats.launched += 1;
        return true;
    }

    fn removeShot(self: *Siege, index: usize) void {
        self.shot_count -= 1;
        self.shots[index] = self.shots[self.shot_count];
    }

    fn removeDefeatedEnemies(self: *Siege) void {
        var i: usize = 0;
        while (i < self.enemy_count) {
            if (self.enemies[i].hp == 0) {
                self.enemy_count -= 1;
                self.enemies[i] = self.enemies[self.enemy_count];
            } else {
                i += 1;
            }
        }
    }

    fn updatePeaks(self: *Siege) void {
        self.stats.peak_enemies = @max(self.stats.peak_enemies, self.enemy_count);
        self.stats.peak_shots = @max(self.stats.peak_shots, self.shot_count);
    }

    fn randomSigned(self: *Siege) f32 {
        const value: f32 = @floatFromInt(self.rng.below(2001));
        return value / 1000 - 1;
    }

    fn wardCapacity(pattern: Pattern) u16 {
        return switch (pattern) {
            .cascade, .bulwark => max_ward,
            .overdrive => 120,
        };
    }
};

fn enemyInterval(kind: EnemyKind) u32 {
    return switch (kind) {
        .scarab => 96,
        .sentinel => 78,
        .orrery => 62,
    };
}

fn add(a: Vec, b: Vec) Vec {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

fn sub(a: Vec, b: Vec) Vec {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

fn mul(a: Vec, scalar: f32) Vec {
    return .{ .x = a.x * scalar, .y = a.y * scalar };
}

fn dot(a: Vec, b: Vec) f32 {
    return a.x * b.x + a.y * b.y;
}

fn lengthSq(v: Vec) f32 {
    return dot(v, v);
}

fn distanceSq(a: Vec, b: Vec) f32 {
    return lengthSq(sub(a, b));
}

fn normalize(v: Vec) Vec {
    const length = dmath.sqrt(lengthSq(v));
    if (length <= 0.0001) return .{ .x = 0, .y = 0 };
    return mul(v, 1 / length);
}

fn clamp(value: f32, low: f32, high: f32) f32 {
    return @min(high, @max(low, value));
}

test "same seed produces identical siege state and live actors" {
    var a = Siege.init(0x51e9e, 240, .cascade);
    var b = Siege.init(0x51e9e, 240, .cascade);
    for (0..duration) |_| {
        a.step();
        b.step();
    }
    try std.testing.expectEqual(a.tick, b.tick);
    try std.testing.expectEqual(a.hp, b.hp);
    try std.testing.expectEqual(a.ward, b.ward);
    try std.testing.expect(std.meta.eql(a.stats, b.stats));
    try std.testing.expectEqual(a.liveEnemies().len, b.liveEnemies().len);
    for (a.liveEnemies(), b.liveEnemies()) |left, right| try std.testing.expect(std.meta.eql(left, right));
    try std.testing.expectEqual(a.liveShots().len, b.liveShots().len);
    for (a.liveShots(), b.liveShots()) |left, right| try std.testing.expect(std.meta.eql(left, right));
    try std.testing.expectEqual(a.liveEffects().len, b.liveEffects().len);
    for (a.liveEffects(), b.liveEffects()) |left, right| try std.testing.expect(std.meta.eql(left, right));
}

test "480 foe stress replay sustains interactions without dropping emissions" {
    var siege = Siege.init(0xc45cade, 480, .cascade);
    try std.testing.expectEqual(@as(usize, 480), siege.liveEnemies().len);
    for (0..duration) |_| siege.step();

    try std.testing.expectEqual(duration, siege.tick);
    try std.testing.expect(siege.hp > 0);
    try std.testing.expect(siege.stats.kills > 0);
    try std.testing.expect(siege.stats.launched > 0);
    try std.testing.expect(siege.stats.chains > 0);
    try std.testing.expect(siege.stats.shatters > 0);
    try std.testing.expect(siege.stats.reflects > 0);
    try std.testing.expect(siege.stats.shards_launched > 0);
    try std.testing.expect(siege.stats.shard_hits > 0);
    try std.testing.expectEqual(@as(u32, 0), siege.stats.dropped);
    try std.testing.expect(siege.stats.peak_enemies >= 400);
    try std.testing.expect(siege.stats.peak_shots >= 500);
    try std.testing.expect(siege.stats.peak_shots <= 1200);
    try std.testing.expectEqual(@as(usize, 480), siege.liveEnemies().len);
}

test "benchmark population presets stay within the bounded actor pool" {
    inline for (.{ 240, 360, 480 }) |count| {
        var siege = Siege.init(1234 + count, count, .cascade);
        try std.testing.expectEqual(@as(usize, count), siege.liveEnemies().len);
        try std.testing.expect(siege.liveShots().len == 0);
        siege.step();
        try std.testing.expect(siege.liveEnemies().len <= max_enemies);
        try std.testing.expect(siege.liveShots().len <= max_shots);
    }
}
