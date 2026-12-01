const std = @import("std");
const gabkit = @import("gabkit");
const dmath = gabkit.numeric.dmath;

pub const Vec = struct { x: f32 = 0, y: f32 = 0 };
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

/// Container capacities and the core's scale. `stock` is the 480-enemy siege the replays run; `stress` sizes the same
/// rules for a larger crowd (`zig build world-siege`). The array siege and the World siege take the same value.
pub const Caps = struct {
    enemies: usize = max_enemies,
    shots: usize = max_shots,
    effects: usize = max_effects,
    /// Multiplies the core's HP and the ward's capacity and recharge, so a crowd `scale` times larger meets a core that
    /// lasts the whole run. 1 is the stock siege.
    scale: u16 = 1,

    pub fn coreHp(comptime c: Caps) u16 {
        return max_hp * c.scale;
    }

    pub fn wardCapacity(comptime c: Caps, pattern: Pattern) u16 {
        return c.scale * @as(u16, switch (pattern) {
            .cascade, .bulwark => max_ward,
            .overdrive => 120,
        });
    }

    pub fn wardGain(comptime c: Caps, pattern: Pattern) u16 {
        return c.scale * @as(u16, switch (pattern) {
            .cascade => 7,
            .bulwark => 13,
            .overdrive => 4,
        });
    }
};

pub const stock: Caps = .{};

/// The stock siege grown to `enemies`: projectile and effect pools and the core grow by the same factor.
pub fn stress(comptime enemies: usize) Caps {
    const scale = (enemies + max_enemies - 1) / max_enemies;
    return .{
        .enemies = enemies,
        .shots = (enemies * max_shots + max_enemies - 1) / max_enemies,
        .effects = max_effects * scale,
        .scale = scale,
    };
}

pub const Enemy = struct {
    pos: Vec = .{},
    kind: EnemyKind = .scarab,
    hp: u16 = 0,
    max_hp: u16 = 0,
    serial: u32 = 0,
    chilled: u16 = 0,
    charged: u16 = 0,
    flash: u8 = 0,
    age: u32 = 0,
    attack_ready: u32 = 0,
    sway_phase: f32 = 0,
};

pub const Shot = struct {
    pos: Vec = .{},
    vel: Vec = .{},
    kind: ShotKind = .frost,
    damage: u16 = 0,
    life: u16 = 0,
    born_tick: u32 = 0,
    ignore_enemy: ?u32 = null,
};

pub const Effect = struct {
    from: Vec = .{},
    to: Vec = .{},
    kind: EffectKind = .chain,
    life: u8 = 0,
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

/// The phases of `step`, in order; `stepTimed` reports the end of each to a timer.
pub const Phase = enum { effects, ward, enemies, shots, weapons, cleanup, spawn };

/// The timer `step` passes: every lap compiles to nothing.
pub const NoTimer = struct {
    pub inline fn lap(_: *const NoTimer, comptime _: Phase) void {}
};
pub const no_timer: NoTimer = .{};

pub const Siege = SiegeOf(stock);

/// The siege on plain arrays, sized by `caps`.
pub fn SiegeOf(comptime caps: Caps) type {
    return struct {
        const Self = @This();
        pub const capacities = caps;

        rng: gabkit.Rng,
        tick: u32 = 0,
        hp: u16 = caps.coreHp(),
        ward: u16 = caps.wardCapacity(.cascade),
        pattern: Pattern,
        stats: Stats = .{},

        enemies: [caps.enemies]Enemy = undefined,
        enemy_count: usize = 0,
        shots: [caps.shots]Shot = undefined,
        shot_count: usize = 0,
        effects: [caps.effects]Effect = undefined,
        effect_count: usize = 0,

        target_population: usize = 0,
        spawn_serial: u32 = 0,
        next_frost: u32 = 1,
        next_arc: u32 = 5,
        next_shell: u32 = 9,

        pub fn init(seed: u64, enemy_count: usize, pattern: Pattern) Self {
            var siege: Self = undefined;
            siege.reset(seed, enemy_count, pattern);
            return siege;
        }

        /// `init` in place, for a siege too large to pass by value.
        pub fn reset(self: *Self, seed: u64, enemy_count: usize, pattern: Pattern) void {
            self.* = .{
                .rng = gabkit.Rng.init(seed),
                .pattern = pattern,
                .target_population = @min(enemy_count, caps.enemies),
                .ward = caps.wardCapacity(pattern),
            };
            while (self.enemy_count < self.target_population) self.spawnEnemy();
            self.updatePeaks();
        }

        pub fn step(self: *Self) void {
            self.stepTimed(&no_timer);
        }

        /// `step`, calling `timer.lap(phase)` as each phase ends.
        pub fn stepTimed(self: *Self, timer: anytype) void {
            if (self.tick >= duration or self.hp == 0) return;
            self.tick += 1;
            self.ageEffects();
            timer.lap(.effects);
            self.rechargeWard();
            timer.lap(.ward);
            self.advanceEnemies();
            timer.lap(.enemies);
            self.advanceShots();
            timer.lap(.shots);
            self.firePlayerWeapons();
            timer.lap(.weapons);
            self.removeDefeatedEnemies();
            timer.lap(.cleanup);
            while (self.enemy_count < self.target_population) self.spawnEnemy();
            self.updatePeaks();
            timer.lap(.spawn);
        }

        pub fn liveEnemies(self: *const Self) []const Enemy {
            return self.enemies[0..self.enemy_count];
        }

        pub fn liveShots(self: *const Self) []const Shot {
            return self.shots[0..self.shot_count];
        }

        pub fn liveEffects(self: *const Self) []const Effect {
            return self.effects[0..self.effect_count];
        }

        pub fn setPattern(self: *Self, pattern: Pattern) void {
            self.pattern = pattern;
            const capacity = caps.wardCapacity(pattern);
            self.ward = if (self.tick == 0) capacity else @min(self.ward, capacity);
        }

        pub fn wardFraction(self: *const Self) f32 {
            return @as(f32, @floatFromInt(self.ward)) / @as(f32, @floatFromInt(caps.wardCapacity(self.pattern)));
        }

        fn spawnEnemy(self: *Self) void {
            if (self.enemy_count >= caps.enemies) return;
            self.enemies[self.enemy_count] = newEnemy(&self.rng, self.spawn_serial, self.tick);
            self.enemy_count += 1;
            self.spawn_serial +%= 1;
        }

        fn advanceEnemies(self: *Self) void {
            for (self.enemies[0..self.enemy_count]) |*enemy| {
                if (enemy.hp == 0) continue;
                enemy.age +%= 1;
                if (enemy.chilled > 0) enemy.chilled -= 1;
                if (enemy.charged > 0) enemy.charged -= 1;
                if (enemy.flash > 0) enemy.flash -= 1;

                const h = heading(enemy.pos);
                enemy.pos = stride(enemy.pos, h, enemy.kind, enemy.chilled, enemy.age, enemy.sway_phase);

                if (self.tick < enemy.attack_ready) continue;
                enemy.attack_ready = self.tick + enemyInterval(enemy.kind);
                _ = self.launch(hostileShot(enemy.pos, h, enemy.kind, enemy.serial, enemy.sway_phase, self.tick));
            }
        }

        fn advanceShots(self: *Self) void {
            var i: usize = 0;
            while (i < self.shot_count) {
                var shot = &self.shots[i];
                if (shot.born_tick == self.tick) {
                    i += 1;
                    continue;
                }
                shot.pos = add(shot.pos, shot.vel);
                if (shot.life > 0) shot.life -= 1;

                var remove = outOfPlay(shot.pos, shot.life);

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
                    if (self.collideWithEnemy(shot.pos, shot.ignore_enemy)) |target| {
                        self.hitEnemy(target, shot.kind, shot.damage, shot.pos);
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

        fn firePlayerWeapons(self: *Self) void {
            if (self.enemy_count == 0) return;
            const intervals = weaponIntervals(self.pattern);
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

        fn launchAtTarget(self: *Self, kind: ShotKind) void {
            const target = self.chooseTarget(kind) orelse return;
            _ = self.launch(playerShot(kind, self.enemies[target].pos, self.tick));
        }

        fn chooseTarget(self: *const Self, kind: ShotKind) ?usize {
            var best: ?usize = null;
            var best_score: f32 = std.math.floatMax(f32);
            for (self.enemies[0..self.enemy_count], 0..) |*enemy, i| {
                if (enemy.hp == 0) continue;
                const score = targetScore(kind, enemy.pos, enemy.chilled, enemy.charged);
                if (best == null or score < best_score) {
                    best = i;
                    best_score = score;
                }
            }
            return best;
        }

        fn collideWithEnemy(self: *const Self, pos: Vec, ignore_enemy: ?u32) ?usize {
            for (self.enemies[0..self.enemy_count], 0..) |*enemy, i| {
                if (enemy.hp == 0) continue;
                if (ignore_enemy) |serial| {
                    if (enemy.serial == serial) continue;
                }
                const r = reach(enemy.kind);
                if (distanceSq(pos, enemy.pos) <= r * r) return i;
            }
            return null;
        }

        fn hitEnemy(self: *Self, index: usize, kind: ShotKind, damage: u16, shot_pos: Vec) void {
            const was_chilled = self.enemies[index].chilled != 0;
            const was_charged = self.enemies[index].charged != 0;
            const impact = self.enemies[index].pos;
            const dealt = self.damageEnemy(index, damage);
            if (dealt == 0) return;

            switch (kind) {
                .frost => {
                    if (self.enemies[index].hp != 0) self.enemies[index].chilled = @max(self.enemies[index].chilled, 135);
                },
                .arc => {
                    if (self.enemies[index].hp != 0) self.enemies[index].charged = @max(self.enemies[index].charged, 150);
                    self.chainFrom(index, impact, if (was_charged) 4 else 3);
                },
                .shell => {
                    self.addEffect(shot_pos, impact, .blast, 13);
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

        fn chainFrom(self: *Self, source: usize, source_pos: Vec, jumps: usize) void {
            var cursor = source_pos;
            var from = source_pos;
            var chained: usize = 0;
            while (chained < jumps) : (chained += 1) {
                var next: ?usize = null;
                var best_score: f32 = chain_range;
                for (self.enemies[0..self.enemy_count], 0..) |*enemy, i| {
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

        fn launchShards(self: *Self, source: usize, origin: Vec) void {
            const source_serial = self.enemies[source].serial;
            var selected: [2]?u32 = .{ null, null };
            var emitted: usize = 0;
            while (emitted < 2) : (emitted += 1) {
                var target: ?usize = null;
                var best: f32 = shard_range;
                for (self.enemies[0..self.enemy_count], 0..) |*enemy, i| {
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
                if (self.launch(shardShot(origin, target_pos, source_serial, self.tick))) self.stats.shards_launched += 1;
            }
        }

        fn damageEnemy(self: *Self, index: usize, damage: u16) u16 {
            const enemy = &self.enemies[index];
            if (enemy.hp == 0) return 0;
            const actual = @min(enemy.hp, damage);
            enemy.hp -= actual;
            enemy.flash = 7;
            if (enemy.hp == 0) self.stats.kills += 1;
            return actual;
        }

        fn reflectHostile(self: *Self, shot: *Shot) bool {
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

        fn outwardTarget(self: *const Self, direction: Vec) ?usize {
            var best: ?usize = null;
            var best_score: f32 = -std.math.floatMax(f32);
            for (self.enemies[0..self.enemy_count], 0..) |*enemy, i| {
                if (enemy.hp == 0) continue;
                const score = outwardScore(enemy.pos, direction) orelse continue;
                if (best == null or score > best_score) {
                    best = i;
                    best_score = score;
                }
            }
            return best;
        }

        fn rechargeWard(self: *Self) void {
            self.ward = @min(caps.wardCapacity(self.pattern), self.ward + caps.wardGain(self.pattern));
        }

        fn ageEffects(self: *Self) void {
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

        fn addEffect(self: *Self, from: Vec, to: Vec, kind: EffectKind, life: u8) void {
            if (life == 0) return;
            const effect = Effect{ .from = from, .to = to, .kind = kind, .life = life };
            if (self.effect_count < caps.effects) {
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

        fn launch(self: *Self, shot: Shot) bool {
            if (self.shot_count == caps.shots) {
                self.stats.dropped += 1;
                return false;
            }
            self.shots[self.shot_count] = shot;
            self.shot_count += 1;
            self.stats.launched += 1;
            return true;
        }

        fn removeShot(self: *Self, index: usize) void {
            self.shot_count -= 1;
            self.shots[index] = self.shots[self.shot_count];
        }

        fn removeDefeatedEnemies(self: *Self) void {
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

        fn updatePeaks(self: *Self) void {
            self.stats.peak_enemies = @max(self.stats.peak_enemies, self.enemy_count);
            self.stats.peak_shots = @max(self.stats.peak_shots, self.shot_count);
        }
    };
}

// The rules both siege variants share (this file's arrays and `world_siege.zig`): pure functions of their arguments,
// so the two stores run the same arithmetic in the same order.

/// The arc's chain and the shatter's shard search radii, squared.
pub const chain_range: f32 = 88 * 88;
pub const shard_range: f32 = 110 * 110;

/// A new enemy for spawn `serial`. Draws from `rng` in a fixed order: x and y jitter, kind, sway phase, first attack.
pub fn newEnemy(rng: *gabkit.Rng, serial: u32, tick: u32) Enemy {
    const group: usize = @intCast(serial % 4);
    const formation_slot: usize = @intCast((serial / 4) % 120);
    const cycle = (serial / 4) / 120;
    const col: f32 = @floatFromInt(formation_slot % 15);
    const row: f32 = @floatFromInt(formation_slot / 15);
    const cycle_offset: f32 = @as(f32, @floatFromInt(cycle % 3)) * 2.5;
    const jitter_x = randomSigned(rng) * 2.8;
    const jitter_y = randomSigned(rng) * 2.8;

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

    const roll = rng.below(100);
    const kind: EnemyKind = if (roll < 50) .scarab else if (roll < 80) .sentinel else .orrery;
    const hp: u16 = switch (kind) {
        .scarab => 38,
        .sentinel => 68,
        .orrery => 112,
    };
    const interval = enemyInterval(kind);
    const sway_phase: f32 = @as(f32, @floatFromInt(rng.below(6284))) / 1000;

    return .{
        .pos = pos,
        .kind = kind,
        .hp = hp,
        .max_hp = hp,
        .serial = serial,
        .attack_ready = tick + interval / 3 + @as(u32, @intCast(rng.below(interval))),
        .sway_phase = sway_phase,
    };
}

/// Toward the core, and the side direction an enemy sways along.
pub const Heading = struct { toward: Vec, side: Vec };

pub fn heading(pos: Vec) Heading {
    const toward = normalize(sub(core, pos));
    return .{ .toward = toward, .side = .{ .x = -toward.y, .y = toward.x } };
}

/// An enemy's position after one tick of walking toward the core (its timers already counted down).
pub fn stride(pos: Vec, h: Heading, kind: EnemyKind, chilled: u16, age: u32, sway_phase: f32) Vec {
    const base_pace: f32 = switch (kind) {
        .scarab => 0.19,
        .sentinel => 0.12,
        .orrery => 0.075,
    };
    const chill_multiplier: f32 = if (chilled > 0) 0.42 else 1.0;
    const pace = base_pace * chill_multiplier;
    const sway = dmath.sin(@as(f32, @floatFromInt(age)) * 0.035 + sway_phase) * 0.025;
    var next = add(pos, add(mul(h.toward, pace), mul(h.side, sway)));
    next.x = clamp(next.x, 9, field_width - 9);
    next.y = clamp(next.y, 9, field_height - 9);
    return next;
}

/// The shot an enemy at `pos` fires at the core.
pub fn hostileShot(pos: Vec, h: Heading, kind: EnemyKind, serial: u32, sway_phase: f32, tick: u32) Shot {
    const speed: f32 = switch (kind) {
        .scarab => 1.75,
        .sentinel => 2.1,
        .orrery => 2.65,
    };
    const damage: u16 = if (kind == .orrery) 2 else 1;
    const sweep: f32 = if (kind == .sentinel and (tick / 78 + serial) % 2 == 0)
        0.17 * dmath.sin(sway_phase)
    else
        0;
    return .{
        .pos = pos,
        .vel = mul(normalize(add(h.toward, mul(h.side, sweep))), speed),
        .kind = .hostile,
        .damage = damage,
        .life = 240,
        .born_tick = tick,
    };
}

/// A player weapon's shot from the core at an enemy standing at `foe`.
pub fn playerShot(kind: ShotKind, foe: Vec, tick: u32) Shot {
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
    return .{
        .pos = core,
        .vel = mul(normalize(sub(foe, core)), speed),
        .kind = kind,
        .damage = damage,
        .life = 120,
        .born_tick = tick,
    };
}

pub fn shardShot(origin: Vec, target: Vec, source_serial: u32, tick: u32) Shot {
    return .{
        .pos = origin,
        .vel = mul(normalize(sub(target, origin)), 7.4),
        .kind = .shard,
        .damage = 13,
        .life = 80,
        .born_tick = tick,
        .ignore_enemy = source_serial,
    };
}

/// Frost, arc and shell cadence in ticks for a pattern.
pub fn weaponIntervals(pattern: Pattern) [3]u32 {
    return switch (pattern) {
        .cascade => .{ 7, 10, 15 },
        .bulwark => .{ 11, 16, 25 },
        .overdrive => .{ 5, 8, 12 },
    };
}

/// A weapon's preference for an enemy: lower is better.
pub inline fn targetScore(kind: ShotKind, pos: Vec, chilled: u16, charged: u16) f32 {
    var score = distanceSq(pos, core);
    switch (kind) {
        .frost => if (chilled != 0) {
            score += 60_000;
        },
        .arc => {
            if (charged != 0) score -= 58_000;
            if (chilled != 0) score -= 32_000;
        },
        .shell => if (chilled == 0) {
            score += 85_000;
        } else {
            score -= 25_000;
        },
        else => {},
    }
    return score;
}

/// How close a shot must come to an enemy of `kind` to hit it.
pub inline fn reach(kind: EnemyKind) f32 {
    const radius: f32 = switch (kind) {
        .scarab => 9,
        .sentinel => 12,
        .orrery => 17,
    };
    return radius + 4;
}

/// A reflected shot's preference for an enemy along `direction` from the core (higher is better); null on the core.
pub inline fn outwardScore(pos: Vec, direction: Vec) ?f32 {
    const radial = sub(pos, core);
    const radius = dmath.sqrt(lengthSq(radial));
    if (radius < 1) return null;
    const alignment = dot(mul(radial, 1 / radius), direction);
    return alignment * 100 - @abs(radius - 210) * 0.12;
}

/// A shot that has left the field or run out of life.
pub inline fn outOfPlay(pos: Vec, life: u16) bool {
    return life == 0 or pos.x < -24 or pos.x > field_width + 24 or pos.y < -24 or pos.y > field_height + 24;
}

fn randomSigned(rng: *gabkit.Rng) f32 {
    const value: f32 = @floatFromInt(rng.below(2001));
    return value / 1000 - 1;
}

pub fn enemyInterval(kind: EnemyKind) u32 {
    return switch (kind) {
        .scarab => 96,
        .sentinel => 78,
        .orrery => 62,
    };
}

pub fn add(a: Vec, b: Vec) Vec {
    return .{ .x = a.x + b.x, .y = a.y + b.y };
}

pub fn sub(a: Vec, b: Vec) Vec {
    return .{ .x = a.x - b.x, .y = a.y - b.y };
}

pub fn mul(a: Vec, scalar: f32) Vec {
    return .{ .x = a.x * scalar, .y = a.y * scalar };
}

pub fn dot(a: Vec, b: Vec) f32 {
    return a.x * b.x + a.y * b.y;
}

pub fn lengthSq(v: Vec) f32 {
    return dot(v, v);
}

pub fn distanceSq(a: Vec, b: Vec) f32 {
    return lengthSq(sub(a, b));
}

pub fn normalize(v: Vec) Vec {
    const length = dmath.sqrt(lengthSq(v));
    if (length <= 0.0001) return .{ .x = 0, .y = 0 };
    return mul(v, 1 / length);
}

pub fn clamp(value: f32, low: f32, high: f32) f32 {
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
