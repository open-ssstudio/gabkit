//! Battle-result ("Victory") demo: an animated result screen built only from GabKit UI features that exist: soft masks
//! (U8), motions (U10) and UI particles (U11). One 1080 x 2160 portrait screen, `tools/result/Result.ui.zon`.
//!
//!   zig build result-demo -- --shot FILE.png --time T         one frame at T seconds
//!   zig build result-demo -- --video FILE.mp4 --seconds S     a fixed 60 fps timeline piped to ffmpeg
//!   zig build result-demo -- --check                          headless pixel asserts at key times
//!   zig build result-demo -- ... --art DIR                    real art: bg, hero, duo-a, duo-b, icon-0, icon-1 (.png), title.ttf
//!
//! The beats (T = 0 at start), all `gk_motion` items of one sequence bound to nodes, plus a few endless loops:
//!   0.00-0.20  the battle background is seen through a band between two S-shaped edges; it slides up and thins away
//!   0.20-0.45  the hero band opens: the lower edge sweeps down while its mask flexes (Y scale 0.6 -> 1), the hero slides in
//!   0.45-1.00  hold (breathing), 1.00-1.15 the lower edge drops to 95 percent, 1.10-1.35 title slam and MVP stamp
//!   1.30-2.00  star twinkles (UI particles) and a gold streak along the ribbon, 2.05-2.25 the band folds into the header
//!   2.25 on    two-tone title (one wave mask, two copies), duo, "Rewards", reward slots, "Tap to close"
//!   close      on a tap, or at 7.0 s when not interactive: the screen fades back to the battle background
//!
//! How the wave works: the two covers are inverted soft masks whose texture is solid on one side of an S edge; each carries
//! cream paper and its stripe ribbon, so what the covers do not hide is the band. Moving a cover only changes its paint pose
//! (a mask pose change does not re-emit anything but its own slot), and the lower cover's Y scale is the flex.
//!
//! The placeholder art is drawn by `tools/result/gen-art.py` and embedded; `--art DIR` replaces the six pictures and the
//! title font at run time (any size: the baked texture sizes are patched from the PNG headers).
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const uib = ui.uib;
const anim = @import("gk_anim");
const particles = @import("gk_particles");
const fxm = @import("gk_ui_fx");
const common = @import("demo-common.zig");

const mb = ui.motion_bind;
const Spec = mb.motion_module.motions.Spec;
const Ease = mb.motion_module.Ease;
const Rgba = mb.Rgba;

comptime {
    if (host.particles.alpha_premultiplied != @backingInt(anim.Alpha.premultiplied)) @compileError("host.particles.alpha_premultiplied drifted from anim.Alpha");
}

const canvas: [2]f32 = .{ 1080, 2160 };
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const usage = "usage: zig build result-demo -- [--shot FILE.png --time T] [--video FILE.mp4 --seconds S] [--check] [--art DIR]\n";
const clear: ui.draw.Color = .{ .r = 16, .g = 16, .b = 20, .a = 255 };

const blob = @embedFile("result.uib");
const fx_blob_file = @embedFile("result_blob");
const fx_blob: [fx_blob_file.len:0]u8 align(4) = fx_blob_file.*;
const fx_pages = [_][]const u8{@embedFile("result_page_0")};

/// The placeholder pictures, by the names the `.ui.zon` uses. The first six can be replaced by `--art`.
const Picture = struct { path: []const u8, bytes: []const u8 };
const pictures = [_]Picture{
    .{ .path = "bg.png", .bytes = @embedFile("result/bg.png") },
    .{ .path = "hero.png", .bytes = @embedFile("result/hero.png") },
    .{ .path = "duo-a.png", .bytes = @embedFile("result/duo-a.png") },
    .{ .path = "duo-b.png", .bytes = @embedFile("result/duo-b.png") },
    .{ .path = "icon-0.png", .bytes = @embedFile("result/icon-0.png") },
    .{ .path = "icon-1.png", .bytes = @embedFile("result/icon-1.png") },
    .{ .path = "white.png", .bytes = @embedFile("result/white.png") },
    .{ .path = "wave-lower.png", .bytes = @embedFile("result/wave-lower.png") },
    .{ .path = "wave-upper.png", .bytes = @embedFile("result/wave-upper.png") },
    .{ .path = "ribbon.png", .bytes = @embedFile("result/ribbon.png") },
    .{ .path = "ribbon-up.png", .bytes = @embedFile("result/ribbon-up.png") },
    .{ .path = "glint.png", .bytes = @embedFile("result/glint.png") },
    .{ .path = "watermark.png", .bytes = @embedFile("result/watermark.png") },
    .{ .path = "badge.png", .bytes = @embedFile("result/badge.png") },
    .{ .path = "slot.png", .bytes = @embedFile("result/slot.png") },
    .{ .path = "shadow.png", .bytes = @embedFile("result/shadow.png") },
    .{ .path = "dotline.png", .bytes = @embedFile("result/dotline.png") },
    .{ .path = "glyph.png", .bytes = @embedFile("result/glyph.png") },
};
const replaceable = 6;

const effect_sources = [_]struct { id: []const u8, source: [:0]const u8 }{
    .{ .id = "result_twinkle", .source = @embedFile("result/result_twinkle.zon") },
    .{ .id = "result_header", .source = @embedFile("result/result_header.zon") },
};

// The wave: y(x) = amp * cos(2 pi (x - phase) / period), lower on the left, higher on the right (gen-art.py).
const wave_amp: f32 = 100;
const wave_period: f32 = 1440;
const wave_phase: f32 = 180;
/// Rows of the edge inside the mask rectangles (gen-art.py), and the edges' y on the canvas when settled.
const lower_row: f32 = 2300;
const upper_row: f32 = 220;
const mask_h: f32 = 2520;
const header_edge: f32 = 281; // the settled lower edge, 13 percent of the height
const hero_feet: f32 = 1771; // the hero picture's lowest row on the canvas while it holds (placeholder and real art alike)
const badge_mid: f32 = 1790;
const upper_hold: f32 = 300; // where the upper edge sits while the hero holds

const close_at: f32 = 7.0;
const close_seconds: f32 = 0.25;

const Reward = struct { icon: []const u8, count: []const u8 };
/// The rewards shown; any count up to `max_slots` lays out centred.
const rewards = [_]Reward{ .{ .icon = "icon-0.png", .count = "520" }, .{ .icon = "icon-1.png", .count = "180" } };
const max_slots = 4;
const slot_w: f32 = 200;
const slot_gap: f32 = 40;
const slot_y: f32 = 1526;
const slot_first: f32 = 2.6;
const slot_stagger: f32 = 0.2;

const main_user: u64 = 1;
const transparent: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 0 };
const opaque_white: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

/// The art the demo draws with: the placeholders, or `--art` files over the first six, and the title font.
const Art = struct {
    a: std.mem.Allocator,
    bytes: [pictures.len][]const u8,
    owned: [pictures.len]bool = @splat(false),
    title_font: ?[]u8 = null,

    fn load(a: std.mem.Allocator, io: std.Io, dir: ?[]const u8) !Art {
        var art: Art = .{ .a = a, .bytes = undefined };
        for (&art.bytes, pictures) |*slot, p| slot.* = p.bytes;
        errdefer art.deinit();
        const root = dir orelse return art;
        for (pictures[0..replaceable], 0..) |p, i| {
            const path = try std.fs.path.join(a, &.{ root, p.path });
            defer a.free(path);
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch |failure| switch (failure) {
                error.FileNotFound => continue,
                else => return failure,
            };
            art.bytes[i] = bytes;
            art.owned[i] = true;
        }
        const font = try std.fs.path.join(a, &.{ root, "title.ttf" });
        defer a.free(font);
        art.title_font = std.Io.Dir.cwd().readFileAlloc(io, font, a, .limited(64 << 20)) catch |failure| switch (failure) {
            error.FileNotFound => null,
            else => return failure,
        };
        return art;
    }

    fn deinit(art: *Art) void {
        for (art.bytes, art.owned) |b, o| if (o) art.a.free(b);
        if (art.title_font) |f| art.a.free(f);
    }

    fn index(path: []const u8) ?usize {
        for (pictures, 0..) |p, i| if (std.mem.eql(u8, p.path, path)) return i;
        return null;
    }
};

/// Width and height from a PNG's IHDR.
fn pngSize(bytes: []const u8) ![2]u32 {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    return .{ std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big) };
}

/// The loaded effects and the sprite set they draw with (the shared `fx` set: its `star` clip is a 4-point star).
const Assets = struct {
    a: std.mem.Allocator,
    set: anim.SpriteSet,
    loaded: [effect_sources.len]*particles.Loaded,
    entries: [effect_sources.len]fxm.Entry,

    fn init(a: std.mem.Allocator) !Assets {
        var s: Assets = .{ .a = a, .set = try anim.SpriteSet.load(&fx_blob), .loaded = undefined, .entries = undefined };
        var done: usize = 0;
        errdefer for (s.loaded[0..done]) |l| l.deinit(a);
        for (effect_sources, 0..) |source, i| {
            var report: std.Io.Writer.Allocating = .init(a);
            defer report.deinit();
            s.loaded[i] = particles.load(a, source.id, source.source, &report.writer, .{ .sprites = s.set }) catch |err| {
                std.debug.print("{s}", .{report.written()});
                return err;
            };
            done += 1;
            s.entries[i] = .{ .id = source.id, .effect = &s.loaded[i].effect };
        }
        return s;
    }

    fn deinit(s: *Assets) void {
        for (s.loaded) |l| l.deinit(s.a);
    }
};

const Demo = struct {
    a: std.mem.Allocator,
    art: *Art,
    assets: *Assets,
    engine: *host.text.Engine,
    font_assets: []host.text.FontAsset,
    title_files: []const host.text.FontFile = &.{},
    project: ui.Project,
    screen: ui.Screen,
    bank: mb.Motions,
    fx: fxm.Fx,
    sheet: gpu.SpriteSheet,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    time: f32 = 0,
    closing: bool = false,
    /// Interactive runs close on a tap instead of at `close_at`.
    auto_close: bool = true,
    stage: u8 = 0,
    batches: []gpu.UiParticles,
    records: []gpu.ParticleInstance,
    diag: host.particles.Diag = .{},
    // Nodes the code drives directly.
    fade: ui.host.Id = 0,
    fx_title: ui.host.Id = 0,
    fx_edge: ui.host.Id = 0,
    fx_header: ui.host.Id = 0,

    fn create(a: std.mem.Allocator, io: std.Io, drawer: *gpu.Drawer, art: *Art, assets: *Assets) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = .{ .a = a, .art = art, .assets = assets, .engine = undefined, .font_assets = &.{}, .project = undefined, .screen = undefined, .bank = undefined, .fx = undefined, .sheet = undefined, .textures = &.{}, .batches = &.{}, .records = &.{} };

        // Text: the title style uses the art's font when there is one, the bundled one otherwise.
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        var title_fonts: []const host.text.FontFile = host.text.bundled_fonts;
        var font_assets: []host.text.FontAsset = &.{};
        if (art.title_font) |bytes| {
            font_assets = try a.alloc(host.text.FontAsset, host.text.bundled_assets.len + 1);
            @memcpy(font_assets[0..host.text.bundled_assets.len], host.text.bundled_assets);
            font_assets[host.text.bundled_assets.len] = .{ .path = "title.ttf", .bytes = bytes };
            const files = try a.alloc(host.text.FontFile, host.text.bundled_fonts.len + 1);
            files[0] = .{ .path = "title.ttf" };
            @memcpy(files[1..], host.text.bundled_fonts);
            title_fonts = files;
        }
        d.font_assets = font_assets;
        d.title_files = if (art.title_font != null) title_fonts else &.{};
        errdefer if (art.title_font != null) {
            a.free(font_assets);
            a.free(title_fonts);
        };
        const assets_slice: []const host.text.FontAsset = if (art.title_font != null) font_assets else host.text.bundled_assets;
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = assets_slice, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "title", .fonts = title_fonts, .size = 310, .mode = .sdf, .weight = if (art.title_font != null) 400 else 900 });
        _ = try d.engine.addStyle(.{ .name = "badge", .fonts = host.text.bundled_fonts, .size = 110, .mode = .sdf, .weight = 900 });
        _ = try d.engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 36, .mode = .sdf, .weight = 500 });
        _ = try d.engine.addStyle(.{ .name = "count", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf, .weight = 800 });

        // The baked project, with the texture sizes of the art actually in use.
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        const model_textures: []uib.Texture = @constCast(d.project.model.textures);
        d.textures = try a.alloc(?gpu.Texture, model_textures.len);
        @memset(d.textures, null);
        errdefer a.free(d.textures);
        errdefer for (d.textures) |t| if (t) |texture| drawer.releaseTexture(texture);
        for (model_textures, d.textures) |*t, *slot| {
            const i = Art.index(t.path) orelse return error.UnknownTexture;
            const size = try pngSize(art.bytes[i]);
            t.width = size[0];
            t.height = size[1];
            slot.* = try drawer.loadImage(art.bytes[i], .{});
        }
        d.screen = try d.project.create(a, "Result", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();

        d.fx = try fxm.Fx.init(a, .{ .effects = &assets.entries, .sprites = assets.set, .seed = 7 });
        errdefer d.fx.deinit();
        d.sheet = try drawer.loadSpriteSheet(assets.set, &fx_pages, .{});
        errdefer drawer.releaseSpriteSheet(d.sheet);
        d.batches = try a.alloc(gpu.UiParticles, 64);
        errdefer a.free(d.batches);
        d.records = try a.alloc(gpu.ParticleInstance, 2048);
        errdefer a.free(d.records);

        try d.screen.reserveMotionBinds(160);
        d.bank = try mb.Motions.init(a, .{ .capacity = 256, .event_capacity = 64 });
        errdefer d.bank.deinit(a);
        try d.layoutRewards();
        // Pre-warm: one collection with everything visible sizes the display list, so no beat appends past its capacity.
        try d.screen.reserveCommands(4096, 128);
        _ = try d.screen.collectPaint(true);
        try d.initialPoses();
        try d.fx.bind(&d.screen.runtime);
        d.fade = d.find("Fade");
        d.fx_title = d.find("Fade/FxTitle");
        d.fx_edge = d.find("Fade/FxEdge");
        d.fx_header = d.find("Fade/FxHeader");
        try d.script();
        // Write the motions' first values so frame 0 shows the start pose.
        _ = d.bank.step(0, 0);
        _ = d.screen.applyMotions();
        return d;
    }

    fn destroy(d: *Demo, drawer: *gpu.Drawer) void {
        const a = d.a;
        for (d.textures) |t| if (t) |texture| drawer.releaseTexture(texture);
        a.free(d.textures);
        a.free(d.records);
        a.free(d.batches);
        drawer.releaseSpriteSheet(d.sheet);
        d.fx.deinit();
        // The screen cancels the motions still bound to it, so the bank outlives it.
        d.screen.deinit();
        d.bank.deinit(a);
        d.project.deinit();
        d.engine.deinit();
        if (d.art.title_font != null) {
            a.free(d.font_assets);
            a.free(d.title_files);
        }
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) ui.host.Id {
        return d.screen.runtime.find(path).?;
    }

    fn node(d: *Demo, path: []const u8) ui.host.NodeHandle {
        return d.screen.node(d.find(path));
    }

    /// Reward slots: as many as `rewards`, centred; the rest are hidden.
    fn layoutRewards(d: *Demo) !void {
        const n: f32 = @floatFromInt(rewards.len);
        const left = canvas[0] / 2 - (n * slot_w + (n - 1) * slot_gap) / 2;
        var buf: [max_slots][24]u8 = undefined;
        var name: [32]u8 = undefined;
        for (0..max_slots) |i| {
            const slot = d.find(try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}", .{i}));
            if (i >= rewards.len) {
                try d.screen.node(slot).set(.visible, false);
                continue;
            }
            const fi: f32 = @floatFromInt(i);
            try d.screen.node(slot).set(.x, left + fi * (slot_w + slot_gap));
            try d.screen.node(slot).set(.y, slot_y);
            const count = d.screen.node(d.find(try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}/Count", .{i})));
            @memcpy(buf[i][0..rewards[i].count.len], rewards[i].count);
            try count.set(.text, .{ .literal = rewards[i].count });
            const icon = d.screen.node(d.find(try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}/Icon", .{i})));
            try icon.set(.tex, rewards[i].icon);
        }
    }

    /// Paint pivots of the covers and the start state of what fades in. Direct writes, so before any motion is bound.
    fn initialPoses(d: *Demo) !void {
        const invisible: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 0 };
        try d.node("Fade/CoverLower").setPaintTransform(.{ .py = lower_row / mask_h, .dy = 2560 - header_edge });
        try d.node("Fade/CoverUpper").setPaintTransform(.{ .py = upper_row / mask_h, .dy = -400 - upper_hold });
        // The hero squashes about its feet: a paint pivot at the picture's lowest row (feet 1771 of a 1928 px node at 330).
        try d.node("Fade/Band/Hero").setPaintTransform(.{ .py = (hero_feet - 330) / 1928, .tint = invisible });
        for ([_][]const u8{ "Fade/Band", "Fade/Band/Badge", "Fade/TitleHold", "Fade/TitleTone", "Fade/Duo", "Fade/RewardsHead", "Fade/Glyph", "Fade/TapPulse/TapClose" }) |path| {
            try d.node(path).setPaintTransform(.{ .tint = invisible });
        }
        var name: [32]u8 = undefined;
        for (0..rewards.len) |i| {
            try d.screen.node(d.find(try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}", .{i}))).setPaintTransform(.{ .tint = invisible });
        }
    }

    /// One tween item of the main sequence, bound to a node's target.
    fn tw(d: *Demo, seq: mb.Handle, path: []const u8, target: mb.Target, comptime T: type, from: T, to: T, at: f32, dur: f32, ease: Ease) !void {
        const h = try d.bank.insert(seq, at, Spec.tween(T, from, to, .{ .duration = dur, .ease = ease }));
        try d.screen.node(d.find(path)).bindMotion(&d.bank, h, target);
    }

    fn fadeIn(d: *Demo, seq: mb.Handle, path: []const u8, at: f32, dur: f32) !void {
        try d.tw(seq, path, .paint_tint, Rgba, .{ .r = 255, .g = 255, .b = 255, .a = 0 }, .{ .r = 255, .g = 255, .b = 255, .a = 255 }, at, dur, .linear);
    }

    /// The whole choreography.
    fn script(d: *Demo) !void {
        const seq = try d.bank.sequence(.{ .user = main_user });
        const V2 = [2]f32;
        const lower = "Fade/CoverLower";
        const upper = "Fade/CoverUpper";
        const hero = "Fade/Band/Hero";
        const badge = "Fade/Band/Badge";
        const drop = header_edge; // paint dy = edge y - header_edge for the lower cover
        // 1. Wipe out of the battle: both edges meet at about 40 percent, then vanish.
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, 2560 - drop }, .{ 0, 880 - drop }, 0.00, 0.20, .in_out_cubic);
        try d.tw(seq, upper, .paint_offset, V2, .{ 0, -400 - upper_hold }, .{ 0, 850 - upper_hold }, 0.00, 0.20, .in_out_cubic);
        try d.tw(seq, lower, .scale, V2, .{ 1, 1 }, .{ 1, 0.6 }, 0.10, 0.10, .in_out_sine);
        // 2. The hero band opens from the sliver: the lower edge sweeps down while the mask flexes, the upper one goes up.
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, 880 - drop }, .{ 0, 972 - drop }, 0.20, 0.25, .out_cubic);
        try d.tw(seq, lower, .scale, V2, .{ 1, 0.6 }, .{ 1, 1 }, 0.20, 0.25, .out_cubic);
        try d.tw(seq, upper, .paint_offset, V2, .{ 0, 850 - upper_hold }, .{ 0, 0 }, 0.20, 0.25, .out_cubic);
        try d.tw(seq, upper, .scale, V2, .{ 1, 1 }, .{ 1, 1.6 }, 0.20, 0.25, .out_cubic);
        try d.fadeIn(seq, "Fade/Band", 0.19, 0.02);
        try d.tw(seq, hero, .paint_tint, Rgba, transparent, opaque_white, 0.19, 0.02, .linear);
        try d.tw(seq, hero, .paint_offset, V2, .{ 80, -80 }, .{ 0, 0 }, 0.20, 0.25, .out_cubic);
        try d.tw(seq, hero, .scale_uniform, f32, 1.08, 1.0, 0.20, 0.25, .out_cubic);
        // 3. Hold: the hero breathes (about 1 percent) and turns a hair.
        const half: f32 = 0.2667;
        const rots = [_]f32{ 0, 0.6, 0, -0.6, 0, 0.6, 0 };
        for (0..6) |k| {
            const at = 0.45 + half * @as(f32, @floatFromInt(k));
            const up = k % 2 == 0;
            try d.tw(seq, hero, .scale_uniform, f32, if (up) 1.0 else 1.012, if (up) 1.012 else 1.0, at, half, .in_out_sine);
            try d.tw(seq, hero, .paint_rotation, f32, rots[k], rots[k + 1], at, half, .in_out_sine);
        }
        // 4. Second drop: the lower edge falls to 95 percent.
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, 972 - drop }, .{ 0, 2050 - drop }, 1.00, 0.15, .in_out_quad);
        // 5. Title slam and the MVP stamp.
        const title = "Fade/TitleHold";
        try d.tw(seq, title, .paint_tint, Rgba, transparent, opaque_white, 1.10, 0.10, .out_quad);
        try d.tw(seq, title, .scale_uniform, f32, 1.6, 1.0, 1.10, 0.20, .out_back);
        try d.tw(seq, title, .paint_rotation, f32, 14, 0, 1.10, 0.20, .out_back);
        try d.tw(seq, badge, .paint_tint, Rgba, transparent, opaque_white, 1.15, 0.05, .linear);
        try d.tw(seq, badge, .scale_uniform, f32, 1.4, 1.0, 1.15, 0.20, .out_back);
        // 6. The gold streak sweeps the ribbon once.
        try d.tw(seq, "Fade/CoverLower/Drift/Streak/Glint", .paint_offset, V2, .{ 0, 0 }, .{ 1920, 0 }, 1.30, 0.70, .in_out_sine);
        // 7. Collapse: the band's content folds up with the rising edge. The hero squashes about its feet and travels up
        // with the lower edge, the stamp rides the ribbon to the header line, shrinking; both fade in the last 40 percent.
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, 2050 - drop }, .{ 0, 0 }, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, upper, .paint_offset, V2, .{ 0, 0 }, .{ 0, -400 - upper_hold }, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, 0 }, .{ 0, header_edge - hero_feet }, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, hero, .scale, V2, .{ 1, 1 }, .{ 1, 0.6 }, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, hero, .paint_tint, Rgba, opaque_white, transparent, 2.17, 0.08, .linear);
        try d.tw(seq, badge, .paint_offset, V2, .{ 0, 0 }, .{ 0, header_edge - badge_mid }, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, badge, .scale_uniform, f32, 1.0, 0.6, 2.05, 0.20, .in_out_cubic);
        try d.tw(seq, badge, .paint_tint, Rgba, opaque_white, transparent, 2.17, 0.08, .linear);
        // 8. Settled: the title becomes two-tone, the duo walks in, "Rewards", slots, "Tap to close".
        try d.tw(seq, title, .paint_tint, Rgba, opaque_white, transparent, 2.20, 0.10, .linear);
        try d.fadeIn(seq, "Fade/TitleTone", 2.20, 0.10);
        try d.fadeIn(seq, "Fade/Duo", 2.30, 0.25);
        try d.fadeIn(seq, "Fade/RewardsHead", 2.50, 0.30);
        var name: [40]u8 = undefined;
        for (0..rewards.len) |i| {
            const at = slot_first + slot_stagger * @as(f32, @floatFromInt(i));
            const slot = try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}", .{i});
            try d.fadeIn(seq, slot, at, 0.02);
            try d.tw(seq, slot, .scale_uniform, f32, 0.7, 1.1, at, 0.108, .out_quad);
            try d.tw(seq, slot, .scale_uniform, f32, 1.1, 1.0, at + 0.108, 0.072, .in_out_sine);
            var flash: [48]u8 = undefined;
            try d.tw(seq, try std.fmt.bufPrint(&flash, "Fade/Slots/Slot{d}/Flash", .{i}), .{ .property = .alpha }, i32, 255, 0, at, 0.20, .linear);
        }
        try d.tw(seq, "Fade/TapPulse/TapClose", .paint_tint, Rgba, transparent, opaque_white, 4.00, 0.30, .linear);
        try d.tw(seq, "Fade/Glyph", .paint_tint, Rgba, transparent, opaque_white, 4.00, 0.20, .linear);
        try d.tw(seq, "Fade/Glyph", .scale_uniform, f32, 0.5, 1.0, 4.00, 0.30, .out_back);

        // Endless loops, started now: the header stripes drift 20 px/s inside the cover's window, the duo walks in place
        // (a 0.5 s bob, the two out of phase, with a slight tilt and a breathing shadow), "Tap to close" pulses.
        const bank = &d.bank;
        _ = try d.node("Fade/CoverLower/Drift").tween(bank, .paint_offset, V2{ -40, 0 }, V2{ 40, 0 }, .{ .duration = 4, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo });
        const walk: mb.motion_module.motions.Options = .{ .duration = 0.25, .delay = 2.30, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo };
        _ = try d.node("Fade/Duo/A").tween(bank, .paint_offset, V2{ 0, -6 }, V2{ 0, 6 }, walk);
        _ = try d.node("Fade/Duo/B").tween(bank, .paint_offset, V2{ 0, 6 }, V2{ 0, -6 }, walk);
        _ = try d.node("Fade/Duo/A").tween(bank, .paint_rotation, @as(f32, -1.8), @as(f32, 1.8), walk);
        _ = try d.node("Fade/Duo/B").tween(bank, .paint_rotation, @as(f32, 1.8), @as(f32, -1.8), walk);
        _ = try d.node("Fade/Duo/ShadowA").tween(bank, .scale, V2{ 0.92, 0.92 }, V2{ 1.04, 1.04 }, walk);
        _ = try d.node("Fade/Duo/ShadowB").tween(bank, .scale, V2{ 1.04, 1.04 }, V2{ 0.92, 0.92 }, walk);
        _ = try d.node("Fade/TapPulse").tween(bank, .paint_tint, opaque_white, Rgba{ .r = 255, .g = 255, .b = 255, .a = 102 }, .{ .duration = 0.6, .delay = 4.3, .ease = .in_out_sine, .loops = .infinite, .loop_type = .yoyo });
    }

    /// The whole screen fades out over `close_seconds`, back to the battle background.
    fn close(d: *Demo) !void {
        if (d.closing) return;
        d.closing = true;
        const white: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        _ = try d.screen.node(d.fade).tween(&d.bank, .paint_tint, white, Rgba{ .r = 255, .g = 255, .b = 255, .a = 0 }, .{ .duration = close_seconds, .ease = .in_out_quad });
    }

    /// One fixed step: scripted events, the motions, their writes, the particles.
    fn tick(d: *Demo) !void {
        // Twinkles around the title and the band's lower edge while the hero holds; the header's from the settle on.
        if (d.stage == 0 and d.time >= 1.30) {
            try d.fx.play(d.fx_title);
            try d.fx.play(d.fx_edge);
            d.stage = 1;
        }
        if (d.stage == 1 and d.time >= 2.05) {
            try d.fx.stop(d.fx_title, false);
            try d.fx.stop(d.fx_edge, false);
            d.stage = 2;
        }
        if (d.stage == 2 and d.time >= 2.25) {
            try d.fx.play(d.fx_header);
            d.stage = 3;
        }
        if (d.auto_close and d.time >= close_at) try d.close();
        _ = d.bank.step(dt, dt);
        _ = d.screen.applyMotions();
        while (d.bank.pollEvent()) |_| {}
        _ = try d.fx.step(&d.screen.runtime, d.screen.view, .{ .real = dt, .game = dt });
        d.time += dt;
    }

    fn advance(d: *Demo, to: f32) !void {
        while (d.time + dt / 2 < to) try d.tick();
    }

    fn collect(d: *Demo) !ui.Frame {
        const display = try d.screen.collectPaint(true);
        if (display.changed) d.revision +%= 1;
        return display;
    }

    fn frame(d: *Demo) !gpu.Frame {
        const display = try d.collect();
        const lists = host.particles.uiParticles(d.batches, d.records, d.fx.batches(), d.assets.set, d.sheet, &d.diag);
        d.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = d.textures,
            .canvas_scale = display.canvas_scale,
            .revision = d.revision,
            .patched = display.patched,
            .particles = lists,
        } };
        return .{ .layers = &d.layer, .text = .capture(d.engine.apiEngine()), .clear = clear };
    }
};

const Options = struct {
    shot: ?[:0]const u8 = null,
    time: f32 = 0,
    video: ?[:0]const u8 = null,
    seconds: f32 = 8,
    check: bool = false,
    art: ?[]const u8 = null,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--check")) {
                o.check = true;
                continue;
            }
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            if (std.mem.eql(u8, arg, "--shot")) {
                o.shot = args[i];
            } else if (std.mem.eql(u8, arg, "--video")) {
                o.video = args[i];
            } else if (std.mem.eql(u8, arg, "--art")) {
                o.art = args[i];
            } else if (std.mem.eql(u8, arg, "--time") or std.mem.eql(u8, arg, "--seconds")) {
                const v = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
                if (!(v >= 0 and v <= 600)) return error.InvalidArguments;
                if (arg[2] == 't') o.time = v else o.seconds = v;
            } else return error.InvalidArguments;
        }
        return o;
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("result-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const opts = Options.parse(args) catch {
        std.debug.print("{s}", .{usage});
        return if (args.len == 0) {} else error.InvalidArguments;
    };
    if (args.len == 0) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const a = init.gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, canvas[0], canvas[1]);
    defer target.deinit();
    var art = try Art.load(a, init.io, opts.art);
    defer art.deinit();
    var assets = try Assets.init(a);
    defer assets.deinit();
    // Everything the first frame needs is built here, never mid-frame: the mask pipelines, the textures, the glyphs.
    try drawer.prepareMasks();

    if (opts.check) return check(init.io, a, &drawer, &target, &art, &assets);
    const demo = try Demo.create(a, init.io, &drawer, &art, &assets);
    defer demo.destroy(&drawer);
    if (opts.shot) |path| {
        try common.ensureParent(init.io, path);
        try demo.advance(opts.time);
        _ = try drawer.render(target, try demo.frame());
        try drawer.wait();
        try target.writePng(a, path);
        std.debug.print("result-demo: t={d:.2}s wrote {s}\n", .{ demo.time, path });
    }
    if (opts.video) |path| try video(init, &drawer, &target, demo, path, opts.seconds);
}

fn video(init: std.process.Init, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, path: []const u8, seconds: f32) !void {
    const arena = init.arena.allocator();
    try common.ensureParent(init.io, path);
    const full = try common.fullPath(arena, path);
    var encoder = try common.spawnEncoder(init.io, arena, path, full, "1080x2160", "540:1080");
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(seconds * fps);
    for (0..frames) |_| {
        _ = try drawer.render(target.*, try demo.frame());
        try drawer.wait();
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
        try demo.tick();
    }
    try common.finishEncoder(init.io, &encoder);
    std.debug.print("result-demo: wrote {s} and {s}, {d} frames\n", .{ path, full, frames });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Rgb = [3]u8;
const cream: Rgb = .{ 0xF3, 0xEB, 0xDD };
const title_cream: Rgb = .{ 0xFF, 0xF6, 0xDF };
const title_outline: Rgb = .{ 0x9A, 0x45, 0x1B };
const title_orange: Rgb = .{ 0xE8, 0x89, 0x2B };
const backdrop: Rgb = .{ 0xC9, 0x6F, 0x3B };

fn near(p: Rgb, q: Rgb, tol: u8) bool {
    for (p, q) |x, y| if (@abs(@as(i16, x) - @as(i16, y)) > tol) return false;
    return true;
}

const Check = struct {
    passed: usize = 0,
    failed: usize = 0,
    pixels: []u8,
    reference: []u8,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("result-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn at(c: *const Check, x: f32, y: f32) Rgb {
        return pixel(c.pixels, x, y);
    }

    fn pixel(p: []const u8, x: f32, y: f32) Rgb {
        const w: usize = @intFromFloat(canvas[0]);
        const i = (@as(usize, @intFromFloat(y)) * w + @as(usize, @intFromFloat(x))) * 4;
        return .{ p[i], p[i + 1], p[i + 2] };
    }
};

/// The settled lower edge's y at canvas x.
fn edgeY(x: f32) f32 {
    return header_edge + wave_amp * @cos(2 * std.math.pi * (x - wave_phase) / wave_period);
}

fn render(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, pixels: []u8, png: ?[:0]const u8) !void {
    _ = try drawer.render(target.*, try demo.frame());
    try drawer.wait();
    try target.readRgba(pixels);
    if (png) |path| try target.writePng(a, path);
}

fn check(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, art: *Art, assets: *Assets) !void {
    try std.Io.Dir.cwd().createDirPath(io, "artifacts/result");
    var counter = std.testing.FailingAllocator.init(a, .{});
    const demo = try Demo.create(counter.allocator(), io, drawer, art, assets);
    defer demo.destroy(drawer);
    const size = @as(usize, target.width) * target.height * 4;
    var c: Check = .{ .pixels = try a.alloc(u8, size), .reference = try a.alloc(u8, size) };
    defer a.free(c.pixels);
    defer a.free(c.reference);
    const keep = try a.alloc(u8, size);
    defer a.free(keep);

    // t = 0: the battle background, nothing else; kept as the reference for "back to the background".
    try render(a, drawer, target, demo, c.reference, null);
    c.expect(near(Check.pixel(c.reference, 540, 1000), cream, 2) == false, "the start frame shows the battle background, not paper", .{});

    // Allocation per second of the timeline: ticks plus the paint collection, never the drawer.
    var per_second: [9]usize = @splat(0);
    const Walk = struct {
        fn to(d: *Demo, counter_: *std.testing.FailingAllocator, per: *[9]usize, t: f32) !void {
            while (d.time + dt / 2 < t) {
                const before = counter_.alloc_index + counter_.resize_index;
                try d.tick();
                _ = try d.collect();
                const second: usize = @min(8, @as(usize, @intFromFloat(d.time)));
                const grew = counter_.alloc_index + counter_.resize_index - before;
                per[second] += grew;
            }
        }
    };

    try Walk.to(demo, &counter, &per_second, 0.10);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-0.10.png");
    c.expect(near(c.at(540, 1000), Check.pixel(c.reference, 540, 1000), 3), "t=0.10: the battle background shows through the band", .{});
    c.expect(near(c.at(540, 100), cream, 3) and near(c.at(540, 2100), cream, 3), "t=0.10: paper above and below the band", .{});

    try Walk.to(demo, &counter, &per_second, 0.60);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-0.60.png");
    const head = c.at(540, 755);
    c.expect(!near(head, cream, 12) and !near(head, backdrop, 14), "t=0.60: the hero shows inside the band ({d},{d},{d})", .{ head[0], head[1], head[2] });
    c.expect(near(c.at(540, 1500), cream, 3) and near(c.at(60, 1700), cream, 3), "t=0.60: paper outside the band", .{});

    try Walk.to(demo, &counter, &per_second, 1.60);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-1.60.png");
    // The hero-phase title is cream with a brown outline (readable on the orange backdrop).
    var cream_px: usize = 0;
    var outline_px: usize = 0;
    for (130..440) |y| for (60..1020) |x| {
        const p = c.at(@floatFromInt(x), @floatFromInt(y));
        if (near(p, title_cream, 4)) cream_px += 1;
        if (near(p, title_outline, 12)) outline_px += 1;
    };
    c.expect(cream_px > 6000 and outline_px > 1500, "t=1.60: the title is on screen ({d} cream, {d} outline px)", .{ cream_px, outline_px });
    c.expect(demo.fx.liveCount(demo.fx_title) > 0, "t=1.60: the title twinkles are alive", .{});

    try Walk.to(demo, &counter, &per_second, 2.70);
    try render(a, drawer, target, demo, keep, null);

    try Walk.to(demo, &counter, &per_second, 3.20);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-3.20.png");
    // The split: along the title's columns, cream just above the wave line and orange just below it.
    var split: usize = 0;
    var wrong: usize = 0;
    var x: usize = 80;
    while (x < 1000) : (x += 1) {
        const fx: f32 = @floatFromInt(x);
        const e = edgeY(fx);
        const above = c.at(fx, e - 30);
        const below = c.at(fx, e + 80);
        if (near(above, title_cream, 6) and near(below, title_orange, 10)) split += 1;
        // Below the line there is no cream title and above it no orange title (sparkles are small).
        if (near(below, title_cream, 3)) wrong += 1;
    }
    c.expect(split > 15, "t=3.20: title letters are cream above the edge and orange below it ({d} columns)", .{split});
    c.expect(wrong == 0, "t=3.20: no cream title below the edge ({d})", .{wrong});
    // The reward icons: not the white flash, not the frame's fill.
    const frame_fill: Rgb = .{ 0xEE, 0xF1, 0xF7 };
    var icons_ok: usize = 0;
    for (0..rewards.len) |i| {
        const left = canvas[0] / 2 - (@as(f32, rewards.len) * slot_w + (rewards.len - 1) * slot_gap) / 2;
        const p = c.at(left + @as(f32, @floatFromInt(i)) * (slot_w + slot_gap) + 100, slot_y + 94);
        if (!near(p, .{ 255, 255, 255 }, 20) and !near(p, frame_fill, 20) and !near(p, cream, 20)) icons_ok += 1;
    }
    c.expect(icons_ok == rewards.len, "t=3.20: both reward icons are visible ({d} of {d})", .{ icons_ok, rewards.len });

    try Walk.to(demo, &counter, &per_second, 7.50);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-7.50.png");
    var same: usize = 0;
    const samples = [_][2]f32{ .{ 540, 1000 }, .{ 100, 100 }, .{ 900, 1800 }, .{ 540, 300 }, .{ 300, 2000 }, .{ 540, 1500 } };
    for (samples) |s| if (near(c.at(s[0], s[1]), Check.pixel(c.reference, s[0], s[1]), 4)) {
        same += 1;
    };
    c.expect(same == samples.len, "t=7.50: faded back to the battle background ({d} of {d} samples)", .{ same, samples.len });

    // Allocation: setup reserves and pre-warms everything, so no second of the timeline allocates.
    var total: usize = 0;
    for (per_second) |n| total += n;
    c.expect(total == 0, "ticks and paint collection allocate nothing over the timeline {any}", .{per_second});
    c.expect(demo.bank.events_dropped == 0, "{d} motion events dropped", .{demo.bank.events_dropped});
    c.expect(demo.diag.unknown_regions == 0 and demo.fx.stats.unknown_effects == 0, "particles found their sprites and effects", .{});

    // Determinism: a second demo steps to 2.70 with the same dts and renders the same pixels.
    const twin = try Demo.create(a, io, drawer, art, assets);
    defer twin.destroy(drawer);
    while (twin.time + dt / 2 < 2.70) {
        try twin.tick();
        _ = try twin.collect();
    }
    try render(a, drawer, target, twin, c.pixels, null);
    c.expect(std.mem.eql(u8, c.pixels, keep), "two runs render identical pixels at t=2.70", .{});

    if (c.failed != 0) {
        std.debug.print("result-demo: {d} checks passed, {d} FAILED\n", .{ c.passed, c.failed });
        return error.CheckFailed;
    }
    std.debug.print("result-demo check: {d} checks passed, 0 failed\n", .{c.passed});
}
