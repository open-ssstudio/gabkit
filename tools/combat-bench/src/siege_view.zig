const std = @import("std");
const dmath = @import("gabkit").numeric.dmath;
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;
const graphics = @import("draw.zig");
const panel_mod = @import("panel.zig");
const rules = @import("siege.zig");
const Screen = @import("ui_bindings").screens.Siege;

const Draw = graphics.Draw;
const Point = graphics.Point;
const C = graphics.color;
const A = graphics.alpha;
const N = graphics.num;
const R = graphics.rect;
const Id = ui.host.Id;
const Input = panel_mod.Input;
const Allocator = std.mem.Allocator;

pub const crowds = [3]usize{ 240, 360, 480 };
const patterns = [_]rules.Pattern{ .cascade, .bulwark, .overdrive };
pub const default_seed = 0x5eed6745;
const clear_color: graphics.Color = .{ .r = 13, .g = 20, .b = 31, .a = 255 };
const styles = [_]panel_mod.Style{
    .{ .name = "title", .size = 28, .weight = 700, .mode = .sdf },   .{ .name = "mode", .size = 16, .weight = 700, .mode = .sdf },
    .{ .name = "tiny", .size = 11, .weight = 600, .mode = .bitmap }, .{ .name = "number", .size = 28, .weight = 700, .mode = .sdf },
    .{ .name = "body", .size = 15, .weight = 400, .mode = .sdf },
};
const field_top = 122;
const half_pi: f32 = std.math.pi / 2.0;
const navy = C(0x111a29);
const sky = C(0x85dedb);
const gold = C(0xffd17d);
const lilac = C(0xc4aaff);
const red = C(0xff765e);
const mint = C(0xb5fda3);

pub const Session = struct {
    battle: rules.Siege,
    running: bool = false,
    load: usize = 2,

    pub fn init() Session {
        return .{ .battle = rules.Siege.init(default_seed, crowds[2], .cascade) };
    }

    pub fn complete(self: *const Session) bool {
        return self.battle.hp == 0 or self.battle.tick >= rules.duration;
    }

    pub fn advance(self: *Session) void {
        if (self.running and !self.complete()) self.battle.step();
    }

    pub fn reset(self: *Session) void {
        self.battle = rules.Siege.init(default_seed, crowds[self.load], self.battle.pattern);
        self.running = false;
    }

    pub fn action(self: *Session) void {
        if (self.complete()) {
            self.reset();
        } else {
            self.running = !self.running;
        }
    }
};

pub const View = struct {
    panel: *panel_mod.Panel,
    nodes: Screen.Nodes,
    action: Id,
    protocols: [3]Id,
    loads: [3]Id,
    layers: [5]gpu.Layer = undefined,
    /// The night's lights, refilled each frame: the core, then shots and struck enemies up to the capacity.
    lights: [max_lights]gpu.PointLight = undefined,

    const max_lights = 48;
    const bytes = @embedFile("hud.uib");

    pub fn create(a: Allocator, io: std.Io, loader: anytype) !*View {
        const self = try a.create(View);
        errdefer a.destroy(self);
        self.panel = try panel_mod.Panel.create(a, io, bytes, &styles, Screen, loader, .{ graphics.width, graphics.height });
        errdefer self.panel.destroy();
        const n = try Screen.nodes(&self.panel.screen);
        self.nodes = n;
        self.action = n.@"/Dock/Action"().id;
        self.protocols = .{ n.@"/Dock/Cascade"().id, n.@"/Dock/Bulwark"().id, n.@"/Dock/Overdrive"().id };
        self.loads = .{ n.@"/Dock/Load0"().id, n.@"/Dock/Load1"().id, n.@"/Dock/Load2"().id };
        return self;
    }

    pub fn destroy(self: *View) void {
        const a = self.panel.a;
        self.panel.destroy();
        a.destroy(self);
    }

    pub fn input(self: *View, session: *Session, event: Input) void {
        switch (event) {
            .press => |p| {
                const hit = (self.panel.screen.hitTest(p[0], p[1], .{
                    .ptr = self,
                    .accepts = accepts,
                    .expose_children = exposeChildren,
                }) catch null) orelse return;
                if (hit == self.action) return session.action();
                for (self.protocols, 0..) |id, i| if (id == hit) {
                    session.battle.setPattern(patterns[i]);
                    return;
                };
                if (session.running or session.battle.tick != 0) return;
                for (self.loads, 0..) |id, i| if (id == hit) {
                    session.load = i;
                    session.reset();
                    return;
                };
            },
            .primary => session.action(),
            .reset => session.reset(),
        }
    }

    fn accepts(ctx: *anyopaque, id: Id) bool {
        const self: *View = @ptrCast(@alignCast(ctx));
        if (self.action == id) return true;
        for (self.protocols) |node| if (node == id) return true;
        for (self.loads) |node| if (node == id) return true;
        return false;
    }

    fn exposeChildren(_: *anyopaque, _: Id) bool {
        return true;
    }

    fn label(node: anytype, string: []const u8) !void {
        try node.set(.text, .{ .literal = string });
    }

    fn number(node: anytype, value: anytype) !void {
        var buffer: [20]u8 = undefined;
        try label(node, try std.fmt.bufPrint(&buffer, "{d}", .{value}));
    }

    fn update(self: *View, session: *const Session) !void {
        const battle = &session.battle;
        const n = self.nodes;
        try number(n.@"/Header/Enemy"(), battle.liveEnemies().len);
        try number(n.@"/Header/Shots"(), battle.liveShots().len);
        try number(n.@"/Dock/Chain"(), battle.stats.chains);
        try number(n.@"/Dock/Shatter"(), battle.stats.shatters);
        try number(n.@"/Dock/Reflect"(), battle.stats.reflects);
        var buffer: [28]u8 = undefined;
        try label(n.@"/Header/Clock"(), try std.fmt.bufPrint(&buffer, "{d:.1}s", .{N(rules.duration -| battle.tick) / 60}));
        try panel_mod.setFill(n.@"/Dock/Health/Fill"(), N(battle.hp) / N(rules.max_hp));
        try panel_mod.setFill(n.@"/Dock/Ward/Fill"(), battle.wardFraction());
        const protocol = @backingInt(battle.pattern);
        const protocol_nodes = .{ n.@"/Dock/Cascade"(), n.@"/Dock/Bulwark"(), n.@"/Dock/Overdrive"() };
        inline for (protocol_nodes, 0..) |node, i|
            try node.set(.tint, if (protocol == i) "#3A5C66" else "#243346");
        const load_nodes = .{ n.@"/Dock/Load0"(), n.@"/Dock/Load1"(), n.@"/Dock/Load2"() };
        inline for (load_nodes, 0..) |node, i| {
            const tint: []const u8 = if (session.load == i) "#6B583F" else if (battle.tick == 0) "#243346" else "#192536";
            try node.set(.tint, tint);
        }
        try label(n.@"/Dock/ComboHelp"(), switch (battle.pattern) {
            .cascade => "Munitions shatter chilled foes. Shards spread frost.",
            .bulwark => "Ward deflections send hostile shots back into the swarm.",
            .overdrive => "Fire faster. Arc shots gain a jump from marked foes.",
        });
        const action_text = if (session.complete()) (if (battle.hp == 0) "Core breached   /   Replay" else "Siege held   /   Replay") else if (session.running) "Pause siege" else if (battle.tick == 0) "Start siege" else "Resume siege";
        try label(n.@"/Dock/Action/Label"(), action_text);
        try n.@"/Dock/Action"().set(.tint, if (session.running and !session.complete()) "#304457" else "#8A673D");
    }

    fn nightLights(self: *View, battle: *const rules.Siege) gpu.LightLayer {
        return .{ .ambient = night, .point = nightLightsInto(&self.lights, battle) };
    }

    pub fn frame(self: *View, session: *const Session, draw: *Draw) !gpu.Frame {
        paintField(&session.battle, draw);
        if (draw.failure) |failure| return failure;
        try self.update(session);
        // The HUD goes first so the drawer can reuse and patch its geometry (the field it leaves clear draws over it,
        // pixel for pixel as before); a layer is cached only as the first of a frame.
        if (draw.post) |lut| {
            // Post applies to the field only: the HUD is drawn after the chain, so it stays crisp. It cannot lead the
            // frame then, which costs it the drawer's cached geometry.
            const tick = session.battle.tick;
            const params: gpu.PostParams = .{
                .bloom = .{ .threshold = 0.7, .knee = 0.25, .intensity = 0.5 },
                .grade = .{ .lut = lut, .strength = 0.8 },
                .vignette = .{ .intensity = 0.45, .radius = 0.5, .softness = 0.5 },
                .flash = .{ .color = gold, .amount = if (tick % 90 < 6) 0.08 else 0 },
            };
            self.layers = .{ .post_world, .{ .world = draw.belowLayer() }, .{ .post = params }, try self.panel.layer(), undefined };
            return .{ .layers = self.layers[0..4], .text = self.panel.text(), .clear = clear_color };
        }
        if (draw.lit) {
            // The field is lit straight to the output with no post effect; the HUD stays unlit, drawn after the lights layer.
            self.layers = .{ .post_world, .{ .world = draw.belowLayer() }, .{ .lights = self.nightLights(&session.battle) }, .{ .post = .{} }, try self.panel.layer() };
            return .{ .layers = &self.layers, .text = self.panel.text(), .clear = clear_color };
        }
        self.layers = .{ try self.panel.layer(), .{ .world = draw.belowLayer() }, undefined, undefined, undefined };
        return .{ .layers = self.layers[0..2], .text = self.panel.text(), .clear = clear_color };
    }
};

const night: graphics.Color = .{ .r = 34, .g = 44, .b = 86, .a = 255 };

/// A lantern on the core, a glow on each shot and a flash on each struck enemy, in field pixels (the world layer's units).
fn nightLightsInto(out: []gpu.PointLight, battle: *const rules.Siege) []const gpu.PointLight {
    const core = position(rules.core);
    var n: usize = 0;
    out[n] = .{ .pos = .{ core.x, core.y }, .radius = 300, .color = .{ .r = 150, .g = 222, .b = 219, .a = 255 }, .intensity = 1.1, .falloff = 1.6 };
    n += 1;
    for (battle.liveShots()) |shot| {
        if (n == out.len) break;
        const p = position(shot.pos);
        out[n] = .{ .pos = .{ p.x, p.y }, .radius = 46, .color = .{ .r = 255, .g = 209, .b = 125, .a = 255 }, .intensity = 1, .falloff = 2 };
        n += 1;
    }
    for (battle.liveEnemies()) |enemy| {
        if (n == out.len) break;
        if (enemy.flash == 0 and enemy.charged == 0) continue;
        const p = position(enemy.pos);
        out[n] = .{ .pos = .{ p.x, p.y }, .radius = 60, .color = if (enemy.flash != 0) gold else lilac, .intensity = 0.9, .falloff = 1.5 };
        n += 1;
    }
    return out[0..n];
}

fn paintField(battle: *const rules.Siege, draw: *Draw) void {
    draw.begin();
    draw.image(.arena, R(0, field_top, rules.field_width, rules.field_height), C(0xc9ccd2));
    draw.fill(R(0, field_top, rules.field_width, rules.field_height), A(navy, 0.52));

    const hero = position(rules.core);
    draw.image(.light, R(hero.x - 102, hero.y - 80, 204, 160), A(sky, 0.37));
    draw.arc(hero, 38, 30, 0, 2 * std.math.pi, 1.5, A(sky, 0.70));
    if (battle.ward > 0) {
        const v = battle.wardFraction();
        draw.arc(hero, 54, 43, -half_pi, -half_pi + 2 * std.math.pi * v, 2.6, A(mint, 0.42 + v * 0.45));
    }

    const enemies = battle.liveEnemies();
    for (enemies) |enemy| {
        if (enemy.chilled == 0 and enemy.charged == 0 and enemy.flash == 0) continue;
        const p = position(enemy.pos);
        const tint = if (enemy.flash != 0) gold else if (enemy.chilled != 0) sky else lilac;
        draw.fill(R(p.x - 5, p.y + 6, 10, 2), A(tint, 0.86));
    }
    const types = [_]rules.EnemyKind{ .scarab, .sentinel, .orrery };
    for (types) |kind| {
        const id: graphics.Texture = switch (kind) {
            .scarab => .scarab,
            .sentinel => .sentinel,
            .orrery => .orrery,
        };
        const height: f32 = switch (kind) {
            .scarab => 9.5,
            .sentinel => 13,
            .orrery => 15,
        };
        if (draw.materials) |*set| {
            // Chill and the hit flash take the default path (the sprite's tint and flash); a charged enemy and a hit
            // orrery are their own runs with an additive tint and an outline.
            const passes = [_]u2{ 0, 1, 2 };
            for (passes) |pass| for (enemies) |enemy| {
                if (enemy.kind != kind) continue;
                const outlined = enemy.flash > 0 and kind == .orrery;
                const charged = enemy.charged > 0 and enemy.flash == 0;
                const this: u2 = if (outlined) 2 else if (charged) 1 else 0;
                if (this != pass) continue;
                const p = position(enemy.pos);
                const drift = dmath.sin(N(battle.tick) * 0.11 + p.x * 0.20 + p.y * 0.16);
                const w = height * draw.aspect(id);
                const dst = R(p.x - w / 2, p.y + drift - height / 2, w, height);
                const tint = if (enemy.chilled > 0) C(0xa7e7ff) else graphics.white;
                const material: ?*const gpu.Material = switch (this) {
                    0 => null,
                    1 => &set.charge,
                    2 => &set.hit_outline,
                    3 => unreachable,
                };
                draw.imageFx(id, dst, tint, C(0xffd17d), if (this == 1) 0 else enemy.flash *| 36, material);
            };
            continue;
        }
        for (enemies) |enemy| {
            if (enemy.kind != kind) continue;
            const tint = if (enemy.flash > 0) gold else if (enemy.chilled > 0) C(0xa7e7ff) else if (enemy.charged > 0) lilac else graphics.white;
            const p = position(enemy.pos);
            const drift = dmath.sin(N(battle.tick) * 0.11 + p.x * 0.20 + p.y * 0.16);
            drawSprite(draw, id, .{ .x = p.x, .y = p.y + drift }, height, tint);
        }
    }
    drawSprite(draw, if (battle.tick % 18 < 4 and battle.tick != 0) .courier_strike else .courier_guard, hero, 44, graphics.white);
    draw.fill(R(hero.x - 19, hero.y + 25, 38, 4), C(0x122031));
    draw.fill(R(hero.x - 19, hero.y + 25, 38 * N(battle.hp) / N(rules.max_hp), 4), mint);

    const shots = battle.liveShots();
    for (shots) |shot| paintShot(draw, shot);
    const effects = battle.liveEffects();
    for (effects) |effect| paintEffect(draw, effect);
}

fn position(p: rules.Vec) Point {
    return .{ .x = p.x, .y = field_top + p.y };
}

fn drawSprite(draw: *Draw, id: graphics.Texture, p: Point, height: f32, tint: graphics.Color) void {
    const w = height * draw.aspect(id);
    draw.image(id, R(p.x - w / 2, p.y - height / 2, w, height), tint);
}

fn paintShot(draw: *Draw, shot: rules.Shot) void {
    const p = position(shot.pos);
    const length: f32, const width: f32, const tint: graphics.Color = switch (shot.kind) {
        .frost => .{ 1.2, 2.4, sky },
        .arc => .{ 1.5, 2, lilac },
        .shell => .{ 1.4, 3.4, gold },
        .hostile => if (shot.damage > 1) .{ 2.25, 2.05, C(0xff9b78) } else .{ 1.4, 1.55, A(red, 0.86) },
        .reflected => .{ 1.75, 2.3, mint },
        .shard => .{ 1.1, 1.6, C(0xcdfff6) },
    };
    draw.line(.{ .x = p.x - shot.vel.x * length, .y = p.y - shot.vel.y * length }, p, width, tint);
    if (shot.kind == .shell) draw.fill(R(p.x - 1.5, p.y - 1.5, 3, 3), C(0xfff2bc));
}

fn paintEffect(draw: *Draw, effect: rules.Effect) void {
    const from = position(effect.from);
    const to = position(effect.to);
    const fade = graphics.clamp(N(effect.life) / 14);
    switch (effect.kind) {
        .chain => {
            draw.line(from, to, 4.6, A(lilac, fade * 0.28));
            draw.line(from, to, 1.4, A(C(0xe9dcff), fade * 0.9));
        },
        .reflect => draw.line(from, to, 1.6, A(mint, fade * 0.9)),
        .shatter, .blast => {
            const color = if (effect.kind == .shatter) sky else gold;
            const radius = 7 + 18 * (1 - fade);
            draw.image(.light, R(to.x - radius, to.y - radius, radius * 2, radius * 2), A(color, fade * 0.62));
            draw.arc(to, radius, radius * 0.70, 0, 2 * std.math.pi, 1.2, A(color, fade * 0.60));
        },
    }
}
