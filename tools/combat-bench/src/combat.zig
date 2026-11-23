const std = @import("std");
const gabkit = @import("gabkit");

pub const hz = 60;
pub const cells = 9;
pub const max_hp = 180;
pub const max_shield = 25;
pub const default_seed = 1234;

pub const Phase = enum { preparation, fighting, interlude, victory, defeat };
pub const Item = enum { empty, pike, lens, guard, coil };
pub const Foe = enum { scarab, sentinel, orrery };
pub const Action = enum { pike, spark, guard, enemy_attack, wave, win, loss };
pub const Event = struct { kind: Action, target: u8 = 0, amount: u16 = 0 };

const EnemySpec = struct { kind: Foe, hp: u16, damage: u16, interval: u16 };
const scarab = EnemySpec{ .kind = .scarab, .hp = 68, .damage = 15, .interval = 82 };
const sentinel = EnemySpec{ .kind = .sentinel, .hp = 90, .damage = 21, .interval = 95 };
const orrery = EnemySpec{ .kind = .orrery, .hp = 235, .damage = 26, .interval = 70 };
const waves = [_][3]?EnemySpec{
    .{ scarab, scarab, null },
    .{ sentinel, scarab, scarab },
    .{ orrery, sentinel, null },
};
pub const wave_count = waves.len;

pub const Enemy = struct {
    kind: Foe = .scarab,
    hp: u16 = 0,
    max_hp: u16 = 0,
    damage: u16 = 0,
    interval: u16 = 0,
    ready: u32 = 0,
};

pub const Battle = struct {
    rng: gabkit.Rng,
    board: [cells]Item = .{ .pike, .lens, .empty, .guard, .coil, .empty, .empty, .empty, .empty },
    ready: [cells]u32 = @splat(0),
    enemies: [3]Enemy = @splat(.{}),
    phase: Phase = .preparation,
    hp: u16 = max_hp,
    shield: u16 = 0,
    tick: u32 = 0,
    wave: u8 = 0,
    next_wave: u32 = 0,
    events: [16]Event = undefined,
    event_count: usize = 0,

    pub fn init(seed: u64) Battle {
        var battle = Battle{ .rng = gabkit.Rng.init(seed) };
        battle.populate();
        return battle;
    }

    pub fn swap(self: *Battle, a: usize, b: usize) bool {
        if (self.phase != .preparation or a >= cells or b >= cells or a == b) return false;
        std.mem.swap(Item, &self.board[a], &self.board[b]);
        return true;
    }

    pub fn start(self: *Battle) bool {
        if (self.phase != .preparation) return false;
        self.phase = .fighting;
        for (&self.ready, 0..) |*tick, i| tick.* = 21 + @as(u32, @intCast(i)) * 9;
        return true;
    }

    pub fn powered(self: *const Battle, index: usize) bool {
        return self.board[index] == .lens and self.adjacent(index, .coil);
    }

    pub fn interval(self: *const Battle, index: usize) u16 {
        return switch (self.board[index]) {
            .pike => 53,
            .lens => if (self.powered(index)) 45 else 66,
            .guard => 95,
            .coil, .empty => 0,
        };
    }

    pub fn step(self: *Battle) []const Event {
        self.event_count = 0;
        if (self.phase != .fighting and self.phase != .interlude) return self.events[0..0];
        self.tick += 1;
        if (self.phase == .interlude) {
            if (self.tick == self.next_wave) {
                self.wave += 1;
                self.populate();
                self.phase = .fighting;
                self.emit(.{ .kind = .wave, .amount = self.wave + 1 });
            }
            return self.events[0..self.event_count];
        }

        for (self.board, 0..) |item, i| {
            const time = self.interval(i);
            if (time == 0 or self.tick < self.ready[i]) continue;
            const foe_index = self.target() orelse break;
            self.ready[i] = self.tick + time;
            switch (item) {
                .pike => self.strike(foe_index, .pike, 23),
                .lens => self.strike(foe_index, .spark, if (self.powered(i)) 21 else 16),
                .guard => {
                    const old = self.shield;
                    self.shield = @min(max_shield, self.shield + 14);
                    self.emit(.{ .kind = .guard, .amount = self.shield - old });
                },
                .coil, .empty => unreachable,
            }
        }
        for (&self.enemies, 0..) |*enemy, i| {
            if (enemy.hp == 0 or self.tick < enemy.ready) continue;
            enemy.ready = self.tick + enemy.interval;
            const blocked = @min(self.shield, enemy.damage);
            self.shield -= blocked;
            const actual = @min(self.hp, enemy.damage - blocked);
            self.hp -= actual;
            self.emit(.{ .kind = .enemy_attack, .target = @intCast(i), .amount = actual });
            if (self.hp == 0) {
                self.phase = .defeat;
                self.emit(.{ .kind = .loss });
                break;
            }
        }
        if (self.phase == .fighting and self.target() == null) {
            if (self.wave + 1 == wave_count) {
                self.phase = .victory;
                self.emit(.{ .kind = .win });
            } else {
                self.phase = .interlude;
                self.next_wave = self.tick + 62;
            }
        }
        return self.events[0..self.event_count];
    }

    fn populate(self: *Battle) void {
        for (&self.enemies, waves[self.wave], 0..) |*enemy, spec, i| {
            enemy.* = if (spec) |s| .{
                .kind = s.kind,
                .hp = s.hp,
                .max_hp = s.hp,
                .damage = s.damage,
                .interval = s.interval,
                .ready = self.tick + 36 + @as(u32, @intCast(i)) * 19,
            } else .{};
        }
    }

    fn adjacent(self: *const Battle, index: usize, item: Item) bool {
        const col = index % 3;
        return (col > 0 and self.board[index - 1] == item) or
            (col < 2 and self.board[index + 1] == item) or
            (index >= 3 and self.board[index - 3] == item) or
            (index < 6 and self.board[index + 3] == item);
    }

    fn target(self: *const Battle) ?usize {
        for (self.enemies, 0..) |enemy, i| if (enemy.hp != 0) return i;
        return null;
    }

    fn strike(self: *Battle, index: usize, action: Action, base: u16) void {
        const variance: u16 = @intCast(self.rng.below(5));
        const damage = @min(self.enemies[index].hp, base + variance);
        self.enemies[index].hp -= damage;
        self.emit(.{ .kind = action, .target = @intCast(index), .amount = damage });
    }

    fn emit(self: *Battle, event: Event) void {
        self.events[self.event_count] = event;
        self.event_count += 1;
    }
};
