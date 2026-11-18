//! snkrx ("Snapback") frame reproductions: the fight and the pause card, drawn the OLD way (canvas render target,
//! glow chain, blit) and the NOW way (straight to the back buffer / cached snapshot), plus an SDF fill ladder.
//! Everything is laid out in canvas units (270 wide) and scaled by W/270 to the native surface.
const std = @import("std");
const rl = @import("rl");
const log = @import("log.zig");
const sdf = @import("sdf.zig");
const assets = @import("assets.zig");
const sc = @import("scene.zig");

const Scene = sc.Scene;
const Phase = sc.Phase;
const Spr = assets.Spr;
const Col = sdf.Color;

var ready = false;
var W: f32 = 0;
var H: f32 = 0;
var S: f32 = 1; // px per unit
var CH: f32 = 600; // canvas height in units
var DY: f32 = 60; // fight world shift down, units

var canvas: rl.RenderTexture2D = undefined;
var half: rl.RenderTexture2D = undefined;
var quarter: rl.RenderTexture2D = undefined;
var snap: rl.RenderTexture2D = undefined;

const white = rl.Color{ .r = 255, .g = 255, .b = 255, .a = 255 };

fn newRT(w: c_int, h: c_int) rl.RenderTexture2D {
    var rt = std.mem.zeroes(rl.RenderTexture2D);
    rt.id = rl.rlLoadFramebuffer();
    rt.texture.id = rl.rlLoadTexture(null, w, h, rl.RL_PIXELFORMAT_UNCOMPRESSED_R8G8B8A8, 1); // colour only, no depth
    rt.texture.width = w;
    rt.texture.height = h;
    rt.texture.mipmaps = 1;
    rt.texture.format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8;
    rl.rlFramebufferAttach(rt.id, rt.texture.id, rl.RL_ATTACHMENT_COLOR_CHANNEL0, rl.RL_ATTACHMENT_TEXTURE2D, 0);
    if (!rl.rlFramebufferComplete(rt.id)) log.print("render target {d}x{d}: framebuffer INCOMPLETE", .{ w, h });
    rl.rlDisableFramebuffer();
    rl.SetTextureFilter(rt.texture, rl.TEXTURE_FILTER_BILINEAR);
    rl.SetTextureWrap(rt.texture, rl.TEXTURE_WRAP_CLAMP);
    return rt;
}

fn ensureInit(w: f32, h: f32) void {
    if (ready) return;
    ready = true;
    W = w;
    H = h;
    S = w / 270.0;
    CH = @round(270.0 * h / w);
    DY = (CH - 480.0) / 2.0;
    log.print("snkrx scenes: surface {d:.0}x{d:.0}, scale {d:.4} px/unit, canvas 270x{d:.0} units, fight shift {d:.1} units", .{ w, h, S, CH, DY });
    sdf.init(S);
    assets.load(S);
    const iw: c_int = @intFromFloat(w);
    const ih: c_int = @intFromFloat(h);
    canvas = newRT(iw, ih);
    half = newRT(@divTrunc(iw, 2), @divTrunc(ih, 2));
    quarter = newRT(@divTrunc(iw, 4), @divTrunc(ih, 4));
    snap = newRT(iw, ih);
}

// ---- GL state helpers -------------------------------------------------------------------
fn noBlend() void {
    rl.rlDrawRenderBatchActive();
    rl.rlDisableColorBlend();
}

fn blendOn() void {
    rl.rlDrawRenderBatchActive();
    rl.rlEnableColorBlend();
}

/// Draw a render target's texture (stored upside down) into a pixel rectangle.
fn blit(rt: rl.RenderTexture2D, x: f32, y: f32, w: f32, h: f32, tint: rl.Color) void {
    const tw: f32 = @floatFromInt(rt.texture.width);
    const th: f32 = @floatFromInt(rt.texture.height);
    rl.DrawTexturePro(rt.texture, .{ .x = 0, .y = 0, .width = tw, .height = -th }, .{ .x = x, .y = y, .width = w, .height = h }, .{ .x = 0, .y = 0 }, 0, tint);
}

// ---- sprite helpers ---------------------------------------------------------------------
/// Atlas sprite, bottom-centre anchored at (cx, bottom) units, `h` units tall.
fn spr(id: Spr, cx: f32, bottom: f32, h: f32) void {
    const r = assets.spr_rect[@intFromEnum(id)];
    const hp = h * S;
    const wp = hp * r.width / r.height;
    rl.DrawTexturePro(assets.atlas, r, .{ .x = cx * S - wp / 2, .y = bottom * S - hp, .width = wp, .height = hp }, .{ .x = 0, .y = 0 }, 0, white);
}

/// Atlas sprite fitted in a box (units), centred, aspect kept.
fn sprFit(id: Spr, x: f32, y: f32, bw: f32, bh: f32) void {
    const r = assets.spr_rect[@intFromEnum(id)];
    const k = @min(bw / r.width, bh / r.height);
    const w = r.width * k;
    const h = r.height * k;
    rl.DrawTexturePro(assets.atlas, r, .{ .x = (x + (bw - w) / 2) * S, .y = (y + (bh - h) / 2) * S, .width = w * S, .height = h * S }, .{ .x = 0, .y = 0 }, 0, white);
}

fn tex(t: rl.Texture2D, x: f32, y: f32, w: f32, h: f32) void {
    const tw: f32 = @floatFromInt(t.width);
    const th: f32 = @floatFromInt(t.height);
    rl.DrawTexturePro(t, .{ .x = 0, .y = 0, .width = tw, .height = th }, .{ .x = x * S, .y = y * S, .width = w * S, .height = h * S }, .{ .x = 0, .y = 0 }, 0, white);
}

/// 9 alpha-blended quads. A w x h box covers (w+4) x (h+4) units: pieces overhang -1 left/top and +3 right/bottom.
/// Texture-pixel borders l/t/r/b show on screen as /4 units.
fn nine(t: rl.Texture2D, bl: f32, bt: f32, br: f32, bb: f32, x: f32, y: f32, w: f32, h: f32) void {
    const tw: f32 = @floatFromInt(t.width);
    const th: f32 = @floatFromInt(t.height);
    const sx = [4]f32{ 0, bl, tw - br, tw };
    const sy = [4]f32{ 0, bt, th - bb, th };
    const x0 = (x - 1) * S;
    const y0 = (y - 1) * S;
    const tot_w = (w + 4) * S;
    const tot_h = (h + 4) * S;
    const dx = [4]f32{ x0, x0 + bl / 4 * S, x0 + tot_w - br / 4 * S, x0 + tot_w };
    const dy = [4]f32{ y0, y0 + bt / 4 * S, y0 + tot_h - bb / 4 * S, y0 + tot_h };
    for (0..3) |j| {
        for (0..3) |i| {
            rl.DrawTexturePro(
                t,
                .{ .x = sx[i], .y = sy[j], .width = sx[i + 1] - sx[i], .height = sy[j + 1] - sy[j] },
                .{ .x = dx[i], .y = dy[j], .width = dx[i + 1] - dx[i], .height = dy[j + 1] - dy[j] },
                .{ .x = 0, .y = 0 },
                0,
                white,
            );
        }
    }
}

fn text(font: rl.Font, s: [:0]const u8, x: f32, y: f32, c: rl.Color) void {
    rl.DrawTextEx(font, s.ptr, .{ .x = x * S, .y = y * S }, @floatFromInt(font.baseSize), 0, c);
}

fn textWidth(font: rl.Font, s: [:0]const u8) f32 {
    return rl.MeasureTextEx(font, s.ptr, @floatFromInt(font.baseSize), 0).x / S;
}

/// snkrx InkText: the text drawn 9 times, 8 outline copies at +-0.75 units plus the face.
fn inkText(font: rl.Font, s: [:0]const u8, x: f32, y: f32) void {
    const o = 0.75;
    const ink = rl.Color{ .r = 52, .g = 28, .b = 16, .a = 255 };
    const offs = [8][2]f32{ .{ -o, -o }, .{ 0, -o }, .{ o, -o }, .{ -o, 0 }, .{ o, 0 }, .{ -o, o }, .{ 0, o }, .{ o, o } };
    for (offs) |d| text(font, s, x + d[0], y + d[1], ink);
    text(font, s, x, y, .{ .r = 255, .g = 248, .b = 228, .a = 255 });
}

fn inkTextCentered(font: rl.Font, s: [:0]const u8, cx: f32, y: f32) void {
    inkText(font, s, cx - textWidth(font, s) / 2, y);
}

// ---- fight layers a-f --------------------------------------------------------------------
const unit_ids = [4]Spr{ .lancer, .pinwheel, .bastion, .volt };
const unit_x = [4]f32{ 52, 112, 170, 226 };
const unit_y = [4]f32{ 405, 385, 410, 392 }; // feet, world units
const Enemy = struct { id: Spr, r: f32, x: f32, y: f32 }; // y = centre
const enemies = [6]Enemy{
    .{ .id = .brute, .r = 20, .x = 70, .y = 165 },
    .{ .id = .shielder, .r = 16, .x = 140, .y = 140 },
    .{ .id = .splitter, .r = 14, .x = 205, .y = 170 },
    .{ .id = .spitter, .r = 12, .x = 100, .y = 225 },
    .{ .id = .mite, .r = 10, .x = 170, .y = 235 },
    .{ .id = .bomber, .r = 16, .x = 232, .y = 215 },
};

fn drawArena() void {
    // 7 opaque quads, 1 art px : 1 screen px (art is 1080 wide, the surface is W wide), slight overlap.
    noBlend();
    const band = 2340.0 / 7.0;
    const dh = H / 7.0;
    for (0..7) |i| {
        const fi: f32 = @floatFromInt(i);
        const src_y = fi * band;
        const src_h = @min(band + 2.0, 2340.0 - src_y);
        rl.DrawTexturePro(assets.arena, .{ .x = 0, .y = src_y, .width = 1080, .height = src_h }, .{ .x = 0, .y = fi * dh, .width = W, .height = dh + 1.5 }, .{ .x = 0, .y = 0 }, 0, white);
    }
    blendOn();
}

fn drawGround() void {
    sdf.begin();
    // lanes
    sdf.rect(15, DY + 196, 240, 40, 8, 1, .{ .r = 30, .g = 52, .b = 24, .a = 100 });
    sdf.rect(15, DY + 250, 240, 40, 8, 1, .{ .r = 30, .g = 52, .b = 24, .a = 100 });
    // shadows
    for (0..4) |i| sdf.ellipse(unit_x[i], DY + unit_y[i] - 1, 15, 5, 0, .{ .r = 0, .g = 0, .b = 0, .a = 95 });
    for (enemies) |e| sdf.ellipse(e.x, DY + e.y + e.r - 1, 15, 5, 0, .{ .r = 0, .g = 0, .b = 0, .a = 95 });
    // ring of 3 ellipses around the acting unit
    for (0..3) |k| {
        const f: f32 = @floatFromInt(k);
        sdf.ellipse(unit_x[0], DY + unit_y[0] - 3, 22 + f * 7, 8 + f * 2.5, 1.5, .{ .r = 255, .g = 226, .b = 120, .a = 0 });
    }
    sdf.end();
}

fn drawWorldSprites() void {
    // objects under the actors
    spr(.log, 135, DY + 288, 20);
    spr(.block, 70, DY + 272, 20);
    spr(.block, 200, DY + 272, 20);
    const lever_xy = [4][2]f32{ .{ 28, 300 }, .{ 242, 300 }, .{ 40, 345 }, .{ 232, 345 } };
    for (lever_xy) |p| spr(.lever, p[0], DY + p[1], 20);
    for (enemies) |e| spr(e.id, e.x, DY + e.y + e.r, 2 * e.r);
    for (0..4) |i| spr(unit_ids[i], unit_x[i], DY + unit_y[i], 26);
}

fn drawOverlays() void {
    sdf.begin();
    for (enemies) |e| {
        const cy = DY + e.y;
        sdf.ellipse(e.x, cy, e.r + 3, e.r + 3, 1.5, .{ .r = 255, .g = 92, .b = 92, .a = 0 }); // vital arc ring
        const bx = e.x - 12;
        const by = cy - e.r - 9;
        sdf.rect(bx - 0.5, by - 0.5, 25, 4, 1.5, 0, .{ .r = 18, .g = 14, .b = 20, .a = 220 });
        sdf.rect(bx, by, 24, 3, 1, 0, .{ .r = 70, .g = 40, .b = 40, .a = 255 });
        sdf.rect(bx, by, 17, 3, 1, 0, .{ .r = 90, .g = 222, .b = 100, .a = 255 });
        sdf.rect(bx, by, 17, 1, 0.5, 0, .{ .r = 255, .g = 255, .b = 255, .a = 80 });
    }
    sdf.end();
}

var hud_quads: u32 = 0;

fn drawHud() void {
    const dark = Col{ .r = 38, .g = 30, .b = 52 };
    const mid = Col{ .r = 74, .g = 60, .b = 98 };
    const hi = Col{ .r = 255, .g = 255, .b = 255, .a = 70 };
    const green = Col{ .r = 90, .g = 222, .b = 100 };
    const blue = Col{ .r = 80, .g = 150, .b = 255 };
    sdf.begin();
    // top strip y 13..54
    sdf.rect(46, 13, 178, 22, 11, 1, dark);
    sdf.rect(50, 17, 120, 14, 7, 0, .{ .r = 232, .g = 181, .b = 62 });
    sdf.rect(50, 17, 120, 5, 2.5, 0, hi);
    const tile_sz = [7]f32{ 30, 26, 22, 22, 26, 22, 30 };
    var tx: f32 = 6;
    for (tile_sz, 0..) |sz, i| {
        const ty: f32 = 24 + (30 - sz) / 2;
        sdf.rect(tx, ty, sz, sz, 5, 1.5, mid);
        sdf.rect(tx + 2, ty + 2, sz - 4, sz - 4, 4, 0, dark);
        sdf.rect(tx + 3, ty + 3, sz - 6, 4, 2, 0, hi);
        sdf.rect(tx + 2, ty + sz - 6, sz - 4, 3, 1.5, 0, .{ .r = 20, .g = 16, .b = 24 });
        sdf.rect(tx + 2, ty + sz - 6, (sz - 4) * (0.45 + 0.08 * @as(f32, @floatFromInt(i))), 3, 1.5, 0, green);
        // buff dots under the tile
        for (0..4) |d| sdf.rect(tx + 2 + @as(f32, @floatFromInt(d)) * 5.5, 56 - 1, 4, 4, 2, 0, blue);
        tx += sz + 5;
    }
    for (0..3) |i| sdf.rect(176 + @as(f32, @floatFromInt(i)) * 32, 38, 30, 12, 6, 1, mid);
    // wave progress pips
    for (0..40) |i| sdf.rect(15 + @as(f32, @floatFromInt(i)) * 6, 64, 4, 4, 2, 0, if (i < 22) Col{ .r = 232, .g = 181, .b = 62 } else mid);
    // bottom dock y = CH - 62
    const dy = CH - 62;
    for (0..4) |i| {
        const px: f32 = 8 + @as(f32, @floatFromInt(i)) * 52;
        sdf.rect(px, dy, 44, 44, 7, 2, mid);
        sdf.rect(px + 2, dy + 2, 40, 40, 5, 0, dark);
        sdf.rect(px + 3, dy + 3, 38, 8, 4, 0, hi);
        sdf.rect(px + 2, dy + 34, 40, 8, 3, 0, .{ .r = 20, .g = 16, .b = 24, .a = 200 });
        sdf.rect(px + 4, dy + 36, 22, 4, 2, 0, green);
        sdf.rect(px + 30, dy + 36, 8, 4, 2, 0, blue);
        for (0..8) |d| sdf.rect(px + 2 + @as(f32, @floatFromInt(d)) * 5, dy - 5, 4, 3, 1.5, 0, if (d < 5) Col{ .r = 255, .g = 214, .b = 90 } else mid);
    }
    for ([2]f32{ dy + 48, dy + 55 }, 0..) |by, k| {
        const c = if (k == 0) green else blue;
        sdf.rect(8, by, 206, 6, 3, 1, dark);
        sdf.rect(10, by + 1.5, 160, 3, 1.5, 0, c);
        sdf.rect(10, by + 1.5, 160, 1, 0.5, 0, hi);
        for (0..4) |t| sdf.rect(60 + @as(f32, @floatFromInt(t)) * 40, by + 1, 1, 4, 0, 0, .{ .r = 0, .g = 0, .b = 0, .a = 120 });
    }
    sdf.rect(222, dy, 40, 40, 8, 2, mid);
    for (0..20) |i| sdf.rect(14 + @as(f32, @floatFromInt(i)) * 12, dy - 12, 8, 3, 1.5, 0, if (i % 3 == 0) blue else mid);
    sdf.end();

    // ~20 atlas sprites
    for (0..4) |i| sprFit(unit_ids[i], 8 + @as(f32, @floatFromInt(i)) * 52 + 4, dy + 4, 36, 30);
    sprFit(.volt, 223, dy + 1, 38, 38);
    const head_ids = [7]Spr{ .lancer, .brute, .bomber, .mite, .pinwheel, .spitter, .bastion };
    var hx: f32 = 6;
    for (tile_sz, 0..) |sz, i| {
        sprFit(head_ids[i], hx + 3, 24 + (30 - sz) / 2 + 5, sz - 6, sz - 12);
        hx += sz + 5;
    }
    for (0..8) |i| sprFit(unit_ids[i % 4], 12 + @as(f32, @floatFromInt(i)) * 14, 70, 10, 10);

    // snkrx submits one full-width x 93-unit rect at alpha 0 every frame
    sdf.begin();
    sdf.rect(0, CH - 93, 270, 93, 0, 0, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    sdf.end();
}

fn drawFightLayers() void {
    drawArena();
    drawGround();
    drawWorldSprites();
    drawOverlays();
    drawHud();
}

// ---- pause card --------------------------------------------------------------------------
const row_y = [4]f32{ 154, 188, 222, 256 };
const names = [4][:0]const u8{ "Lancer", "Pinwheel", "Bastion", "Volt" };
const hp_text = [4][:0]const u8{ "128/140", "96/120", "210/210", "88/100" };
const icon_cells = [8][2]f32{ .{ 0, 0 }, .{ 128, 0 }, .{ 256, 0 }, .{ 384, 0 }, .{ 512, 0 }, .{ 640, 0 }, .{ 768, 0 }, .{ 896, 0 } };

fn icon(sx: f32, sy: f32, sw: f32, sh: f32, x: f32, y: f32, size: f32) void {
    rl.DrawTexturePro(assets.icons, .{ .x = sx, .y = sy, .width = sw, .height = sh }, .{ .x = x * S, .y = y * S, .width = size * S, .height = size * S }, .{ .x = 0, .y = 0 }, 0, white);
}

fn drawPauseCard() void {
    // dim: deliberately 270x480 units, not full height
    sdf.begin();
    sdf.rect(0, 0, 270, 480, 0, 0, .{ .r = 0, .g = 0, .b = 0, .a = 190 });
    sdf.end();

    nine(assets.panel, 32, 32, 40, 44, 16, 100, 238, 306);
    nine(assets.ribbon, 28, 16, 36, 24, 94, 88, 74, 32);
    inkTextCentered(assets.lilita20, "PAUSED", 94 + 37, 90);

    nine(assets.panel, 32, 32, 40, 44, 26, 126, 218, 24);
    sdf.begin();
    sdf.rect(27, 127, 216, 24, 0, 0, .{ .r = 232, .g = 181, .b = 62 });
    sdf.end();
    inkText(assets.lilita15, "TEAM", 34, 130);

    for (0..4) |i| {
        const y = row_y[i];
        rl.DrawTexturePro(assets.striker[i], .{ .x = 0, .y = 0, .width = @floatFromInt(assets.striker[i].width), .height = @floatFromInt(assets.striker[i].height) }, .{ .x = 26 * S, .y = y * S, .width = 30 * S, .height = 30 * S }, .{ .x = 0, .y = 0 }, 0, white);
        text(assets.fredoka10, names[i], 62, y + 2, .{ .r = 60, .g = 40, .b = 30, .a = 255 });
        for (0..2) |k| {
            const px: f32 = 62 + @as(f32, @floatFromInt(k)) * 22;
            nine(assets.item, 20, 20, 28, 28, px, y + 14, 18, 18);
            const c = icon_cells[(i * 2 + k) % 8];
            icon(c[0], c[1], 128, 128, px + 1, y + 15, 16);
        }
        text(assets.lilita10, hp_text[i], 200, y + 10, .{ .r = 60, .g = 40, .b = 30, .a = 255 });
    }
    // 3 tiny SDF pips on each perk tile (one shader pass for all rows)
    sdf.begin();
    for (0..4) |i| {
        for (0..2) |k| {
            for (0..3) |p| sdf.rect(62 + @as(f32, @floatFromInt(k)) * 22 + 4 + @as(f32, @floatFromInt(p)) * 4, row_y[i] + 14 + 15, 2, 2, 1, 0, .{ .r = 255, .g = 214, .b = 90 });
        }
    }
    sdf.end();
    text(assets.lilita10, "Team perks", 26, 290, .{ .r = 60, .g = 40, .b = 30, .a = 255 });

    nine(assets.btn_green, 36, 24, 44, 32, 32, 314, 206, 40);
    inkTextCentered(assets.lilita20, "RESUME", 32 + 103, 321);
    nine(assets.btn_blue, 36, 24, 44, 32, 26, 364, 104, 32);
    inkText(assets.lilita15, "SETTINGS", 52, 368);
    icon(0, 640, 128, 128, 34, 369, 12);
    nine(assets.btn_red, 36, 24, 44, 32, 140, 364, 104, 32);
    inkTextCentered(assets.lilita15, "QUIT RUN", 140 + 52, 368);
}

// ---- glow chain g, back buffer h ----------------------------------------------------------
fn glowChain() void {
    const hw = W / 2;
    const hh = H / 2;
    const qw = W / 4;
    const qh = H / 4;
    // canvas -> half (opaque, linear), then threshold with REVERSE_SUBTRACT, One/One, colour 0.55
    rl.BeginTextureMode(half);
    noBlend();
    blit(canvas, 0, 0, hw, hh, white);
    blendOn();
    rl.rlSetBlendFactorsSeparate(rl.RL_ONE, rl.RL_ONE, rl.RL_ONE, rl.RL_ONE, rl.RL_FUNC_REVERSE_SUBTRACT, rl.RL_FUNC_ADD);
    rl.BeginBlendMode(rl.BLEND_CUSTOM_SEPARATE);
    rl.DrawRectangle(0, 0, @intFromFloat(hw), @intFromFloat(hh), .{ .r = 140, .g = 140, .b = 140, .a = 0 });
    rl.EndBlendMode();
    rl.EndTextureMode();
    // half -> quarter
    rl.BeginTextureMode(quarter);
    noBlend();
    blit(half, 0, 0, qw, qh, white);
    rl.EndTextureMode();
    // quarter -> half
    rl.BeginTextureMode(half);
    noBlend();
    blit(quarter, 0, 0, hw, hh, white);
    rl.EndTextureMode();
    blendOn();
}

fn backBufferOld() void {
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    noBlend();
    blit(canvas, 0, 0, W, H, white);
    blendOn();
    rl.BeginBlendMode(rl.BLEND_ADDITIVE);
    blit(half, 0, 0, W, H, .{ .r = 255, .g = 255, .b = 255, .a = 204 }); // white * 0.8
    rl.EndBlendMode();
}

fn clearCanvasBegin() void {
    rl.BeginTextureMode(canvas);
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
}

// ---- scenes ------------------------------------------------------------------------------
var quads_logged = false;

fn logQuads(what: []const u8) void {
    if (quads_logged) return;
    quads_logged = true;
    log.print("{s}: {d} SDF quads submitted per frame", .{ what, sdf.frame_quads });
}

fn init(w: f32, h: f32) void {
    ensureInit(w, h);
}

fn enterReset() void {
    quads_logged = false;
}

fn noUpdate(t: f64) void {
    _ = t;
}

fn warmPhase(t: f64) Phase {
    return .{ .id = if (t < 1.0) 0 else 1 };
}

fn fightOldDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    sdf.frame_quads = 0;
    clearCanvasBegin();
    drawFightLayers();
    rl.EndTextureMode();
    glowChain();
    backBufferOld();
    logQuads("fight OLD");
}

fn fightNowDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    sdf.frame_quads = 0;
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    drawFightLayers();
    logQuads("fight NOW");
}

fn pauseOldDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    sdf.frame_quads = 0;
    clearCanvasBegin();
    drawFightLayers();
    drawPauseCard();
    rl.EndTextureMode();
    glowChain();
    backBufferOld();
    logQuads("pause OLD");
}

fn pauseNowEnter() void {
    enterReset();
    // a-e once into the snapshot
    rl.BeginTextureMode(snap);
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    drawArena();
    drawGround();
    drawWorldSprites();
    drawOverlays();
    rl.EndTextureMode();
}

fn pauseNowDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    sdf.frame_quads = 0;
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    noBlend();
    blit(snap, 0, 0, W, H, white);
    blendOn();
    drawHud();
    drawPauseCard();
    logQuads("pause NOW (per frame, excl. the one-off snapshot)");
}

pub const fight_old = Scene{ .name = "fight OLD", .warmup = 1.0, .init = init, .enter = enterReset, .update = noUpdate, .draw = fightOldDraw, .phase = warmPhase };
pub const fight_now = Scene{ .name = "fight NOW", .warmup = 1.0, .init = init, .enter = enterReset, .update = noUpdate, .draw = fightNowDraw, .phase = warmPhase };
pub const pause_old = Scene{ .name = "pause OLD", .warmup = 1.0, .init = init, .enter = enterReset, .update = noUpdate, .draw = pauseOldDraw, .phase = warmPhase };
pub const pause_now = Scene{ .name = "pause NOW", .warmup = 1.0, .init = init, .enter = pauseNowEnter, .update = noUpdate, .draw = pauseNowDraw, .phase = warmPhase };

// ---- SDF ladder: N full-screen SDF rounded-rect quads, alpha blended -------------------------
const sdf_ns = [_]u32{ 1, 2, 4, 8 };
const sdf_step_s = 4.0;

fn sdfStep(t: f64) usize {
    return @as(usize, @intFromFloat(t / sdf_step_s)) % sdf_ns.len;
}

fn sdfLadderPhase(t: f64) Phase {
    const n = sdf_ns[sdfStep(t)];
    return .{ .id = n, .units = n };
}

fn sdfLadderDraw(t: f64, w: f32, h: f32) void {
    _ = .{ w, h };
    rl.ClearBackground(.{ .r = 16, .g = 16, .b = 24, .a = 255 });
    const n = sdf_ns[sdfStep(t)];
    sdf.begin();
    for (0..n) |i| {
        const k: u8 = @intCast(i * 17 % 64);
        sdf.rect(0, 0, 270, CH, 12, 2, .{ .r = 255 - k, .g = 200 + k / 2, .b = 190 + k, .a = 110 });
    }
    sdf.end();
}

pub const sdf_ladder = Scene{ .name = "SDF ladder", .duration = 16.0, .init = init, .update = noUpdate, .draw = sdfLadderDraw, .phase = sdfLadderPhase };
