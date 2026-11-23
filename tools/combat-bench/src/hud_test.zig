//! The baked screens, hit testing and the world recorder, with no GPU: a headless drawer stands in for the renderer.
const std = @import("std");
const host = @import("gk_host");
const rules = @import("combat.zig");
const siege_rules = @import("siege.zig");
const render = @import("render.zig");
const replay = @import("replay.zig");
const graphics = @import("draw.zig");
const siege_view = @import("siege_view.zig");
const Scene = @import("scene.zig").Scene;
const expect = std.testing.expect;
const eq = std.testing.expectEqual;

fn rig(kind: replay.Kind) !struct { *render.Renderer, *replay.Rig } {
    const renderer = try render.Renderer.headless(std.testing.allocator, std.testing.io);
    errdefer renderer.deinit();
    return .{ renderer, try replay.Rig.create(std.testing.allocator, std.testing.io, renderer, kind) };
}

test "the baked HUD uses layout hit testing for swaps and starting a relay" {
    const renderer, const r = try rig(.relay);
    defer renderer.deinit();
    defer r.destroy();
    var scene: Scene = .{};
    // Text uploads travel with a frame, so every frame built must be rendered.
    _ = try renderer.render(try r.hud.frame(&scene, &r.draw));
    r.hud.input(&scene, .{ .press = .{ 45, 660 } });
    try eq(@as(?usize, 0), scene.selected);
    r.hud.input(&scene, .{ .press = .{ 205, 660 } });
    try eq(rules.Item.pike, scene.battle.board[2]);
    r.hud.input(&scene, .{ .press = .{ 300, 924 } });
    try eq(rules.Phase.fighting, scene.battle.phase);
    const stats = try renderer.render(try r.hud.frame(&scene, &r.draw));
    try expect(stats.quads > 100 and stats.draws > 2);
}

test "siege controls select the crowd before launch and switch protocols live" {
    const renderer, const r = try rig(.siege);
    defer renderer.deinit();
    defer r.destroy();
    var session = siege_view.Session.init();
    _ = try renderer.render(try r.siege.frame(&session, &r.draw));
    r.siege.input(&session, .{ .press = .{ 110, 879 } });
    try eq(@as(usize, 240), session.battle.liveEnemies().len);
    r.siege.input(&session, .{ .press = .{ 300, 927 } });
    try expect(session.running);
    session.advance();
    r.siege.input(&session, .{ .press = .{ 472, 879 } });
    try eq(@as(usize, 0), session.load);
    r.siege.input(&session, .{ .press = .{ 480, 742 } });
    try eq(siege_rules.Pattern.overdrive, session.battle.pattern);
    try eq(@as(u16, 120), session.battle.ward);
    r.siege.input(&session, .primary);
    const tick = session.battle.tick;
    session.advance();
    try eq(tick, session.battle.tick);
}

test "a relay frame draws world art, damage numbers, the HUD and its line art" {
    const renderer, const r = try rig(.relay);
    defer renderer.deinit();
    defer r.destroy();
    var scene: Scene = .{};
    try expect(scene.battle.start());
    var saw_numbers = false;
    for (0..400) |_| {
        scene.advance();
        const frame = try r.hud.frame(&scene, &r.draw);
        saw_numbers = saw_numbers or r.draw.marker_count > 0;
        _ = try renderer.render(frame);
    }
    try expect(saw_numbers);
    try expect(r.draw.belowLayer().len > 20 and r.draw.aboveLayer().len > 10);
}

test "a line is one rotated solid quad and an arc is eighteen" {
    const renderer, const r = try rig(.relay);
    defer renderer.deinit();
    defer r.destroy();
    r.draw.begin();
    r.draw.line(.{ .x = 0, .y = 0 }, .{ .x = 10, .y = 10 }, 2, graphics.white);
    try eq(@as(usize, 1), r.draw.belowLayer().len);
    try expect(r.draw.belowLayer()[0].sprite.rotation != 0);
    r.draw.arc(.{ .x = 50, .y = 50 }, 10, 10, 0, 6, 1, graphics.white);
    try eq(@as(usize, 19), r.draw.belowLayer().len);
}
