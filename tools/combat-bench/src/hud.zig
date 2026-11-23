const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const ui = host.ui;
const rules = @import("combat.zig");
const graphics = @import("draw.zig");
const panel_mod = @import("panel.zig");
const Scene = @import("scene.zig").Scene;
const Panel = panel_mod.Panel;
const Input = panel_mod.Input;
const Screen = @import("ui_bindings").screens.Combat;
const Nodes = Screen.Nodes;
const Id = ui.host.Id;
const Allocator = std.mem.Allocator;
const label_limit = 64;
const clear_color: graphics.Color = .{ .r = 13, .g = 20, .b = 31, .a = 255 };

const styles = [_]panel_mod.Style{
    .{ .name = "title", .size = 29, .weight = 700, .mode = .sdf },   .{ .name = "kicker", .size = 12, .weight = 700, .mode = .sdf },
    .{ .name = "wave", .size = 16, .weight = 700, .mode = .sdf },    .{ .name = "label", .size = 13, .weight = 700, .mode = .sdf },
    .{ .name = "tiny", .size = 12, .weight = 400, .mode = .bitmap }, .{ .name = "banner", .size = 18, .weight = 700, .mode = .sdf },
    .{ .name = "section", .size = 26, .weight = 700, .mode = .sdf }, .{ .name = "body", .size = 16, .weight = 400, .mode = .sdf },
    .{ .name = "detail", .size = 23, .weight = 700, .mode = .sdf },  .{ .name = "button", .size = 20, .weight = 700, .mode = .sdf },
    .{ .name = "impact", .size = 27, .weight = 700, .mode = .sdf },
};

pub const Hud = struct {
    panel: *Panel,
    nodes: Nodes,
    button: Id,
    slots: [rules.cells]Id,
    numbers: [2][label_limit]ui.text_api.Layout,
    markers: [24 * 3]ui.draw.Command = undefined,
    marker_len: usize = 0,
    layers: [4]gpu.Layer = undefined,

    const bytes = @embedFile("hud.uib");

    pub fn create(a: Allocator, io: std.Io, loader: anytype) !*Hud {
        const self = try a.create(Hud);
        errdefer a.destroy(self);
        self.panel = try Panel.create(a, io, bytes, &styles, Screen, loader, .{ graphics.width, graphics.height });
        errdefer self.panel.destroy();
        self.nodes = try Screen.nodes(&self.panel.screen);
        self.button = self.nodes.@"/Dock/Button"().id;
        inline for (0..rules.cells) |i| self.slots[i] = @field(Nodes, std.fmt.comptimePrint("/Dock/Slots/Slot{d}", .{i}))(self.nodes).id;
        self.marker_len = 0;
        const api = self.panel.engine.apiEngine();
        const impact = try api.style("impact");
        for (&self.numbers, 0..) |*group, healing| {
            for (group, 0..) |*slot, n| {
                var buf: [8]u8 = undefined;
                const digits = if (healing == 0)
                    try std.fmt.bufPrint(&buf, "{d}", .{n})
                else
                    try std.fmt.bufPrint(&buf, "+{d}", .{n});
                slot.* = try api.layout(&.{ .style = impact, .text = digits, .max_width = null, .wrap = .none });
            }
        }
        return self;
    }

    pub fn destroy(self: *Hud) void {
        const a = self.panel.a;
        self.panel.destroy();
        a.destroy(self);
    }

    pub fn input(self: *Hud, scene: *Scene, event: Input) void {
        switch (event) {
            .press => |p| {
                const hit = self.panel.screen.hitTest(p[0], p[1], .{
                    .ptr = self,
                    .accepts = accepts,
                    .expose_children = exposeChildren,
                }) catch null;
                if (hit == self.button) {
                    scene.primary();
                    return;
                }
                for (self.slots, 0..) |slot, i| {
                    if (hit == slot) {
                        scene.chooseSlot(i);
                        return;
                    }
                }
                scene.chooseSlot(null);
            },
            .primary => scene.primary(),
            .reset => scene.* = .{},
        }
    }

    fn accepts(ctx: *anyopaque, id: Id) bool {
        const self: *Hud = @ptrCast(@alignCast(ctx));
        if (id == self.button) return true;
        for (self.slots) |slot| if (id == slot) return true;
        return false;
    }

    fn exposeChildren(_: *anyopaque, _: Id) bool {
        return true;
    }

    fn label(node: anytype, value: []const u8) !void {
        try node.set(.text, .{ .literal = value });
    }

    fn update(self: *Hud, scene: *const Scene) !void {
        const battle = &scene.battle;
        const f = graphics.num;
        const n = self.nodes;
        var buf: [48]u8 = undefined;
        try label(n.@"/Header/Wave"(), try std.fmt.bufPrint(&buf, "WAVE {d} / {d}", .{ battle.wave + 1, rules.wave_count }));
        try label(n.@"/Vitals/HP"(), try std.fmt.bufPrint(&buf, "{d} HP", .{battle.hp}));
        try panel_mod.setFill(n.@"/Vitals/Health/Fill"(), f(battle.hp) / rules.max_hp);
        try panel_mod.setFill(n.@"/Vitals/Shield/Fill"(), f(battle.shield) / rules.max_shield);

        const status: ?[]const u8 = switch (battle.phase) {
            .preparation => "Arrange your gear, then start the relay",
            .interlude => "Next wave approaching",
            .victory => "Observatory secured",
            .defeat => "Relay interrupted",
            .fighting => null,
        };
        try n.@"/Banner"().set(.visible, status != null);
        if (status) |message| try label(n.@"/Banner/Label"(), message);

        const preparing = battle.phase == .preparation;
        try label(n.@"/Dock/Help"(), if (preparing)
            "Select a module, then choose its new slot."
        else
            "Modules activate when their charge bar fills.");

        inline for (0..rules.cells) |index| {
            const base = std.fmt.comptimePrint("/Dock/Slots/Slot{d}", .{index});
            const highlight = @field(Nodes, base ++ "/Selected")(n);
            const track = @field(Nodes, base ++ "/Track")(n);
            const fill = @field(Nodes, base ++ "/Track/Fill")(n);
            const item = battle.board[index];
            try highlight.set(.visible, scene.selected == index);
            try track.set(.visible, item != .empty);
            try fill.set(.tint, switch (item) {
                .pike => "#ffce77",
                .lens => "#7be9da",
                .guard => "#94bad0",
                .coil => "#e7a3e8",
                .empty => "#a7bac9",
            });
            const interval = battle.interval(index);
            const charge = if (interval != 0 and !preparing)
                1 - f(@min(interval, battle.ready[index] -| battle.tick)) / f(interval)
            else
                @as(f32, if (battle.powered(index)) 1 else 0);
            try panel_mod.setFill(fill, charge);
        }

        const selected = if (scene.selected) |i| battle.board[i] else .empty;
        const detail: [2][]const u8 = switch (selected) {
            .empty => .{ "Coil link", "A coil next to a spark lens\ncharges the lens faster." },
            .pike => .{ "Relay pike", "Quick melee strike against\nthe foremost enemy." },
            .lens => .{ "Spark lens", "Fires an arc beam. A coil\nin an adjacent slot boosts it." },
            .guard => .{ "Guard plate", "Recharges a ward that\nabsorbs incoming damage." },
            .coil => .{ "Induction coil", "Powers lenses one tile away\nhorizontally or vertically." },
        };
        try label(n.@"/Dock/Module/Title"(), detail[0]);
        try label(n.@"/Dock/Module/Body"(), detail[1]);
        var active: u32 = 0;
        for (battle.enemies) |enemy| active += @intFromBool(enemy.hp != 0);
        try label(n.@"/Dock/Module/Count"(), try std.fmt.bufPrint(&buf, "{d} active", .{active}));
        const action = switch (battle.phase) {
            .preparation => "Start relay",
            .victory, .defeat => "Return to loadout",
            .fighting, .interlude => "Relay running",
        };
        const enabled = battle.phase != .fighting and battle.phase != .interlude;
        try n.@"/Dock/Button"().set(.tint, if (enabled) "#edbe72" else "#222e40");
        try n.@"/Dock/Button/Label"().set(.tint, if (enabled) "#141c2a" else "#a7bac9");
        try label(n.@"/Dock/Button/Label"(), action);
    }

    /// The damage numbers: glyph commands from layouts made at init, outlined and shadowed.
    fn buildMarkers(self: *Hud, draw: *const graphics.Draw) !void {
        const api = self.panel.engine.apiEngine();
        self.marker_len = 0;
        for (draw.markers[0..draw.marker_count]) |number| {
            if (number.amount >= label_limit) return error.CombatNumberOutOfRange;
            const run = self.numbers[@intFromBool(number.healing)][number.amount];
            const left = number.x - run.metrics.w / 2;
            const top = number.baseline - run.metrics.baseline;
            const fade = graphics.num(number.tint.a) / 255;
            for (api.glyphs(run.id)) |glyph| {
                if (self.marker_len == self.markers.len) return error.TooManyDamageGlyphs;
                const texels = if (glyph.mode == .sdf and glyph.dst.h > 0) glyph.src.h / glyph.dst.h else 1;
                self.markers[self.marker_len] = .{ .glyph = .{
                    .atlas = glyph.atlas,
                    .mode = glyph.mode,
                    .src = glyph.src,
                    .dst = .{
                        .x = left + glyph.dst.x,
                        .y = top + glyph.dst.y,
                        .w = glyph.dst.w,
                        .h = glyph.dst.h,
                    },
                    .tint = number.tint,
                    .outline = .{ .width = 1.25, .color = graphics.alpha(graphics.color(0x141c2a), fade) },
                    .shadow = .{ .offset = .{ 1, 2 }, .color = graphics.alpha(graphics.color(0x141c2a), fade / 2) },
                    .sdf_texels_per_canvas = texels,
                    .sdf_texels_per_device_pixel = texels,
                } };
                self.marker_len += 1;
            }
        }
    }

    /// Everything one frame draws: world art, damage numbers, the HUD, then the HUD's own line art. The world's arena
    /// image covers the header the HUD sits over, so the HUD cannot be the first layer, the only place the drawer
    /// reuses and patches a UI layer's geometry; the Siege screen (whose field leaves the HUD clear) does that.
    pub fn frame(self: *Hud, scene: *const Scene, draw: *graphics.Draw) !gpu.Frame {
        scene.drawWorld(draw);
        try self.update(scene);
        try self.buildMarkers(draw);
        const hud = try self.panel.layer();
        var boxes: [rules.cells]graphics.Rect = undefined;
        for (&boxes, self.slots) |*box, id| {
            const info = try self.panel.screen.read(id);
            box.* = info.rect;
        }
        draw.aboveHud();
        scene.drawHudArt(draw, boxes);
        if (draw.failure) |failure| return failure;
        self.layers = .{
            .{ .world = draw.belowLayer() },
            .{ .ui = .{ .commands = self.markers[0..self.marker_len] } },
            hud,
            .{ .world = draw.aboveLayer() },
        };
        return .{ .layers = &self.layers, .text = self.panel.text(), .clear = clear_color };
    }
};
