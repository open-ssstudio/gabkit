//! snkrx hub frames: Home, the Story (campaign) page, Story drawn over Home, and Story from one atlas.
//! Story mirrors snkrx's Story.gusx: a full-screen Bg rectangle and Backdrop art, the map frame and art, four nodes,
//! the boss, the chest panel, the quest line, Play and the nav bar, with InkText drawn 9 times per string.
//! The separate-texture kit switches texture between elements as Gum does (one batch per switch); the atlas kit draws
//! the same quads from one texture (fonts included) and drops the Bg rectangle the Backdrop hides.
//! Laid out in canvas units (270 wide), scaled by W/270, like snk.zig.
const std = @import("std");
const rl = @import("rl");
const log = @import("log.zig");
const assets = @import("assets.zig");
const sc = @import("scene.zig");

const Scene = sc.Scene;
const Phase = sc.Phase;

/// A texture region: the whole texture (separate kit) or its place in the atlas.
const Tx = struct { tex: rl.Texture2D, src: rl.Rectangle };

const Kit = struct {
    white: Tx,
    panel: Tx,
    item: Tx,
    ribbon: Tx,
    btn_green: Tx,
    btn_blue: Tx,
    btn_yellow: Tx,
    icons: Tx,
    bg: Tx,
    map: Tx,
    boss: Tx,
    chest: Tx,
    hero: Tx,
    bar: Tx,
    ink20: rl.Font,
    ink15: rl.Font,
    ink10: rl.Font,
    fred10: rl.Font,
};

var sep: Kit = undefined;
var one: Kit = undefined;
var ready = false;
var W: f32 = 0;
var H: f32 = 0;
var S: f32 = 1;
var CH: f32 = 600;

const white = rl.Color{ .r = 255, .g = 255, .b = 255, .a = 255 };
const brown = rl.Color{ .r = 60, .g = 40, .b = 30, .a = 255 };

// ---- loading ---------------------------------------------------------------------------------
const Src = struct { rel: []const u8, w: c_int, h: c_int };
const srcs = [_]Src{
    .{ .rel = "", .w = 4, .h = 4 }, // white
    .{ .rel = "Ui/panel.png", .w = 256, .h = 256 },
    .{ .rel = "Ui/item.png", .w = 176, .h = 176 },
    .{ .rel = "Ui/ribbon.png", .w = 256, .h = 68 },
    .{ .rel = "Ui/btn-green.png", .w = 296, .h = 144 },
    .{ .rel = "Ui/btn-blue.png", .w = 296, .h = 144 },
    .{ .rel = "Ui/btn-yellow.png", .w = 296, .h = 144 },
    .{ .rel = "Ui/icons.png", .w = 1024, .h = 1664 },
    .{ .rel = "Ui/art_bg-mossbank.png", .w = 540, .h = 960 },
    .{ .rel = "Ui/art_map-mossbank.png", .w = 508, .h = 400 },
    .{ .rel = "Ui/art_boss-maw.png", .w = 270, .h = 270 },
    .{ .rel = "Ui/art_chest.png", .w = 288, .h = 230 },
    .{ .rel = "Ui/art_home-lancer.png", .w = 300, .h = 300 },
    .{ .rel = "Ui/bar.png", .w = 32, .h = 32 },
};
const font_files = [4][]const u8{ "Fonts/LilitaOne-Regular.ttf", "Fonts/LilitaOne-Regular.ttf", "Fonts/LilitaOne-Regular.ttf", "Fonts/Fredoka-SemiBold.ttf" };
const font_units = [4]f32{ 20, 15, 10, 10 };
const pad = 4; // raylib's default glyph padding

fn loadRgba(s: Src) rl.Image {
    if (s.rel.len == 0) return rl.GenImageColor(s.w, s.h, white);
    return assets.loadImage(s.rel, s.w, s.h); // already RGBA8
}

fn texFrom(img: rl.Image) rl.Texture2D {
    const t = rl.LoadTextureFromImage(img);
    rl.SetTextureFilter(t, rl.TEXTURE_FILTER_BILINEAR);
    rl.SetTextureWrap(t, rl.TEXTURE_WRAP_CLAMP);
    return t;
}

fn whole(t: rl.Texture2D) Tx {
    return .{ .tex = t, .src = .{ .x = 0, .y = 0, .width = @floatFromInt(t.width), .height = @floatFromInt(t.height) } };
}

fn kitFrom(tx: [srcs.len]Tx, fonts: [4]rl.Font) Kit {
    return .{
        .white = tx[0],      .panel = tx[1],      .item = tx[2],       .ribbon = tx[3], .btn_green = tx[4],
        .btn_blue = tx[5],   .btn_yellow = tx[6], .icons = tx[7],      .bg = tx[8],     .map = tx[9],
        .boss = tx[10],      .chest = tx[11],     .hero = tx[12],      .bar = tx[13],   .ink20 = fonts[0],
        .ink15 = fonts[1],   .ink10 = fonts[2],   .fred10 = fonts[3],
    };
}

/// A font's glyphs and its atlas image, built on the CPU so the image can be packed (a GPU readback of a GRAY_ALPHA
/// texture is not portable to GLES).
const FontParts = struct { glyphs: [*c]rl.GlyphInfo, recs: [*c]rl.Rectangle, count: c_int, size: c_int, img: rl.Image };

fn fontParts(rel: []const u8, units: f32) ?FontParts {
    var size: c_int = 0;
    const data = rl.LoadFileData(assets.path(rel), &size);
    if (data == null) return null;
    defer rl.UnloadFileData(data);
    const px: c_int = @intFromFloat(@round(units * S));
    var count: c_int = 0;
    const gi = rl.LoadFontData(data, size, px, null, 0, rl.FONT_DEFAULT, &count);
    if (gi == null or count == 0) return null;
    var recs: [*c]rl.Rectangle = null;
    var img = rl.GenImageFontAtlas(gi, &recs, count, px, pad, 0);
    rl.ImageFormat(&img, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8);
    return .{ .glyphs = gi, .recs = recs, .count = count, .size = px, .img = img };
}

fn buildKits() void {
    var imgs: [srcs.len]rl.Image = undefined;
    var tx: [srcs.len]Tx = undefined;
    for (srcs, 0..) |s, i| {
        imgs[i] = loadRgba(s);
        tx[i] = whole(texFrom(imgs[i]));
    }
    sep = kitFrom(tx, .{ assets.lilita20, assets.lilita15, assets.lilita10, assets.fredoka10 });

    var parts: [4]?FontParts = undefined;
    for (0..4) |i| parts[i] = fontParts(font_files[i], font_units[i]);

    // Shelf-pack every image and font page into one RGBA texture, tallest first.
    const n = srcs.len + 4;
    var dims: [n][2]c_int = undefined;
    for (0..srcs.len) |i| dims[i] = .{ imgs[i].width, imgs[i].height };
    for (0..4) |i| dims[srcs.len + i] = if (parts[i]) |p| .{ p.img.width, p.img.height } else .{ 0, 0 };
    var order: [n]usize = undefined;
    for (0..n) |i| order[i] = i;
    std.mem.sort(usize, &order, &dims, struct {
        fn lt(d: *const [n][2]c_int, a: usize, b: usize) bool {
            return d[a][1] > d[b][1];
        }
    }.lt);
    const aw: c_int = 4096;
    var pos: [n][2]c_int = undefined;
    var x: c_int = 0;
    var y: c_int = 0;
    var row_h: c_int = 0;
    for (order) |i| {
        if (x + dims[i][0] > aw) {
            x = 0;
            y += row_h + 2;
            row_h = 0;
        }
        pos[i] = .{ x, y };
        x += dims[i][0] + 2;
        row_h = @max(row_h, dims[i][1]);
    }
    const ah: c_int = (y + row_h + 3) & ~@as(c_int, 3);
    const atlas = rl.GenImageColor(aw, ah, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    defer rl.UnloadImage(atlas);
    const dst: [*]u8 = @ptrCast(atlas.data.?);
    for (0..n) |i| {
        const img = if (i < srcs.len) imgs[i] else if (parts[i - srcs.len]) |p| p.img else continue;
        const w: usize = @intCast(img.width);
        const h: usize = @intCast(img.height);
        const src: [*]const u8 = @ptrCast(img.data.?);
        const ox: usize = @intCast(pos[i][0]);
        const oy: usize = @intCast(pos[i][1]);
        for (0..h) |ry| {
            const d = ((oy + ry) * @as(usize, @intCast(aw)) + ox) * 4;
            @memcpy(dst[d .. d + w * 4], src[ry * w * 4 .. (ry + 1) * w * 4]);
        }
    }
    const atlas_tex = texFrom(atlas);
    var atx: [srcs.len]Tx = undefined;
    for (0..srcs.len) |i| {
        atx[i] = .{ .tex = atlas_tex, .src = .{ .x = @floatFromInt(pos[i][0]), .y = @floatFromInt(pos[i][1]), .width = @floatFromInt(imgs[i].width), .height = @floatFromInt(imgs[i].height) } };
        rl.UnloadImage(imgs[i]);
    }
    var fonts: [4]rl.Font = .{ sep.ink20, sep.ink15, sep.ink10, sep.fred10 };
    for (0..4) |i| {
        const p = parts[i] orelse continue;
        const k = srcs.len + i;
        for (0..@intCast(p.count)) |g| {
            p.recs[g].x += @floatFromInt(pos[k][0]);
            p.recs[g].y += @floatFromInt(pos[k][1]);
        }
        fonts[i] = .{ .baseSize = p.size, .glyphCount = p.count, .glyphPadding = pad, .texture = atlas_tex, .recs = p.recs, .glyphs = p.glyphs };
        rl.UnloadImage(p.img);
    }
    one = kitFrom(atx, fonts);
    log.print("story: UI atlas {d}x{d} RGBA, {d} images + {d} font pages", .{ aw, ah, srcs.len, 4 });
}

fn init(w: f32, h: f32) void {
    if (ready) return;
    ready = true;
    W = w;
    H = h;
    S = w / 270.0;
    CH = @round(270.0 * h / w);
    buildKits();
}

// ---- counted drawing -------------------------------------------------------------------------
var last_id: c_uint = 0;
var switches: u32 = 0;
var quads: u32 = 0;

fn note(id: c_uint, count: u32) void {
    if (id != last_id) {
        switches += 1;
        last_id = id;
    }
    quads += count;
}

fn quad(t: Tx, sx: f32, sy: f32, sw: f32, sh: f32, x: f32, y: f32, w: f32, h: f32, tint: rl.Color) void {
    note(t.tex.id, 1);
    rl.DrawTexturePro(t.tex, .{ .x = t.src.x + sx, .y = t.src.y + sy, .width = sw, .height = sh }, .{ .x = x * S, .y = y * S, .width = w * S, .height = h * S }, .{ .x = 0, .y = 0 }, 0, tint);
}

fn full(t: Tx, x: f32, y: f32, w: f32, h: f32) void {
    quad(t, 0, 0, t.src.width, t.src.height, x, y, w, h, white);
}

/// Fills the box, cropping the art to its aspect (Gum's cover fit).
fn cover(t: Tx, x: f32, y: f32, w: f32, h: f32) void {
    const k = @max(w / t.src.width, h / t.src.height);
    const sw = w / k;
    const sh = h / k;
    quad(t, (t.src.width - sw) / 2, (t.src.height - sh) / 2, sw, sh, x, y, w, h, white);
}

fn rect(k: *const Kit, x: f32, y: f32, w: f32, h: f32, c: rl.Color) void {
    quad(k.white, 1, 1, 2, 2, x, y, w, h, c);
}

/// 9-slice with texture borders shown at /4 (the kit art is 4x).
fn nine(t: Tx, b: [4]f32, x: f32, y: f32, w: f32, h: f32) void {
    const sx = [4]f32{ 0, b[0], t.src.width - b[2], t.src.width };
    const sy = [4]f32{ 0, b[1], t.src.height - b[3], t.src.height };
    const dx = [4]f32{ x, x + b[0] / 4, x + w - b[2] / 4, x + w };
    const dy = [4]f32{ y, y + b[1] / 4, y + h - b[3] / 4, y + h };
    for (0..3) |j| {
        for (0..3) |i| quad(t, sx[i], sy[j], sx[i + 1] - sx[i], sy[j + 1] - sy[j], dx[i], dy[j], dx[i + 1] - dx[i], dy[j + 1] - dy[j], white);
    }
}

const B_PANEL = [4]f32{ 32, 32, 40, 44 };
const B_ITEM = [4]f32{ 20, 20, 28, 28 };
const B_BTN = [4]f32{ 36, 24, 44, 32 };
const B_RIB = [4]f32{ 28, 16, 36, 24 };

fn icon(k: *const Kit, cell: u32, x: f32, y: f32, size: f32) void {
    const c = cell % 104;
    quad(k.icons, @floatFromInt((c % 8) * 128), @floatFromInt((c / 8) * 128), 128, 128, x, y, size, size, white);
}

fn glyphs(s: [:0]const u8) u32 {
    var n: u32 = 0;
    for (s) |c| n += @intFromBool(c != ' ');
    return n;
}

fn text(f: rl.Font, s: [:0]const u8, x: f32, y: f32, c: rl.Color) void {
    note(f.texture.id, glyphs(s));
    rl.DrawTextEx(f, s.ptr, .{ .x = x * S, .y = y * S }, @floatFromInt(f.baseSize), 0, c);
}

fn width(f: rl.Font, s: [:0]const u8) f32 {
    return rl.MeasureTextEx(f, s.ptr, @floatFromInt(f.baseSize), 0).x / S;
}

/// snkrx InkText: 8 outline copies and the face.
fn ink(f: rl.Font, s: [:0]const u8, x: f32, y: f32) void {
    const o = 0.75;
    const offs = [8][2]f32{ .{ -o, -o }, .{ 0, -o }, .{ o, -o }, .{ -o, 0 }, .{ o, 0 }, .{ -o, o }, .{ 0, o }, .{ o, o } };
    for (offs) |d| text(f, s, x + d[0], y + d[1], .{ .r = 52, .g = 28, .b = 16, .a = 255 });
    text(f, s, x, y, .{ .r = 255, .g = 248, .b = 228, .a = 255 });
}

fn inkMid(f: rl.Font, s: [:0]const u8, cx: f32, y: f32) void {
    ink(f, s, cx - width(f, s) / 2, y);
}

fn pill(k: *const Kit, x: f32, y: f32, w: f32, cell: u32, s: [:0]const u8) void {
    nine(k.item, B_ITEM, x, y, w, 18);
    icon(k, cell, x + 1, y + 1, 16);
    text(k.fred10, s, x + 22, y + 4, brown);
    icon(k, 9, x + w - 15, y + 3, 12); // the "+" button
}

// ---- Home ------------------------------------------------------------------------------------
fn drawHome(k: *const Kit) void {
    cover(k.map, 0, 0, 270, CH);
    full(k.hero, 80, CH * 0.36, 110, 110);
    // top
    nine(k.item, B_ITEM, 4, 4, 32, 32);
    full(k.hero, 6, 6, 28, 28);
    pill(k, 110, 8, 76, 1, "0");
    pill(k, 190, 8, 76, 2, "0");
    nine(k.item, B_ITEM, 150, 30, 116, 18);
    icon(k, 3, 152, 31, 16);
    text(k.fred10, "Beginner event", 170, 34, brown);
    text(k.fred10, "1/7", 245, 34, brown);
    // side icons
    const side = [_][:0]const u8{ "Events", "Settings", "Pals" };
    for (side, 0..) |s, i| {
        const y: f32 = 100 + @as(f32, @floatFromInt(i)) * 42;
        icon(k, @intCast(10 + i), 234, y, 28);
        ink(k.fred10, s, 234, y + 26);
    }
    icon(k, 14, 8, 150, 28);
    ink(k.fred10, "Mail", 10, 176);
    // bottom
    nine(k.panel, B_PANEL, 4, CH - 98, 80, 44);
    cover(k.map, 8, CH - 94, 72, 36);
    ink(k.ink15, "1-1", 10, CH - 78);
    nine(k.btn_yellow, B_BTN, 90, CH - 98, 176, 44);
    inkMid(k.ink20, "PLAY", 178, CH - 88);
    const row = [_][:0]const u8{ "Shop", "Heroes", "Summon", "Pass" };
    const rx = [4]f32{ 4, 46, 184, 226 };
    for (row, 0..) |s, i| {
        nine(k.item, B_ITEM, rx[i], CH - 48, 40, 40);
        icon(k, @intCast(20 + i), rx[i] + 6, CH - 46, 28);
        inkMid(k.fred10, s, rx[i] + 20, CH - 16);
    }
}

// ---- Story -----------------------------------------------------------------------------------
const node_xy = [4][2]f32{ .{ 22, 222 }, .{ 84, 180 }, .{ 140, 214 }, .{ 190, 160 } };

fn drawStory(k: *const Kit, with_bg: bool) void {
    if (with_bg) rect(k, 0, 0, 270, CH, .{ .r = 236, .g = 220, .b = 186, .a = 255 }); // Gum Bg, under the Backdrop
    cover(k.bg, 0, 0, 270, CH);
    // top bar
    nine(k.panel, B_PANEL, 0, 0, 270, 44);
    nine(k.item, B_ITEM, 4, 6, 32, 32);
    icon(k, 30, 8, 10, 24);
    ink(k.ink20, "Story", 42, 12);
    pill(k, 110, 12, 76, 1, "0");
    pill(k, 190, 12, 76, 2, "0");
    // region ribbon and arrows
    nine(k.ribbon, B_RIB, 42, 54, 186, 30);
    inkMid(k.ink20, "Mossbank Ruins", 135, 58);
    for ([2]f32{ 6, 230 }) |x| {
        nine(k.item, B_ITEM, x, 52, 34, 34);
        icon(k, 31, x + 5, 57, 24);
    }
    // map
    nine(k.panel, B_PANEL, 8, 96, 254, 200);
    full(k.map, 9, 97, 252, 198);
    for (node_xy, 0..) |p, i| {
        nine(k.item, B_ITEM, p[0], p[1], 34, 34);
        icon(k, @intCast(40 + i), p[0] + 5, p[1] + 5, 24);
        for (0..3) |s| icon(k, 5, p[0] + 2 + @as(f32, @floatFromInt(s)) * 10, p[1] + 36, 9);
    }
    nine(k.item, B_ITEM, 208, 104, 44, 44);
    full(k.boss, 210, 106, 40, 40);
    ink(k.ink10, "Maw", 220, 150);
    // chest panel
    nine(k.panel, B_PANEL, 8, 305, 254, 60);
    nine(k.bar, .{ 8, 8, 8, 8 }, 16, 326, 176, 14);
    rect(k, 18, 328, 4, 10, .{ .r = 232, .g = 181, .b = 62, .a = 255 });
    text(k.fred10, "0/5 stars", 84, 328, brown);
    rect(k, 200, 311, 54, 48, .{ .r = 120, .g = 84, .b = 50, .a = 255 });
    nine(k.panel, B_PANEL, 202, 313, 50, 44);
    full(k.chest, 207, 317, 40, 32);
    ink(k.ink10, "5", 236, 344);
    icon(k, 1, 242, 344, 10);
    // quest line
    ink(k.ink15, "Quest 1: The bog", 8, 374);
    for (0..2) |i| {
        const x: f32 = 8 + @as(f32, @floatFromInt(i)) * 64;
        nine(k.item, B_ITEM, x, 396, 60, 16);
        icon(k, @intCast(50 + i), x + 2, 397, 14);
        text(k.fred10, if (i == 0) "Swamp" else "Thorns", x + 18, 399, brown);
    }
    nine(k.btn_green, B_BTN, 162, 372, 100, 40);
    inkMid(k.ink20, "Play", 212, 381);
    // nav bar
    nine(k.panel, B_PANEL, 0, CH - 52, 270, 52);
    const tabs = [_][:0]const u8{ "Shop", "Heroes", "Battle", "Summon", "Pass" };
    for (tabs, 0..) |s, i| {
        const cx: f32 = 27 + @as(f32, @floatFromInt(i)) * 54;
        if (i == 2) {
            nine(k.btn_yellow, B_BTN, cx - 27, CH - 62, 54, 60);
            icon(k, 60, cx - 16, CH - 58, 32);
            inkMid(k.ink15, s, cx, CH - 22);
        } else {
            icon(k, @intCast(61 + i), cx - 12, CH - 46, 24);
            inkMid(k.fred10, s, cx, CH - 18);
        }
    }
}

// ---- scenes ----------------------------------------------------------------------------------
var logged = false;

fn begin() void {
    last_id = 0;
    switches = 0;
    quads = 0;
    rl.ClearBackground(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
}

fn end(what: []const u8) void {
    if (logged) return;
    logged = true;
    log.print("{s}: {d} quads, {d} texture switches per frame", .{ what, quads, switches });
}

fn enter() void {
    logged = false;
}

fn noUpdate(t: f64) void {
    _ = t;
}

fn warmPhase(t: f64) Phase {
    return .{ .id = if (t < 1.0) 0 else 1 };
}

fn homeDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    begin();
    drawHome(&sep);
    end("home");
}

fn storyDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    begin();
    drawStory(&sep, true);
    end("story");
}

fn storyHomeDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    begin();
    drawHome(&sep);
    drawStory(&sep, true);
    end("story over home");
}

fn storyAtlasDraw(t: f64, w: f32, h: f32) void {
    _ = .{ t, w, h };
    begin();
    drawStory(&one, false);
    end("story atlas");
}

pub const home = Scene{ .name = "home", .warmup = 1.0, .init = init, .enter = enter, .update = noUpdate, .draw = homeDraw, .phase = warmPhase };
pub const story = Scene{ .name = "story", .warmup = 1.0, .init = init, .enter = enter, .update = noUpdate, .draw = storyDraw, .phase = warmPhase };
pub const story_home = Scene{ .name = "story+home", .warmup = 1.0, .init = init, .enter = enter, .update = noUpdate, .draw = storyHomeDraw, .phase = warmPhase };
pub const story_atlas = Scene{ .name = "story atlas", .warmup = 1.0, .init = init, .enter = enter, .update = noUpdate, .draw = storyAtlasDraw, .phase = warmPhase };
