//! The siege of `siege.zig` written on GabKit World containers, the way a game on `gabkit.world` would write it: the
//! same rules (the shared functions in `siege.zig`) and the same RNG draws, with enemies, shots and effects in
//! `world.List` or `world.Table` instead of fixed arrays. `zig build world-siege` times it against the arrays;
//! `world_siege_test.zig` proves the List form replays the array siege exactly.
//!
//! Shots and effects are transient, carry no references and are removed by swap, so they are `List`s, which keep the
//! arrays' order exactly. Enemies come in two forms:
//! - `.list`: the rules pick the *first* enemy a shot overlaps and break score ties by position, so the outcome depends
//!   on the arrays' swap-remove order. Only a `List` keeps that order, so this is the form that matches the arrays
//!   tick for tick. Nothing holds an enemy across ticks except a shard's source serial, so ids are not needed.
//! - `.table`: what a game that wants stable enemy ids would write. Freed slots are reused last-in first-out and rows
//!   never move, so slot order differs from the arrays' order after the first kill and the battle diverges (same
//!   rules, a different but equally valid fight). Timed for its cost; proven deterministic and layout independent.
//!
//! Hot searches over every enemy use `col()` loops in the column layout and `rows()` in the row layout (`col()` needs
//! columns); per-entity updates use `rows()`. With `.sweep = .dense` (Table enemies only) they use the Table's dense
//! view instead, with no per-row alive or version checks: the searches in its nested form (`denseOf(...).nextRun()`,
//! then a counted loop over the run with `row(i)`), the update with `dense().next()`. Nothing adds or removes an enemy
//! until the cleanup, which is what the view needs. Cleanup removes through the iterator (`removeCurrent`): the dense
//! view's in the dense forms, `rowsOf`'s otherwise. An enemy is passed around as its `Row` (a pointer per field), which
//! stays valid until enemies are removed at the end of the tick.
const std = @import("std");
const gabkit = @import("gabkit");
const world = gabkit.world;
const rules = @import("siege.zig");

const Vec = rules.Vec;
const Enemy = rules.Enemy;
const Shot = rules.Shot;
const Effect = rules.Effect;
const Stats = rules.Stats;
const Pattern = rules.Pattern;
const ShotKind = rules.ShotKind;
const EffectKind = rules.EffectKind;
const core = rules.core;
const add = rules.add;
const sub = rules.sub;
const mul = rules.mul;
const normalize = rules.normalize;
const distanceSq = rules.distanceSq;

pub const EnemyStore = enum { list, table };

/// How enemy searches walk a Table: its checked iterators (`col()` in columns, `rows()` in rows) or its dense view.
pub const Sweep = enum { iterator, dense };

pub const Options = struct {
    layout: world.Layout = .columns,
    enemies: EnemyStore = .list,
    sweep: Sweep = .iterator,
};

pub fn WorldSiegeOf(comptime caps: rules.Caps, comptime opts: Options) type {
    const container: world.Options = .{ .layout = opts.layout, .warn = false };
    const table = opts.enemies == .table;
    const dense = opts.sweep == .dense;
    if (dense and !table) @compileError("the dense view is a Table's");
    const columns = opts.layout == .columns;
    // Enemy searches over `col()` slices: the column layout unless the dense view replaces them.
    const enemy_cols = columns and !dense;
    const Enemies = if (table) world.TableOf(Enemy, caps.enemies, container) else world.ListOf(Enemy, caps.enemies, container);
    const Shots = world.ListOf(Shot, caps.shots, container);
    const Effects = world.ListOf(Effect, caps.effects, container);

    return struct {
        const Self = @This();
        pub const capacities = caps;
        pub const options = opts;
        /// A live enemy: a pointer to each field, valid until enemies are removed at the end of the tick.
        pub const Foe = Enemies.Row;
        const Bolt = Shots.Row;

        rng: gabkit.Rng = .{},
        tick: u32 = 0,
        hp: u16 = caps.coreHp(),
        ward: u16 = caps.wardCapacity(.cascade),
        pattern: Pattern = .cascade,
        stats: Stats = .{},

        enemies: Enemies = .{},
        shots: Shots = .{},
        effects: Effects = .{},

        target_population: usize = 0,
        spawn_serial: u32 = 0,
        next_frost: u32 = 1,
        next_arc: u32 = 5,
        next_shell: u32 = 9,

        pub fn reset(self: *Self, seed: u64, enemy_count: usize, pattern: Pattern) void {
            self.* = .{
                .rng = gabkit.Rng.init(seed),
                .pattern = pattern,
                .target_population = @min(enemy_count, caps.enemies),
                .ward = caps.wardCapacity(pattern),
            };
            while (self.enemyCount() < self.target_population) self.spawnEnemy();
            self.updatePeaks();
        }

        pub fn step(self: *Self) void {
            self.stepTimed(&rules.no_timer);
        }

        pub fn stepTimed(self: *Self, timer: anytype) void {
            if (self.tick >= rules.duration or self.hp == 0) return;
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
            while (self.enemyCount() < self.target_population) self.spawnEnemy();
            self.updatePeaks();
            timer.lap(.spawn);
        }

        pub fn enemyCount(self: *const Self) usize {
            return if (table) self.enemies.count() else self.enemies.len();
        }

        pub fn shotCount(self: *const Self) usize {
            return self.shots.len();
        }

        pub fn effectCount(self: *const Self) usize {
            return self.effects.len();
        }

        /// The enemy in slot (Table) or at index (List) `i`, which must be live.
        fn foeAt(self: *Self, i: usize) Foe {
            const n: u32 = @intCast(i);
            return if (table) self.enemies.get(self.enemies.idAt(n).?).? else self.enemies.get(n).?;
        }

        fn spawnEnemy(self: *Self) void {
            if (self.enemyCount() >= caps.enemies) return;
            const enemy = rules.newEnemy(&self.rng, self.spawn_serial, self.tick);
            _ = (if (table) self.enemies.add(enemy) else self.enemies.push(enemy)) catch unreachable;
            self.spawn_serial +%= 1;
        }

        fn advanceEnemies(self: *Self) void {
            // Launching shots adds no enemy, so the dense view holds.
            var it = if (dense) self.enemies.dense() else self.enemies.rows();
            while (it.next()) |e| {
                if (e.hp.* == 0) continue;
                e.age.* +%= 1;
                if (e.chilled.* > 0) e.chilled.* -= 1;
                if (e.charged.* > 0) e.charged.* -= 1;
                if (e.flash.* > 0) e.flash.* -= 1;

                const h = rules.heading(e.pos.*);
                e.pos.* = rules.stride(e.pos.*, h, e.kind.*, e.chilled.*, e.age.*, e.sway_phase.*);

                if (self.tick < e.attack_ready.*) continue;
                e.attack_ready.* = self.tick + rules.enemyInterval(e.kind.*);
                _ = self.launch(rules.hostileShot(e.pos.*, h, e.kind.*, e.serial.*, e.sway_phase.*, self.tick));
            }
        }

        fn advanceShots(self: *Self) void {
            // Shots launched while this runs (shards) are not visited; the arrays visit and skip them (born this tick).
            var it = self.shots.rows();
            while (it.next()) |shot| {
                if (shot.born_tick.* == self.tick) continue;
                shot.pos.* = add(shot.pos.*, shot.vel.*);
                if (shot.life.* > 0) shot.life.* -= 1;

                var remove = rules.outOfPlay(shot.pos.*, shot.life.*);

                if (!remove and shot.kind.* == .hostile and distanceSq(shot.pos.*, core) <= 46 * 46) {
                    if (self.reflectHostile(shot)) continue;
                }

                if (!remove and shot.kind.* == .hostile and distanceSq(shot.pos.*, core) <= 15 * 15) {
                    const actual = @min(self.hp, shot.damage.*);
                    self.hp -= actual;
                    if (actual > 0) {
                        self.stats.core_hits += 1;
                        self.addEffect(shot.pos.*, core, .blast, 10);
                    }
                    remove = true;
                } else if (!remove and shot.kind.* != .hostile) {
                    if (self.collideWithEnemy(shot.pos.*, shot.ignore_enemy.*)) |foe| {
                        self.hitEnemy(foe, shot.kind.*, shot.damage.*, shot.pos.*);
                        remove = true;
                    }
                }

                if (remove) it.removeCurrent();
            }
        }

        fn firePlayerWeapons(self: *Self) void {
            if (self.enemyCount() == 0) return;
            const intervals = rules.weaponIntervals(self.pattern);
            if (self.tick >= self.next_frost) {
                self.next_frost = self.tick + intervals[0];
                self.launchAtTarget(.frost);
            }
            if (self.tick >= self.next_arc) {
                self.next_arc = self.tick + intervals[1];
                self.launchAtTarget(.arc);
            }
            if (self.tick >= self.next_shell) {
                self.next_shell = self.tick + intervals[2];
                self.launchAtTarget(.shell);
            }
        }

        fn launchAtTarget(self: *Self, kind: ShotKind) void {
            const foe = self.chooseTarget(kind) orelse return;
            _ = self.launch(rules.playerShot(kind, foe.pos.*, self.tick));
        }

        fn chooseTarget(self: *Self, kind: ShotKind) ?Foe {
            var best_score: f32 = std.math.floatMax(f32);
            if (enemy_cols) {
                const e = &self.enemies;
                var best: ?usize = null;
                for (e.col(.hp), e.col(.pos), e.col(.chilled), e.col(.charged), 0..) |hp, pos, chilled, charged, i| {
                    if (hp == 0) continue;
                    const score = rules.targetScore(kind, pos, chilled, charged);
                    if (best == null or score < best_score) {
                        best = i;
                        best_score = score;
                    }
                }
                return if (best) |i| self.foeAt(i) else null;
            }
            if (dense) {
                var best: ?u32 = null;
                var d = self.enemies.denseOf(.{ .hp, .pos, .chilled, .charged });
                while (d.nextRun()) |run| for (run.start..run.end) |i| {
                    const foe = d.row(i);
                    if (foe.hp.* == 0) continue;
                    const score = rules.targetScore(kind, foe.pos.*, foe.chilled.*, foe.charged.*);
                    if (best == null or score < best_score) {
                        best = @intCast(i);
                        best_score = score;
                    }
                };
                return if (best) |i| self.foeAt(i) else null;
            }
            var best: ?Foe = null;
            var it = self.enemies.rows();
            while (it.next()) |foe| {
                if (foe.hp.* == 0) continue;
                const score = rules.targetScore(kind, foe.pos.*, foe.chilled.*, foe.charged.*);
                if (best == null or score < best_score) {
                    best = foe;
                    best_score = score;
                }
            }
            return best;
        }

        fn collideWithEnemy(self: *Self, pos: Vec, ignore_enemy: ?u32) ?Foe {
            if (enemy_cols) {
                const e = &self.enemies;
                for (e.col(.hp), e.col(.serial), e.col(.kind), e.col(.pos), 0..) |hp, serial, kind, at, i| {
                    if (hp == 0) continue;
                    if (ignore_enemy) |ignored| {
                        if (serial == ignored) continue;
                    }
                    const r = rules.reach(kind);
                    if (distanceSq(pos, at) <= r * r) return self.foeAt(i);
                }
                return null;
            }
            if (dense) {
                var d = self.enemies.denseOf(.{ .hp, .serial, .kind, .pos });
                while (d.nextRun()) |run| for (run.start..run.end) |i| {
                    const foe = d.row(i);
                    if (foe.hp.* == 0) continue;
                    if (ignore_enemy) |ignored| {
                        if (foe.serial.* == ignored) continue;
                    }
                    const r = rules.reach(foe.kind.*);
                    if (distanceSq(pos, foe.pos.*) <= r * r) return self.foeAt(@intCast(i));
                };
                return null;
            }
            var it = self.enemies.rows();
            while (it.next()) |foe| {
                if (foe.hp.* == 0) continue;
                if (ignore_enemy) |ignored| {
                    if (foe.serial.* == ignored) continue;
                }
                const r = rules.reach(foe.kind.*);
                if (distanceSq(pos, foe.pos.*) <= r * r) return foe;
            }
            return null;
        }

        fn hitEnemy(self: *Self, foe: Foe, kind: ShotKind, damage: u16, shot_pos: Vec) void {
            const was_chilled = foe.chilled.* != 0;
            const was_charged = foe.charged.* != 0;
            const impact = foe.pos.*;
            const dealt = self.damageEnemy(foe, damage);
            if (dealt == 0) return;

            switch (kind) {
                .frost => {
                    if (foe.hp.* != 0) foe.chilled.* = @max(foe.chilled.*, 135);
                },
                .arc => {
                    if (foe.hp.* != 0) foe.charged.* = @max(foe.charged.*, 150);
                    self.chainFrom(foe, impact, if (was_charged) 4 else 3);
                },
                .shell => {
                    self.addEffect(shot_pos, impact, .blast, 13);
                    if (was_chilled) {
                        foe.chilled.* = 0;
                        self.stats.shatters += 1;
                        self.addEffect(impact, impact, .shatter, 18);
                        if (foe.hp.* != 0) _ = self.damageEnemy(foe, 19);
                        self.launchShards(foe, impact);
                    }
                },
                .reflected => {
                    if (foe.hp.* != 0) foe.charged.* = @max(foe.charged.*, 150);
                },
                .shard => {
                    if (foe.hp.* != 0) foe.chilled.* = @max(foe.chilled.*, 75);
                    self.stats.shard_hits += 1;
                },
                .hostile => unreachable,
            }
        }

        /// The nearest enemy to `cursor` within `chain_range`, not `source` and not charged.
        fn chainTarget(self: *Self, source: Foe, cursor: Vec) ?Foe {
            var best_score: f32 = rules.chain_range;
            if (enemy_cols) {
                const e = &self.enemies;
                const hps = e.col(.hp);
                var next: ?usize = null;
                for (hps, e.col(.charged), e.col(.pos), 0..) |*hp, charged, pos, i| {
                    if (hp == source.hp or hp.* == 0 or charged != 0) continue;
                    const d2 = distanceSq(cursor, pos);
                    if (d2 < best_score) {
                        best_score = d2;
                        next = i;
                    }
                }
                return if (next) |i| self.foeAt(i) else null;
            }
            if (dense) {
                var next: ?u32 = null;
                var d = self.enemies.denseOf(.{ .hp, .charged, .pos });
                while (d.nextRun()) |run| for (run.start..run.end) |i| {
                    const foe = d.row(i);
                    if (foe.hp == source.hp or foe.hp.* == 0 or foe.charged.* != 0) continue;
                    const d2 = distanceSq(cursor, foe.pos.*);
                    if (d2 < best_score) {
                        best_score = d2;
                        next = @intCast(i);
                    }
                };
                return if (next) |i| self.foeAt(i) else null;
            }
            var next: ?Foe = null;
            var it = self.enemies.rows();
            while (it.next()) |foe| {
                if (foe.hp == source.hp or foe.hp.* == 0 or foe.charged.* != 0) continue;
                const d2 = distanceSq(cursor, foe.pos.*);
                if (d2 < best_score) {
                    best_score = d2;
                    next = foe;
                }
            }
            return next;
        }

        fn chainFrom(self: *Self, source: Foe, source_pos: Vec, jumps: usize) void {
            var cursor = source_pos;
            var from = source_pos;
            var chained: usize = 0;
            while (chained < jumps) : (chained += 1) {
                const target = self.chainTarget(source, cursor) orelse break;
                const target_pos = target.pos.*;
                const dealt = self.damageEnemy(target, 11);
                if (dealt == 0) break;
                if (target.hp.* != 0) target.charged.* = 150;
                self.stats.chains += 1;
                self.addEffect(from, target_pos, .chain, 14);
                cursor = target_pos;
                from = target_pos;
            }
        }

        /// The nearest enemy to `origin` within `shard_range`, not the source and not already picked.
        fn shardTarget(self: *Self, source_serial: u32, selected: [2]?u32, origin: Vec) ?Foe {
            var best: f32 = rules.shard_range;
            if (enemy_cols) {
                const e = &self.enemies;
                var target: ?usize = null;
                for (e.col(.serial), e.col(.hp), e.col(.pos), 0..) |serial, hp, pos, i| {
                    if (serial == source_serial or hp == 0) continue;
                    if (selected[0] == serial or selected[1] == serial) continue;
                    const d2 = distanceSq(origin, pos);
                    if (d2 < best) {
                        best = d2;
                        target = i;
                    }
                }
                return if (target) |i| self.foeAt(i) else null;
            }
            if (dense) {
                var target: ?u32 = null;
                var d = self.enemies.denseOf(.{ .serial, .hp, .pos });
                while (d.nextRun()) |run| for (run.start..run.end) |i| {
                    const foe = d.row(i);
                    if (foe.serial.* == source_serial or foe.hp.* == 0) continue;
                    if (selected[0] == foe.serial.* or selected[1] == foe.serial.*) continue;
                    const d2 = distanceSq(origin, foe.pos.*);
                    if (d2 < best) {
                        best = d2;
                        target = @intCast(i);
                    }
                };
                return if (target) |i| self.foeAt(i) else null;
            }
            var target: ?Foe = null;
            var it = self.enemies.rows();
            while (it.next()) |foe| {
                if (foe.serial.* == source_serial or foe.hp.* == 0) continue;
                if (selected[0] == foe.serial.* or selected[1] == foe.serial.*) continue;
                const d2 = distanceSq(origin, foe.pos.*);
                if (d2 < best) {
                    best = d2;
                    target = foe;
                }
            }
            return target;
        }

        fn launchShards(self: *Self, source: Foe, origin: Vec) void {
            const source_serial = source.serial.*;
            var selected: [2]?u32 = .{ null, null };
            var emitted: usize = 0;
            while (emitted < 2) : (emitted += 1) {
                const target = self.shardTarget(source_serial, selected, origin) orelse break;
                const target_pos = target.pos.*;
                selected[emitted] = target.serial.*;
                if (self.launch(rules.shardShot(origin, target_pos, source_serial, self.tick))) self.stats.shards_launched += 1;
            }
        }

        fn damageEnemy(self: *Self, foe: Foe, damage: u16) u16 {
            if (foe.hp.* == 0) return 0;
            const actual = @min(foe.hp.*, damage);
            foe.hp.* -= actual;
            foe.flash.* = 7;
            if (foe.hp.* == 0) self.stats.kills += 1;
            return actual;
        }

        fn reflectHostile(self: *Self, shot: Bolt) bool {
            if (self.ward < shot.damage.*) return false;
            self.ward -= shot.damage.*;
            const start = shot.pos.*;
            const outward = normalize(mul(shot.vel.*, -1));
            const target = self.outwardTarget(outward);
            const aimed = if (target) |foe| foe.pos.* else add(core, mul(outward, 200));
            shot.kind.* = .reflected;
            shot.damage.* = @max(shot.damage.*, 15);
            shot.vel.* = mul(normalize(sub(aimed, shot.pos.*)), 6.2);
            shot.life.* = 110;
            self.stats.reflects += 1;
            self.addEffect(start, core, .reflect, 9);
            return true;
        }

        fn outwardTarget(self: *Self, direction: Vec) ?Foe {
            var best_score: f32 = -std.math.floatMax(f32);
            if (enemy_cols) {
                const e = &self.enemies;
                var best: ?usize = null;
                for (e.col(.hp), e.col(.pos), 0..) |hp, pos, i| {
                    if (hp == 0) continue;
                    const score = rules.outwardScore(pos, direction) orelse continue;
                    if (best == null or score > best_score) {
                        best = i;
                        best_score = score;
                    }
                }
                return if (best) |i| self.foeAt(i) else null;
            }
            if (dense) {
                var best: ?u32 = null;
                var d = self.enemies.denseOf(.{ .hp, .pos });
                while (d.nextRun()) |run| for (run.start..run.end) |i| {
                    const foe = d.row(i);
                    if (foe.hp.* == 0) continue;
                    const score = rules.outwardScore(foe.pos.*, direction) orelse continue;
                    if (best == null or score > best_score) {
                        best = @intCast(i);
                        best_score = score;
                    }
                };
                return if (best) |i| self.foeAt(i) else null;
            }
            var best: ?Foe = null;
            var it = self.enemies.rows();
            while (it.next()) |foe| {
                if (foe.hp.* == 0) continue;
                const score = rules.outwardScore(foe.pos.*, direction) orelse continue;
                if (best == null or score > best_score) {
                    best = foe;
                    best_score = score;
                }
            }
            return best;
        }

        fn rechargeWard(self: *Self) void {
            self.ward = @min(caps.wardCapacity(self.pattern), self.ward + caps.wardGain(self.pattern));
        }

        fn ageEffects(self: *Self) void {
            var it = self.effects.rowsOf(.{.life});
            while (it.next()) |effect| {
                if (effect.life.* > 0) effect.life.* -= 1;
                if (effect.life.* == 0) it.removeCurrent();
            }
        }

        fn addEffect(self: *Self, from: Vec, to: Vec, kind: EffectKind, life: u8) void {
            if (life == 0) return;
            const effect = Effect{ .from = from, .to = to, .kind = kind, .life = life };
            if (self.effects.push(effect)) |_| return else |_| {}
            // Full: the effect closest to fading (the first of equals) makes room.
            var shortest: u32 = 0;
            if (columns) {
                const lives = self.effects.col(.life);
                for (lives[1..], 1..) |existing, i| {
                    if (existing < lives[shortest]) shortest = @intCast(i);
                }
            } else {
                var lowest: u8 = 0;
                var i: u32 = 0;
                var it = self.effects.rowsOf(.{.life});
                while (it.next()) |existing| : (i += 1) {
                    if (i == 0 or existing.life.* < lowest) {
                        shortest = i;
                        lowest = existing.life.*;
                    }
                }
            }
            const slot = self.effects.get(shortest).?;
            slot.from.* = effect.from;
            slot.to.* = effect.to;
            slot.kind.* = effect.kind;
            slot.life.* = effect.life;
        }

        fn launch(self: *Self, shot: Shot) bool {
            _ = self.shots.push(shot) catch {
                self.stats.dropped += 1;
                return false;
            };
            self.stats.launched += 1;
            return true;
        }

        fn removeDefeatedEnemies(self: *Self) void {
            // Removing the current row is the one removal the dense view allows.
            var it = if (dense) self.enemies.denseOf(.{.hp}) else self.enemies.rowsOf(.{.hp});
            while (it.next()) |foe| {
                if (foe.hp.* == 0) it.removeCurrent();
            }
        }

        fn updatePeaks(self: *Self) void {
            self.stats.peak_enemies = @max(self.stats.peak_enemies, self.enemyCount());
            self.stats.peak_shots = @max(self.stats.peak_shots, self.shotCount());
        }
    };
}

/// The replay's state hash (`replay.zig`, `hashSiege`), folded after every tick: tick, core, ward, each enemy's position
/// and HP and each shot's position in container order, and the totals. Works on both siege forms, so a World siege that
/// matches the arrays reaches `golden.siege.state_hash`.
pub const Digest = struct {
    state: std.hash.Fnv1a_64 = .init(),

    fn add(self: *Digest, value: anytype) void {
        const T = @TypeOf(value);
        const bits: u64 = switch (@typeInfo(T)) {
            .float => @as(u32, @bitCast(@as(f32, value))),
            else => value,
        };
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, bits, .little);
        self.state.update(&bytes);
    }

    pub fn fold(self: *Digest, sim: anytype) void {
        self.add(sim.tick);
        self.add(sim.hp);
        self.add(sim.ward);
        if (@hasDecl(@TypeOf(sim.*), "liveEnemies")) {
            for (sim.liveEnemies()) |enemy| {
                self.add(enemy.pos.x);
                self.add(enemy.pos.y);
                self.add(enemy.hp);
            }
            for (sim.liveShots()) |shot| {
                self.add(shot.pos.x);
                self.add(shot.pos.y);
            }
        } else {
            var enemies = sim.enemies.rowsOf(.{ .pos, .hp });
            while (enemies.next()) |enemy| {
                self.add(enemy.pos.x);
                self.add(enemy.pos.y);
                self.add(enemy.hp.*);
            }
            var shots = sim.shots.rowsOf(.{.pos});
            while (shots.next()) |shot| {
                self.add(shot.pos.x);
                self.add(shot.pos.y);
            }
        }
        const s = sim.stats;
        self.add(s.kills);
        self.add(s.launched);
        self.add(s.chains);
        self.add(s.shatters);
        self.add(s.reflects);
    }

    pub fn final(self: *Digest) u64 {
        return self.state.final();
    }
};
