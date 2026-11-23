const std = @import("std");
const dmath = @import("gabkit").numeric.dmath;
const rules = @import("combat.zig");
const g = @import("draw.zig");
const Draw = g.Draw;
const C = g.color;
const A = g.alpha;
const N = g.num;
const R = g.rect;
const Point = g.Point;

const gold = C(0xffce77);
const teal = C(0x7be9da);
const blue = C(0x94bad0);
const ink = C(0x141c2a);
const border = C(0x435167);
const cream = C(0xffedcf);
const muted = C(0xa7bac9);
const red = C(0xff8779);
const hero_pos = Point{ .x = 135, .y = 461 };
const tau: f32 = 2 * std.math.pi;

const Fx = struct { tick: u32 = 0, event: rules.Event = .{ .kind = .wave } };

pub const Scene = struct {
    battle: rules.Battle = rules.Battle.init(rules.default_seed),
    clock: u32 = 0,
    selected: ?usize = null,
    effects: [24]?Fx = @splat(null),
    cursor: usize = 0,
    death: [3]?u32 = @splat(null),
    hero_attack: ?u32 = null,
    hero_ward: ?u32 = null,
    foe_attack: [3]?u32 = @splat(null),
    last_hit: ?u32 = null,
    boss_hit: ?u32 = null,

    pub fn advance(self: *Scene) void {
        self.clock += 1;
        for (self.battle.step()) |event| {
            self.effects[self.cursor] = .{ .tick = self.clock, .event = event };
            self.cursor = (self.cursor + 1) % self.effects.len;
            switch (event.kind) {
                .pike, .spark => {
                    if (event.kind == .pike) self.hero_attack = self.clock;
                    self.last_hit = self.clock;
                    if (self.battle.wave == 2 and self.battle.enemies[event.target].kind == .orrery)
                        self.boss_hit = self.boss_hit orelse self.clock;
                    if (self.battle.enemies[event.target].hp == 0) self.death[event.target] = self.clock;
                },
                .enemy_attack => self.foe_attack[event.target] = self.clock,
                .wave => {
                    self.death = @splat(null);
                    self.foe_attack = @splat(null);
                },
                .guard => self.hero_ward = self.clock,
                .win, .loss => {},
            }
        }
    }

    pub fn chooseSlot(self: *Scene, selected: ?usize) void {
        if (self.battle.phase != .preparation) return;
        const i = selected orelse {
            self.selected = null;
            return;
        };
        if (self.selected) |prev| {
            _ = self.battle.swap(prev, i);
            self.selected = null;
        } else if (self.battle.board[i] != .empty) {
            self.selected = i;
        }
    }

    pub fn primary(self: *Scene) void {
        switch (self.battle.phase) {
            .preparation => if (self.battle.start()) {
                self.selected = null;
            },
            .victory, .defeat => {
                const board = self.battle.board;
                self.* = .{};
                self.battle.board = board;
            },
            .fighting, .interlude => {},
        }
    }

    pub fn drawWorld(self: *const Scene, d: *Draw) void {
        d.begin();
        d.image(.arena, R(0, 1, g.width, g.width), g.white);
        d.fill(R(0, 80, 600, 39), A(ink, 0.20));
        d.fill(R(0, 480, 600, 62), A(ink, 0.14));
        for (0..19) |i| {
            const x = 32 + @mod(N(i) * 179 + N(self.clock) * 0.24, 533);
            const y = 100 + @mod(N(i) * 43, 345) + 10 * dmath.sin(N(self.clock) * 0.017 + N(i));
            d.image(.light, R(x - 5, y - 5, 10, 10), A(cream, 0.57));
        }
        self.fighters(d);
        for (self.effects) |possible| {
            const fx = possible orelse continue;
            self.effect(d, fx);
        }
    }

    pub fn drawHudArt(self: *const Scene, d: *Draw, tile_rects: [rules.cells]g.Rect) void {
        d.arc(.{ .x = 41, .y = 42 }, 14, 14, 0, tau, 1.4, gold);
        for (0..4) |i| {
            const a = (N(i) / 4) * tau;
            d.line(.{ .x = 41 + dmath.cos(a) * 17, .y = 42 + dmath.sin(a) * 17 }, .{ .x = 41 + dmath.cos(a) * 21, .y = 42 + dmath.sin(a) * 21 }, 1.6, gold);
        }
        d.fill(R(39, 40, 4, 4), gold);
        for (self.battle.board, tile_rects) |item, tile| {
            const mid = Point{ .x = tile.x + tile.w / 2, .y = tile.y + 30 };
            if (item == .empty) {
                d.fill(R(mid.x - 4, mid.y - 0.5, 8, 1), border);
                d.fill(R(mid.x - 0.5, mid.y - 4, 1, 8), border);
            } else {
                icon(d, item, mid);
            }
        }
    }

    fn fighters(self: *const Scene, d: *Draw) void {
        var hero = hero_pos;
        var hero_image: g.Texture = .courier;
        var hero_height: f32 = 172 + dmath.sin(N(self.clock) * 0.075) * 2;
        const attack_age = if (self.hero_attack) |t| self.clock - t else 18;
        if (attack_age < 18) {
            hero.x += dmath.sin(N(attack_age) / 18 * std.math.pi) * 48;
            hero_image = if (attack_age < 8) .courier_strike else .courier_recover;
            hero_height = if (attack_age < 8) 141 else 159;
        } else if (self.hero_ward != null and self.clock - self.hero_ward.? < 12) {
            hero_image = .courier_guard;
            hero_height = 169;
        } else if (self.battle.phase == .fighting) {
            for (self.battle.board, self.battle.ready) |item, ready| {
                if (item == .pike and ready > self.battle.tick and ready - self.battle.tick <= 8) {
                    hero_image = .courier_windup;
                    hero_height = 175;
                    break;
                }
            }
        }
        sprite(d, hero_image, hero, hero_height, 1, if (self.battle.hp != 0) g.white else A(C(0x9eaaa7), 0.7));
        if (self.battle.shield > 0) {
            d.arc(.{ .x = hero.x + 9, .y = hero.y - 80 }, 73, 91, -1.45, 1.2, 2.5, A(teal, 0.65));
        }
        // Draw farther enemies first so the nearest silhouette owns shared pixels.
        var i: usize = self.battle.enemies.len;
        while (i != 0) {
            i -= 1;
            const foe = self.battle.enemies[i];
            if (foe.max_hp == 0) continue;
            var pos = self.foePosition(i);
            var opacity: f32 = 1;
            if (foe.hp == 0) {
                const gone = self.death[i] orelse continue;
                const p = g.clamp(N(self.clock - gone) / 23);
                opacity = 1 - p;
                pos.y += 13 * p;
                if (opacity == 0) continue;
            }
            if (self.foe_attack[i]) |t| {
                const p = g.clamp(N(self.clock - t) / 16);
                pos.x -= dmath.sin(p * std.math.pi) * 22;
            }
            const image: g.Texture = switch (foe.kind) {
                .scarab => .scarab,
                .sentinel => .sentinel,
                .orrery => .orrery,
            };
            const h: f32 = switch (foe.kind) {
                .scarab => 100,
                .sentinel => 149,
                .orrery => 193,
            };
            sprite(d, image, pos, h + 2 * dmath.sin(N(self.clock) * 0.09 + N(i)), opacity, A(g.white, opacity));

            if (foe.hp != 0) {
                const ww: f32 = if (foe.kind == .orrery) 101 else 48;
                bar(d, R(pos.x - ww / 2, pos.y - h - 10, ww, 5), N(foe.hp) / N(foe.max_hp), if (foe.kind == .orrery) gold else C(0xe96c63));
            }
        }
    }

    fn foePosition(self: *const Scene, idx: usize) Point {
        if (self.battle.wave == 2) return if (idx == 0) .{ .x = 364, .y = 463 } else .{ .x = 508, .y = 418 };
        return .{ .x = 328 + N(idx) * 96, .y = 461 - N(idx) * 34 };
    }

    fn effect(self: *const Scene, d: *Draw, fx: Fx) void {
        const age = self.clock - fx.tick;
        const event = fx.event;
        if (age > 35) return;
        const p = N(age) / 35;
        const fade = 1 - p;
        var pos = self.foePosition(event.target);
        const tint = switch (event.kind) {
            .pike => gold,
            .spark, .guard => teal,
            .enemy_attack => red,
            .wave, .win, .loss => return,
        };
        const hip: f32 = switch (event.kind) {
            .enemy_attack, .guard => y: {
                pos = hero_pos;
                break :y 90;
            },
            else => if (self.battle.enemies[event.target].kind == .orrery) 105 else 58,
        };
        pos.y -= hip;
        if (event.kind == .pike and age < 15) {
            const fraction = N(age) / 15;
            const middle = Point{ .x = pos.x - 25, .y = pos.y };
            d.image(.light, R(pos.x - 106, pos.y - 101, 212, 202), A(gold, (1 - fraction) * 0.86));
            d.arc(middle, 55 + 16 * fraction, 67 + 5 * fraction, -1.05, 1.40, 7 * (1 - fraction) + 1, A(gold, 1 - fraction));
            d.arc(middle, 55 + 16 * fraction, 67 + 5 * fraction, -0.88, 0.90, 2, A(cream, 1 - fraction));
        } else if (event.kind == .spark and age < 17) {
            const intensity = 1 - N(age) / 17;
            const origin = Point{ .x = hero_pos.x + 43, .y = hero_pos.y - 95 };
            const kink = Point{ .x = (origin.x + pos.x) / 2, .y = (origin.y + pos.y) / 2 - 13 };
            d.line(origin, kink, 9 * intensity + 1, A(teal, intensity * 0.68));
            d.line(kink, pos, 9 * intensity + 1, A(teal, intensity * 0.68));
            d.line(origin, kink, 2, A(cream, intensity));
            d.line(kink, pos, 2, A(cream, intensity));
            d.image(.light, R(pos.x - 48, pos.y - 48, 96, 96), A(teal, intensity));
        }
        if (event.kind == .guard) {
            d.arc(pos, 32 + p * 54, 39 + p * 55, 0, tau, 2, A(teal, fade * 0.88));
        } else {
            for (0..12) |i| {
                const a = N(i) * tau / 12 + N(fx.tick % 17) * 0.13;
                const distance = (30 + N(i % 4) * 11) * p + 8;
                const x = pos.x + dmath.cos(a) * distance;
                const y = pos.y + dmath.sin(a) * distance - 24 * p;
                const sz = (2 + N(i % 3)) * fade;
                d.line(.{ .x = x, .y = y }, .{ .x = x + dmath.cos(a) * 9 * fade, .y = y + dmath.sin(a) * 9 * fade }, sz, A(tint, fade));
            }
        }
        if (event.amount == 0) return;
        d.number(.{
            .amount = event.amount,
            .healing = event.kind == .guard,
            .x = pos.x + 22,
            .baseline = pos.y - 16 - p * 49,
            .tint = A(tint, fade),
        });
    }
};

fn sprite(d: *Draw, id: g.Texture, foot: Point, h: f32, opacity: f32, tint: g.Color) void {
    const w = h * d.aspect(id);
    d.image(.light, R(foot.x - w * 0.48, foot.y - 13, w * 0.96, 26), A(C(0x24232e), 0.61 * opacity));
    d.image(id, R(foot.x - w / 2, foot.y - h, w, h), tint);
}

fn bar(d: *Draw, target: g.Rect, progress: f32, tint: g.Color) void {
    d.fill(target, C(0x101923));
    d.fill(R(target.x, target.y, target.w * g.clamp(progress), target.h), tint);
}

fn itemColor(item: rules.Item) g.Color {
    return switch (item) {
        .pike => gold,
        .lens => teal,
        .guard => blue,
        .coil => C(0xe7a3e8),
        .empty => muted,
    };
}

fn icon(d: *Draw, item: rules.Item, p: Point) void {
    const tint = itemColor(item);
    d.image(.light, R(p.x - 26, p.y - 26, 52, 52), A(tint, 0.30));
    switch (item) {
        .pike => {
            d.line(.{ .x = p.x - 11, .y = p.y + 15 }, .{ .x = p.x + 11, .y = p.y - 12 }, 4, tint);
            d.line(.{ .x = p.x + 3, .y = p.y - 10 }, .{ .x = p.x + 14, .y = p.y - 15 }, 5, cream);
            d.line(.{ .x = p.x - 12, .y = p.y + 3 }, .{ .x = p.x - 1, .y = p.y + 12 }, 3, cream);
        },
        .lens => {
            d.arc(p, 14, 14, 0, tau, 2.5, tint);
            d.arc(p, 8, 8, 0, tau, 2, cream);
            d.line(.{ .x = p.x - 14, .y = p.y }, .{ .x = p.x + 14, .y = p.y }, 1.5, tint);
        },
        .guard => {
            d.fill(R(p.x - 13, p.y - 11, 26, 9), A(tint, 0.8));
            d.fill(R(p.x - 9, p.y - 2, 18, 9), A(tint, 0.8));
            d.fill(R(p.x - 4, p.y + 7, 8, 9), A(tint, 0.8));
            d.line(.{ .x = p.x - 13, .y = p.y - 11 }, .{ .x = p.x + 13, .y = p.y - 11 }, 3, cream);
            d.line(.{ .x = p.x, .y = p.y - 7 }, .{ .x = p.x, .y = p.y + 8 }, 2, cream);
        },
        .coil => {
            d.arc(.{ .x = p.x - 5, .y = p.y + 4 }, 10, 10, 0, tau, 2.4, tint);
            d.arc(.{ .x = p.x + 5, .y = p.y - 4 }, 10, 10, 0, tau, 2.4, cream);
        },
        .empty => {},
    }
}
