//! snkrx art for the benchmark scenes. Desktop reads straight from the snkrx Content dir (build option
//! -Dsnkrx-content); on Android the same relative paths are APK assets (copied in by scripts/package-apk.sh from
//! assets.txt) read through raylib's __wrap_fopen. A missing file is logged and replaced by a same-size placeholder.
const std = @import("std");
const builtin = @import("builtin");
const rl = @import("rl");
const opts = @import("bench_options");
const log = @import("log.zig");

const is_android = builtin.abi.isAndroid();
const root: []const u8 = if (is_android) "" else opts.content_dir ++ "/";

pub const Spr = enum(usize) { lancer, pinwheel, bastion, volt, brute, splitter, spitter, shielder, mite, bomber, log, block, lever };
const spr_files = [_][]const u8{
    "Sprites/lancer_idle@4x.png",   "Sprites/pinwheel_idle@4x.png", "Sprites/bastion_idle@4x.png", "Sprites/volt_idle@4x.png",
    "Sprites/brute_idle@4x.png",    "Sprites/splitter_idle@4x.png", "Sprites/spitter_idle@4x.png", "Sprites/shielder_idle@4x.png",
    "Sprites/mite_idle@4x.png",     "Sprites/bomber_idle@4x.png",   "Sprites/obj_log@4x.png",      "Sprites/obj_block@4x.png",
    "Sprites/obj_lever@4x.png",
};
const spr_dims = [_][2]c_int{
    .{ 140, 126 }, .{ 125, 140 }, .{ 123, 140 }, .{ 140, 116 }, .{ 200, 182 }, .{ 140, 117 }, .{ 120, 95 },
    .{ 149, 160 },   .{ 80, 75 },    .{ 102, 120 },  .{ 192, 68 },  .{ 192, 102 }, .{ 170, 192 },
};

pub const atlas_w = 2048;
pub const atlas_h = 7500; // colour half on top, white-silhouette copy of it in the bottom half (snkrx's atlas is 2423x7500)
pub const sil_dy = atlas_h / 2;

pub var atlas: rl.Texture2D = undefined;
pub var spr_rect: [spr_files.len]rl.Rectangle = undefined;

pub var arena: rl.Texture2D = undefined;
pub var panel: rl.Texture2D = undefined;
pub var ribbon: rl.Texture2D = undefined;
pub var item: rl.Texture2D = undefined;
pub var btn_green: rl.Texture2D = undefined;
pub var btn_blue: rl.Texture2D = undefined;
pub var btn_red: rl.Texture2D = undefined;
pub var icons: rl.Texture2D = undefined;
pub var striker: [4]rl.Texture2D = undefined;

/// Fonts rasterised at size x scale, so they are drawn 1:1.
pub var lilita20: rl.Font = undefined;
pub var lilita15: rl.Font = undefined;
pub var lilita10: rl.Font = undefined;
pub var fredoka10: rl.Font = undefined;

var path_buf: [512]u8 = undefined;

pub fn path(rel: []const u8) [*:0]const u8 {
    const s = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}{s}", .{ root, rel }) catch path_buf[0 .. path_buf.len - 1];
    path_buf[s.len] = 0;
    return @ptrCast(&path_buf);
}

pub fn loadImage(rel: []const u8, w: c_int, h: c_int) rl.Image {
    var img = rl.LoadImage(path(rel));
    if (img.data == null) {
        log.print("MISSING asset {s}: using {d}x{d} placeholder", .{ rel, w, h });
        img = rl.GenImageColor(w, h, .{ .r = 255, .g = 0, .b = 255, .a = 255 });
    }
    rl.ImageFormat(&img, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8);
    return img;
}

pub fn loadTex(rel: []const u8, w: c_int, h: c_int) rl.Texture2D {
    const img = loadImage(rel, w, h);
    defer rl.UnloadImage(img);
    const t = rl.LoadTextureFromImage(img);
    rl.SetTextureFilter(t, rl.TEXTURE_FILTER_BILINEAR);
    rl.SetTextureWrap(t, rl.TEXTURE_WRAP_CLAMP);
    return t;
}

fn loadFont(rel: []const u8, px: f32) rl.Font {
    var f = rl.LoadFontEx(path(rel), @intFromFloat(@round(px)), null, 0);
    if (f.texture.id == 0 or f.glyphCount == 0) {
        log.print("MISSING font {s}: using raylib default", .{rel});
        f = rl.GetFontDefault();
    }
    rl.SetTextureFilter(f.texture, rl.TEXTURE_FILTER_BILINEAR);
    return f;
}

fn buildAtlas() void {
    const gpa = std.heap.c_allocator;
    const px = gpa.alloc(u8, atlas_w * atlas_h * 4) catch @panic("atlas alloc");
    defer gpa.free(px);
    @memset(px, 0);
    var x: usize = 2;
    var y: usize = 2;
    var row_h: usize = 0;
    for (spr_files, 0..) |rel, i| {
        const img = loadImage(rel, spr_dims[i][0], spr_dims[i][1]);
        defer rl.UnloadImage(img);
        const w: usize = @intCast(img.width);
        const h: usize = @intCast(img.height);
        if (x + w + 2 > atlas_w) {
            x = 2;
            y += row_h + 2;
            row_h = 0;
        }
        const src: [*]const u8 = @ptrCast(img.data.?);
        for (0..h) |ry| {
            const dst_off = ((y + ry) * atlas_w + x) * 4;
            @memcpy(px[dst_off .. dst_off + w * 4], src[ry * w * 4 .. (ry + 1) * w * 4]);
            // silhouette copy: white, same alpha
            const sil_off = ((y + ry + sil_dy) * atlas_w + x) * 4;
            for (0..w) |rx| {
                px[sil_off + rx * 4 + 0] = 255;
                px[sil_off + rx * 4 + 1] = 255;
                px[sil_off + rx * 4 + 2] = 255;
                px[sil_off + rx * 4 + 3] = src[(ry * w + rx) * 4 + 3];
            }
        }
        spr_rect[i] = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .width = @floatFromInt(w), .height = @floatFromInt(h) };
        x += w + 2;
        row_h = @max(row_h, h);
    }
    const img = rl.Image{ .data = px.ptr, .width = atlas_w, .height = atlas_h, .mipmaps = 1, .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8 };
    atlas = rl.LoadTextureFromImage(img); // copies to the GPU
    rl.SetTextureFilter(atlas, rl.TEXTURE_FILTER_BILINEAR);
    rl.SetTextureWrap(atlas, rl.TEXTURE_WRAP_CLAMP);
    log.print("atlas {d}x{d} RGBA (no mips), {d} sprites packed in the colour half, silhouette copy at y+{d}", .{ atlas_w, atlas_h, spr_files.len, sil_dy });
}

pub fn load(scale: f32) void {
    buildAtlas();
    arena = loadTex("Sprites/arena_mossbank.jpg", 1080, 2340);
    panel = loadTex("Ui/panel.png", 256, 256);
    ribbon = loadTex("Ui/ribbon.png", 256, 68);
    item = loadTex("Ui/item.png", 176, 176);
    btn_green = loadTex("Ui/btn-green.png", 296, 144);
    btn_blue = loadTex("Ui/btn-blue.png", 296, 144);
    btn_red = loadTex("Ui/btn-red.png", 296, 144);
    icons = loadTex("Ui/icons.png", 1024, 1664);
    const names = [_][]const u8{ "Ui/art_striker-lancer.png", "Ui/art_striker-pinwheel.png", "Ui/art_striker-bastion.png", "Ui/art_striker-volt.png" };
    for (names, 0..) |n, i| striker[i] = loadTex(n, 136, 76);
    lilita20 = loadFont("Fonts/LilitaOne-Regular.ttf", 20 * scale);
    lilita15 = loadFont("Fonts/LilitaOne-Regular.ttf", 15 * scale);
    lilita10 = loadFont("Fonts/LilitaOne-Regular.ttf", 10 * scale);
    fredoka10 = loadFont("Fonts/Fredoka-SemiBold.ttf", 10 * scale);
}
