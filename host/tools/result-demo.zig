//! Battle-result ("Victory") demo: an animated result screen built only from GabKit UI features that exist: soft masks
//! (U8), motions (U10) and UI particles (U11). One 1080 x 2160 portrait screen, `tools/result/Result.ui.zon`.
//!
//!   zig build result-demo -- --shot FILE.png --time T         one frame at T seconds
//!   zig build result-demo -- --video FILE.mp4 --seconds S     a fixed 60 fps timeline piped to ffmpeg
//!   zig build result-demo -- --check                          headless pixel asserts at key times
//!   zig build result-demo -- ... --art DIR                    real art: bg, hero, duo-a, duo-b, icon-0, icon-1 (.png), title.ttf
//!
//! The beats (T = 0 at start), all `gk_motion` items of one sequence bound to nodes, plus a few endless loops:
//!   0.00-0.15  wipe: the battle background is seen through a band between two S-shaped edges that close to a sliver
//!   0.07-0.45  the hero band opens to about 58 percent (the content shows in the sliver 0.05 s before, no blank frame)
//!   0.35-1.00  frozen hold: slow push-in (1.0 -> 1.06) with an upward drift, a small bob, both edges travelling sideways
//!   1.00-1.18  the camera pulls back (hero 1.06 -> 1.0) while the lower edge drops to 95 percent (out_back)
//!   1.10-1.28  title slam: a soft left-to-right wipe plus scale 1.25 -> 1; landing punches the screen (+-8 px, `Rng`) and bursts
//!   1.34-1.54  MVP stamp (scale 1.8 -> 0.92 -> 1.0, rotation -12 -> -6), a ring and a burst
//!   1.30-2.00  star twinkles (UI particles) and a gold streak along the ribbon, 2.05-2.25 the band folds into the header
//!   2.25 on    two-tone title (two mask nodes, one title copy each), duo, "Rewards", reward slots, "Tap to close"
//!   7.00       the screen fades back to the battle background (there is no tap path in this offline demo)
//!
//! How the wave works: the two covers are inverted soft masks whose texture is solid on one side of an S edge; each carries
//! cream paper and its stripe ribbon, so what the covers do not hide is the band. Moving a cover only changes its paint pose
//! (a mask pose change does not re-emit anything but its own slot), and the lower cover's Y scale is the flex. The mask
//! textures are 60 px wider than the canvas on each side so a cover can slide sideways.
//!
//! The placeholder art is drawn by `tools/result/gen-art.py` and embedded; `--art DIR` replaces the six pictures and the
//! title font at run time. A replaced picture of any pixel size is registered as a runtime texture of its real size
//! (`Screen.registerTexture`) and its nodes are rebound to it, so the full image maps into the node rect; `--check` renders
//! resampled copies of the placeholders (other sizes and aspects) and compares them with the placeholder render.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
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
    .{ .path = "softwipe.png", .bytes = @embedFile("result/softwipe.png") },
    .{ .path = "ring.png", .bytes = @embedFile("result/ring.png") },
};
const replaceable = 6;

const effect_sources = [_]struct { id: []const u8, source: [:0]const u8 }{
    .{ .id = "result_twinkle", .source = @embedFile("result/result_twinkle.zon") },
    .{ .id = "result_header", .source = @embedFile("result/result_header.zon") },
    .{ .id = "result_burst", .source = @embedFile("result/result_burst.zon") },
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
/// The title slams at `title_at` and lands about 0.12 s later; the stamp follows 0.12 s after that.
const title_at: f32 = 1.10;
const stamp_at: f32 = title_at + 0.24;
/// While the band is a short window the hero sits this far up (eyes about a third down it); the drop tilts the camera back down.
const hold_lift: f32 = -100;
/// The battle background shows in the closing band until this moment; the hero band takes over in the sliver, 0.01 s before it opens.
const band_in: f32 = 0.14;
const hero_top: f32 = 230;
const hero_h: f32 = 1928;
const hero_feet: f32 = hero_top + 1441; // the hero picture's lowest row: the node is 1350 wide, the art 458 x 489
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

/// The runtime texture name of each picture replaced by `--art`.
const art_names = blk: {
    var names: [pictures.len][]const u8 = undefined;
    for (pictures, 0..) |p, i| names[i] = "art-" ++ p.path;
    break :blk names;
};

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
        {
            // A mistyped --art DIR is an error, not a silent fall back to the placeholders.
            var opened = std.Io.Dir.cwd().openDir(io, root, .{}) catch |failure| {
                std.debug.print("result-demo: --art {s}: cannot open the directory ({s})\n", .{ root, @errorName(failure) });
                return error.ArtDirMissing;
            };
            opened.close(io);
        }
        for (pictures[0..replaceable], 0..) |p, i| {
            const path = try std.fs.path.join(a, &.{ root, p.path });
            defer a.free(path);
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch |failure| switch (failure) {
                error.FileNotFound => continue,
                else => return failure,
            };
            art.bytes[i] = bytes;
            art.owned[i] = true;
            std.debug.print("result-demo: art {s}: replaced {s}\n", .{ root, p.path });
        }
        const font = try std.fs.path.join(a, &.{ root, "title.ttf" });
        defer a.free(font);
        art.title_font = std.Io.Dir.cwd().readFileAlloc(io, font, a, .limited(64 << 20)) catch |failure| switch (failure) {
            error.FileNotFound => null,
            else => return failure,
        };
        if (art.title_font != null) std.debug.print("result-demo: art {s}: replaced title.ttf\n", .{root});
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
    font_assets: []const host.text.FontAsset = &.{},
    title_files: []const host.text.FontFile = &.{},
    project: ui.Project,
    screen: ui.Screen,
    bank: mb.Motions,
    fx: fxm.Fx,
    sheet: gpu.SpriteSheet,
    textures: []?gpu.Texture,
    /// How many of `textures` are the baked ones (the rest alias them under their real size).
    model_textures: usize = 0,
    rebound: [pictures.len]bool = @splat(false),
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    time: f32 = 0,
    closing: bool = false,
    stage: u8 = 0,
    batches: []gpu.UiParticles,
    records: []gpu.ParticleInstance,
    diag: host.particles.Diag = .{},
    // Nodes the code drives directly.
    fade: ui.host.Id = 0,
    /// The screen punch's shake, read by `--check` to prove it moved the root.
    punch: mb.Handle = undefined,
    fx_title: ui.host.Id = 0,
    fx_edge: ui.host.Id = 0,
    fx_header: ui.host.Id = 0,
    fx_burst_title: ui.host.Id = 0,
    fx_burst_stamp: ui.host.Id = 0,
    burst_stage: u8 = 0,

    fn create(a: std.mem.Allocator, io: std.Io, drawer: *gpu.Drawer, art: *Art, assets: *Assets) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.* = .{ .a = a, .art = art, .assets = assets, .engine = undefined, .project = undefined, .screen = undefined, .bank = undefined, .fx = undefined, .sheet = undefined, .textures = &.{}, .batches = &.{}, .records = &.{} };

        // The motion bank first: the screen cancels its bound motions when it is freed, so on every path the bank is freed
        // after the screen (errdefers run in reverse order).
        d.bank = try mb.Motions.init(a, .{ .capacity = 256, .general_capacity = 256, .event_capacity = 64 });
        errdefer d.bank.deinit(a);

        // Text: the title style uses the art's font when there is one, the bundled one otherwise.
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        var title_fonts: []const host.text.FontFile = host.text.bundled_fonts;
        var font_assets: []const host.text.FontAsset = host.text.bundled_assets;
        if (art.title_font) |bytes| {
            const assets_own = try a.alloc(host.text.FontAsset, host.text.bundled_assets.len + 1);
            errdefer a.free(assets_own);
            @memcpy(assets_own[0..host.text.bundled_assets.len], host.text.bundled_assets);
            assets_own[host.text.bundled_assets.len] = .{ .path = "title.ttf", .bytes = bytes };
            const files_own = try a.alloc(host.text.FontFile, host.text.bundled_fonts.len + 1);
            errdefer a.free(files_own);
            files_own[0] = .{ .path = "title.ttf" };
            @memcpy(files_own[1..], host.text.bundled_fonts);
            d.font_assets = assets_own;
            d.title_files = files_own;
            font_assets = assets_own;
            title_fonts = files_own;
        }
        errdefer if (art.title_font != null) {
            a.free(d.font_assets);
            a.free(d.title_files);
        };
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = font_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "title", .fonts = title_fonts, .size = 270, .mode = .sdf, .weight = if (art.title_font != null) 400 else 900 });
        _ = try d.engine.addStyle(.{ .name = "badge", .fonts = host.text.bundled_fonts, .size = 110, .mode = .sdf, .weight = 900 });
        _ = try d.engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 36, .mode = .sdf, .weight = 500 });
        _ = try d.engine.addStyle(.{ .name = "count", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf, .weight = 800 });

        // The baked project. A baked texture knows the placeholder's pixel size, and a sprite samples that rectangle of the
        // texture it is given, so a replaced picture of another size would show a cropped corner. Each replaced picture is
        // therefore also registered as a runtime texture of its real size (`Screen.registerTexture`, sharing the same GPU
        // handle) and the nodes that draw it are rebound to that name: the full image maps into the node rect.
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Result", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        const model_textures = d.project.model.textures;
        var replaced: usize = 0;
        for (model_textures) |t| {
            if (art.owned[Art.index(t.path) orelse return error.UnknownTexture]) replaced += 1;
        }
        d.model_textures = model_textures.len;
        d.textures = try a.alloc(?gpu.Texture, model_textures.len + replaced);
        @memset(d.textures, null);
        errdefer a.free(d.textures);
        errdefer for (d.textures[0..d.model_textures]) |t| if (t) |texture| drawer.releaseTexture(texture);
        var next = model_textures.len;
        for (model_textures, 0..) |t, slot| {
            const i = Art.index(t.path).?;
            const texture = try drawer.loadImage(art.bytes[i], .{});
            d.textures[slot] = texture;
            if (!art.owned[i]) continue;
            const id = try d.screen.registerTexture(art_names[i], texture.width, texture.height, null);
            std.debug.assert(id == next);
            d.textures[next] = texture; // the same handle: only the baked slot is released
            next += 1;
            d.rebound[i] = true;
        }
        std.debug.assert(d.textures.len == d.screen.runtime.textureTableLen());
        for ([_]struct { path: []const u8, picture: []const u8 }{
            .{ .path = "Bg", .picture = "bg.png" },
            .{ .path = "Fade/Band/Hero", .picture = "hero.png" },
            .{ .path = "Fade/Duo/A", .picture = "duo-a.png" },
            .{ .path = "Fade/Duo/B", .picture = "duo-b.png" },
        }) |b| try d.node(b.path).set(.tex, d.textureName(b.picture));

        d.fx = try fxm.Fx.init(a, .{ .effects = &assets.entries, .sprites = assets.set, .seed = 7 });
        errdefer d.fx.deinit();
        d.sheet = try drawer.loadSpriteSheet(assets.set, &fx_pages, .{});
        errdefer drawer.releaseSpriteSheet(d.sheet);
        d.batches = try a.alloc(gpu.UiParticles, 64);
        errdefer a.free(d.batches);
        d.records = try a.alloc(gpu.ParticleInstance, 2048);
        errdefer a.free(d.records);

        try d.screen.reserveMotionBinds(160);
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
        d.fx_burst_title = d.find("Fade/FxBurstTitle");
        d.fx_burst_stamp = d.find("Fade/FxBurstStamp");
        try d.script();
        // Write the motions' first values so frame 0 shows the start pose.
        _ = d.bank.step(0, 0);
        _ = d.screen.applyMotions();
        return d;
    }

    fn destroy(d: *Demo, drawer: *gpu.Drawer) void {
        const a = d.a;
        for (d.textures[0..d.model_textures]) |t| if (t) |texture| drawer.releaseTexture(texture);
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

    /// The texture name a picture is drawn under: its runtime registration when it was replaced, else the baked name.
    fn textureName(d: *const Demo, picture: []const u8) []const u8 {
        const i = Art.index(picture).?;
        return if (d.rebound[i]) art_names[i] else picture;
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
            try count.set(.text, .{ .literal = rewards[i].count });
            const icon = d.screen.node(d.find(try std.fmt.bufPrint(&name, "Fade/Slots/Slot{d}/Icon", .{i})));
            try icon.set(.tex, d.textureName(rewards[i].icon));
        }
    }

    /// Paint pivots of the covers and the start state of what fades in. Direct writes, so before any motion is bound.
    fn initialPoses(d: *Demo) !void {
        const invisible: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 0 };
        try d.node("Fade/CoverLower").setPaintTransform(.{ .pivot = .{ 0.5, lower_row / mask_h }, .dy = 2560 - header_edge });
        try d.node("Fade/CoverUpper").setPaintTransform(.{ .pivot = .{ 0.5, upper_row / mask_h }, .dy = -400 - upper_hold });
        // The hero squashes about its feet: a paint pivot at the picture's lowest row (`hero_feet` of a `hero_h` px node at `hero_top`).
        try d.node("Fade/Band/Hero").setPaintTransform(.{ .pivot = .{ 0.5, (hero_feet - hero_top) / hero_h }, .tint = invisible });
        // The title is hidden by its wipe mask parked off the left edge (the counter group cancels it), the stamp and the ring by tint.
        try d.node("Fade/TitleReveal").setPaintTransform(.{ .dx = -1360 });
        try d.node("Fade/TitleReveal/TitleCounter").setPaintTransform(.{ .dx = 1360 });
        for ([_][]const u8{ "Fade/Band", "Fade/Band/Badge", "Fade/Band/Ring", "Fade/TitleTone", "Fade/Duo", "Fade/RewardsHead", "Fade/Glyph", "Fade/TapPulse/TapClose" }) |path| {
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
        // 1. Wipe out of the battle: both edges meet in a thin sliver at about 40 percent. The band's content already shows in
        // the sliver for the last 0.05 s (no blank frame), then the new band opens from it.
        const sliver_lo: f32 = 884;
        const sliver_hi: f32 = 844;
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, 2560 - drop }, .{ 0, sliver_lo - drop }, 0.00, 0.15, .in_out_quad);
        try d.tw(seq, upper, .paint_offset, V2, .{ 0, -400 - upper_hold }, .{ 0, sliver_hi - upper_hold }, 0.00, 0.15, .in_out_quad);
        try d.tw(seq, lower, .scale, V2, .{ 1, 1 }, .{ 1, 0.6 }, 0.05, 0.10, .in_out_sine);
        try d.fadeIn(seq, "Fade/Band", band_in, 0.002); // opaque at once: no ghost of the band over the battle
        // 2. The band opens to about 58 percent while the lower mask flexes (Y scale 0.6 -> 1); both edges keep sliding
        // sideways during the hold (the covers carry their ribbons, so the whole S travels about 30 px/s).
        const open_lo: f32 = 1253;
        try d.tw(seq, lower, .paint_offset, V2, .{ 0, sliver_lo - drop }, .{ 10, open_lo - drop }, 0.15, 0.30, .out_cubic);
        try d.tw(seq, lower, .scale, V2, .{ 1, 0.6 }, .{ 1, 1 }, 0.15, 0.30, .out_cubic);
        try d.tw(seq, upper, .paint_offset, V2, .{ 0, sliver_hi - upper_hold }, .{ -10, 0 }, 0.15, 0.30, .out_cubic);
        try d.tw(seq, upper, .scale, V2, .{ 1, 1 }, .{ 1, 1.6 }, 0.15, 0.30, .out_cubic);
        try d.tw(seq, lower, .paint_offset, V2, .{ 10, open_lo - drop }, .{ 25, open_lo - drop }, 0.45, 0.55, .linear);
        try d.tw(seq, upper, .paint_offset, V2, .{ -10, 0 }, .{ -25, 0 }, 0.45, 0.55, .linear);
        // The hero slides in, pushes in slowly (1.0 -> 1.06 with an upward drift) and bobs and sways a little.
        try d.tw(seq, hero, .paint_tint, Rgba, transparent, opaque_white, band_in, 0.002, .linear);
        try d.tw(seq, hero, .paint_offset, V2, .{ 80, -80 + hold_lift }, .{ 0, hold_lift }, band_in, 0.35 - band_in, .out_cubic);
        try d.tw(seq, hero, .scale_uniform, f32, 1.08, 1.0, band_in, 0.35 - band_in, .out_cubic);
        try d.tw(seq, hero, .scale_uniform, f32, 1.0, 1.06, 0.35, 0.65, .in_out_sine);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, hold_lift }, .{ 0, hold_lift - 12 }, 0.35, 0.25, .in_out_sine);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, hold_lift - 12 }, .{ 0, hold_lift - 3 }, 0.60, 0.25, .in_out_sine);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, hold_lift - 3 }, .{ 0, hold_lift - 14 }, 0.85, 0.15, .in_out_sine);
        try d.tw(seq, hero, .paint_rotation, f32, 0, 0.7, 0.35, 0.33, .in_out_sine);
        try d.tw(seq, hero, .paint_rotation, f32, 0.7, -0.5, 0.68, 0.32, .in_out_sine);
        // 3. The drop at 1.0 s: the camera pulls back (hero 1.06 -> 1.0) while the lower edge falls to 95 percent with a
        // small overshoot, and the covers' sideways travel settles back to the header's position.
        try d.tw(seq, lower, .paint_offset, V2, .{ 25, open_lo - drop }, .{ 0, 2050 - drop }, 1.00, 0.18, .out_back);
        try d.tw(seq, upper, .paint_offset, V2, .{ -25, 0 }, .{ 0, 0 }, 1.00, 0.18, .in_out_sine);
        try d.tw(seq, hero, .scale_uniform, f32, 1.06, 1.0, 1.00, 0.18, .out_cubic);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, hold_lift - 14 }, .{ 0, 0 }, 1.00, 0.18, .out_cubic);
        try d.tw(seq, hero, .paint_rotation, f32, -0.5, 0, 1.00, 0.18, .out_cubic);
        // Then the hero idles: breathing and a small bob until the collapse.
        try d.tw(seq, hero, .scale_uniform, f32, 1.0, 1.012, 1.18, 0.435, .in_out_sine);
        try d.tw(seq, hero, .scale_uniform, f32, 1.012, 1.0, 1.615, 0.435, .in_out_sine);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, 0 }, .{ 0, -6 }, 1.18, 0.435, .in_out_sine);
        try d.tw(seq, hero, .paint_offset, V2, .{ 0, -6 }, .{ 0, 0 }, 1.615, 0.435, .in_out_sine);
        // 4. Title slam, fully opaque from its first frame: a soft left-to-right wipe (the moving mask, with the counter
        // group cancelling its travel so the letters stand still), scale 1.25 -> 1 out_back; the whole screen punches on landing.
        const title = "Fade/TitleReveal/TitleCounter/TitleHold";
        try d.tw(seq, "Fade/TitleReveal", .paint_offset, V2, .{ -1360, 0 }, .{ 0, 0 }, title_at, 0.15, .out_cubic);
        try d.tw(seq, "Fade/TitleReveal/TitleCounter", .paint_offset, V2, .{ 1360, 0 }, .{ 0, 0 }, title_at, 0.15, .out_cubic);
        try d.tw(seq, title, .scale_uniform, f32, 1.25, 1.0, title_at, 0.18, .out_back);
        try d.tw(seq, title, .paint_rotation, f32, 12, 0, title_at, 0.18, .out_back);
        // 5. The MVP stamp, 0.12 s after the title lands: opaque at once, scale 1.8 -> 0.92 -> 1.0, rotation -12 -> -6 degrees,
        // a white ring behind it growing 0.6 -> 1.4 while it fades, and a star burst on the impact.
        try d.tw(seq, badge, .paint_tint, Rgba, transparent, opaque_white, stamp_at, 0.002, .linear);
        try d.tw(seq, badge, .scale_uniform, f32, 1.8, 0.92, stamp_at, 0.12, .out_quad);
        try d.tw(seq, badge, .scale_uniform, f32, 0.92, 1.0, stamp_at + 0.12, 0.08, .out_sine);
        try d.tw(seq, badge, .paint_rotation, f32, -12, -6, stamp_at, 0.20, .out_back);
        try d.tw(seq, "Fade/Band/Ring", .paint_tint, Rgba, opaque_white, transparent, stamp_at, 0.25, .linear);
        try d.tw(seq, "Fade/Band/Ring", .scale_uniform, f32, 0.6, 1.4, stamp_at, 0.25, .out_cubic);
        // The screen punch: a GabKit `Rng` shake (a motion shake draws its noise from `Rng` with this seed), +-8 px for 0.15 s.
        d.punch = try d.screen.node(d.fade).shake(&d.bank, .paint_offset, V2{ 8, 8 }, .{ .duration = 0.15, .delay = title_at + 0.12, .frequency = 40, .seed = 0x5EED });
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
        // Impact bursts: the title when it lands, the stamp when it hits.
        if (d.burst_stage == 0 and d.time >= title_at + 0.12) {
            _ = try d.fx.burst(d.fx_burst_title, 18);
            d.burst_stage = 1;
        }
        if (d.burst_stage == 1 and d.time >= stamp_at + 0.10) {
            _ = try d.fx.burst(d.fx_burst_stamp, 12);
            d.burst_stage = 2;
        }
        if (d.time >= close_at) try d.close();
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
    time_given: bool = false,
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
                if (arg[2] == 't') {
                    o.time = v;
                    o.time_given = true;
                } else o.seconds = v;
            } else return error.InvalidArguments;
        }
        // Combinations that would silently ignore an option are errors.
        if (o.check and o.art != null) return error.InvalidArguments; // the check asserts the placeholder art's pixels
        if (o.time_given and o.shot == null) return error.InvalidArguments;
        if (o.shot != null and o.video != null) return error.InvalidArguments;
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
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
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
const hero_fur: Rgb = .{ 233, 162, 75 };
const badge_disc: Rgb = .{ 0xC8, 0x55, 0x3D };
const clear_rgb: Rgb = .{ clear.r, clear.g, clear.b };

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

/// Cream title pixels in the title's rows.
fn titleCream(c: *const Check) usize {
    var n: usize = 0;
    for (130..440) |y| for (60..1020) |x| {
        if (near(c.at(@floatFromInt(x), @floatFromInt(y)), title_cream, 4)) n += 1;
    };
    return n;
}

/// The title's cream and outline colours in the canvas edge columns (the ribbon stripes share its orange, so that is not tested).
fn clippedTitle(c: *const Check) bool {
    for (130..440) |y| {
        const fy: f32 = @floatFromInt(y);
        for ([_]f32{ 0, 1079 }) |x| if (near(c.at(x, fy), title_cream, 4) or near(c.at(x, fy), title_outline, 8)) return true;
    }
    return false;
}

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

/// The placeholders resampled to other pixel sizes, as real art would be: the pictures drawn from them must match the
/// placeholders' own render. Guards the full-image mapping of replaced art (a baked texture size would crop it).
const variants = [_]struct { path: []const u8, w_num: u32, w_den: u32, h_num: u32, h_den: u32 }{
    .{ .path = "bg.png", .w_num = 3, .w_den = 2, .h_num = 1, .h_den = 1 }, // another aspect: stretched into the node rect
    .{ .path = "hero.png", .w_num = 2, .w_den = 1, .h_num = 2, .h_den = 1 },
    .{ .path = "duo-a.png", .w_num = 2, .w_den = 1, .h_num = 2, .h_den = 1 },
    .{ .path = "duo-b.png", .w_num = 2, .w_den = 1, .h_num = 2, .h_den = 1 },
    .{ .path = "icon-0.png", .w_num = 2, .w_den = 1, .h_num = 2, .h_den = 1 },
    .{ .path = "icon-1.png", .w_num = 3, .w_den = 2, .h_num = 2, .h_den = 1 },
};

fn writeVariants(io: std.Io, a: std.mem.Allocator, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    for (variants) |v| {
        const decoded = try host.image.decodeCpu(a, pictures[Art.index(v.path).?].bytes);
        defer decoded.deinit(a);
        const w = decoded.width * v.w_num / v.w_den;
        const h = decoded.height * v.h_num / v.h_den;
        const out = try a.alloc(u8, @as(usize, w) * h * 4);
        defer a.free(out);
        for (0..h) |y| for (0..w) |x| {
            const sx = x * decoded.width / w;
            const sy = y * decoded.height / h;
            @memcpy(out[(y * w + x) * 4 ..][0..4], decoded.rgba[(sy * decoded.width + sx) * 4 ..][0..4]);
        };
        const surface = sdl.SDL_CreateSurfaceFrom(@intCast(w), @intCast(h), sdl.SDL_PIXELFORMAT_RGBA32, out.ptr, @intCast(w * 4)) orelse return error.PngSurface;
        defer sdl.SDL_DestroySurface(surface);
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, v.path }, 0);
        defer a.free(path);
        if (!sdl.SDL_SavePNG(surface, path)) return error.PngEncode;
    }
}

/// Mean absolute RGB difference of two frames over a canvas rectangle (every third pixel).
fn meanDiff(p: []const u8, q: []const u8, x0: usize, x1: usize, y0: usize, y1: usize) f32 {
    var sum: u64 = 0;
    var n: u64 = 0;
    var y = y0;
    while (y < y1) : (y += 3) {
        var x = x0;
        while (x < x1) : (x += 3) {
            const i = (y * @as(usize, @intFromFloat(canvas[0])) + x) * 4;
            for (0..3) |k| sum += @abs(@as(i16, p[i + k]) - @as(i16, q[i + k]));
            n += 3;
        }
    }
    return @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(n));
}

fn artRegression(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, assets: *Assets, c: *Check) !void {
    const dir = "artifacts/result/check-art";
    try writeVariants(io, a, dir);
    var variant_art = try Art.load(a, io, dir);
    defer variant_art.deinit();
    var plain_art = try Art.load(a, io, null);
    defer plain_art.deinit();
    const plain = try Demo.create(a, io, drawer, &plain_art, assets);
    defer plain.destroy(drawer);
    const other = try Demo.create(a, io, drawer, &variant_art, assets);
    defer other.destroy(drawer);
    const size = @as(usize, target.width) * target.height * 4;
    const left = try a.alloc(u8, size);
    defer a.free(left);
    const right = try a.alloc(u8, size);
    defer a.free(right);
    const Spot = struct { t: f32, name: []const u8, x0: usize, x1: usize, y0: usize, y1: usize };
    const spots = [_]Spot{
        .{ .t = 0.0, .name = "battle background (another aspect)", .x0 = 0, .x1 = 1080, .y0 = 0, .y1 = 2160 },
        .{ .t = 0.8, .name = "hero (2x)", .x0 = 0, .x1 = 1080, .y0 = 300, .y1 = 1200 },
        .{ .t = 3.2, .name = "duo (2x)", .x0 = 200, .x1 = 880, .y0 = 780, .y1 = 1300 },
        .{ .t = 3.2, .name = "reward icons (2x, another aspect)", .x0 = 240, .x1 = 840, .y0 = 1540, .y1 = 1700 },
    };
    for (spots) |spot| {
        try plain.advance(spot.t);
        try other.advance(spot.t);
        try render(a, drawer, target, plain, left, null);
        try render(a, drawer, target, other, right, null);
        const diff = meanDiff(left, right, spot.x0, spot.x1, spot.y0, spot.y1);
        c.expect(diff < 2.5, "replaced art at another pixel size draws like the placeholder: {s} at t={d:.1} (mean diff {d:.2})", .{ spot.name, spot.t, diff });
    }
}

fn check(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, art: *Art, assets: *Assets) !void {
    try std.Io.Dir.cwd().createDirPath(io, "artifacts/result");
    var counter = std.testing.FailingAllocator.init(a, .{});
    const demo = try Demo.create(counter.allocator(), io, drawer, art, assets);
    defer demo.destroy(drawer);
    const size = @as(usize, target.width) * target.height * 4;
    var c: Check = .{ .pixels = try a.alloc(u8, size), .reference = undefined };
    defer a.free(c.pixels);
    c.reference = try a.alloc(u8, size);
    defer a.free(c.reference);
    const keep = try a.alloc(u8, size);
    defer a.free(keep);

    // t = 0: the battle background, nothing else; kept as the reference for "back to the background".
    try render(a, drawer, target, demo, c.reference, null);
    const start = Check.pixel(c.reference, 540, 1000);
    c.expect(!near(start, cream, 2) and !near(start, clear_rgb, 10), "the start frame shows the battle background, not paper or the clear colour ({d},{d},{d})", .{ start[0], start[1], start[2] });
    // No GPU object is created while the timeline plays: the texture counter holds from the first frame to the end.
    const textures_first = gpu.gpu_counters.textures_created;
    const violations_first = gpu.gpu_counters.violations;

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
    // The closing band still shows the battle background (the hero band takes over only at `band_in`).
    var bg_same: usize = 0;
    var bg_rows: usize = 0;
    for ([_]f32{ 700, 800, 900, 1000, 1100 }) |y| for ([_]f32{ 300, 540, 780 }) |x| {
        bg_rows += 1;
        if (near(c.at(x, y), Check.pixel(c.reference, x, y), 3)) bg_same += 1;
    };
    c.expect(bg_same >= bg_rows - 2, "t=0.10: the battle background shows inside the closing band ({d} of {d} samples)", .{ bg_same, bg_rows });
    c.expect(near(c.at(540, 100), cream, 3) and near(c.at(540, 2100), cream, 3), "t=0.10: paper above and below the band", .{});

    try Walk.to(demo, &counter, &per_second, 0.60);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-0.60.png");
    const head = c.at(540, 600);
    c.expect(near(head, hero_fur, 12), "t=0.60: the hero's fur shows inside the band ({d},{d},{d})", .{ head[0], head[1], head[2] });
    c.expect(near(c.at(540, 1500), cream, 3) and near(c.at(60, 1700), cream, 3), "t=0.60: paper outside the band", .{});

    // The title is hidden by its wipe until it slams in, then fully revealed.
    try Walk.to(demo, &counter, &per_second, 1.05);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-1.05.png");
    c.expect(titleCream(&c) < 30, "t=1.05: the title has not appeared yet", .{});
    // The screen punch: the shake moves the whole root while it runs (1.22-1.37 s), by at most its 8 px strength.
    var punch_max: f32 = 0;
    while (demo.time + dt / 2 < 1.30) {
        try Walk.to(demo, &counter, &per_second, demo.time + dt);
        if (demo.bank.get([2]f32, demo.punch)) |o| punch_max = @max(punch_max, @max(@abs(o[0]), @abs(o[1])));
    }
    c.expect(punch_max > 2 and punch_max <= 8.5, "t=1.22-1.30: the punch shakes the screen ({d:.2} px)", .{punch_max});
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-1.30.png");
    // The enlarged backdrop covers the shake: no edge pixel shows the battle background behind the root.
    var exposed: usize = 0;
    for (0..2160) |y| for ([_]f32{ 0, 4, 1075, 1079 }) |x| {
        if (near(c.at(x, @floatFromInt(y)), Check.pixel(c.reference, x, @floatFromInt(y)), 3)) exposed += 1;
    };
    for (0..1080) |x| for ([_]f32{ 0, 4, 2155, 2159 }) |y| {
        if (near(c.at(@floatFromInt(x), y), Check.pixel(c.reference, @floatFromInt(x), y), 3)) exposed += 1;
    };
    c.expect(exposed < 40, "t=1.30: the punch does not expose the battle background at the edges ({d} px)", .{exposed});

    try Walk.to(demo, &counter, &per_second, 1.60);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-1.60.png");
    // The hero-phase title is cream with a brown outline (readable on the orange backdrop).
    var outline_px: usize = 0;
    for (130..440) |y| for (60..1020) |x| {
        if (near(c.at(@floatFromInt(x), @floatFromInt(y)), title_outline, 12)) outline_px += 1;
    };
    const cream_px = titleCream(&c);
    c.expect(cream_px > 80000 and outline_px > 1500, "t=1.60: the title is fully revealed ({d} cream, {d} outline px)", .{ cream_px, outline_px });
    // The stamp is opaque on its disc; the title stays inside the canvas (the tilt must not clip the "V" or the "y").
    const disc = c.at(220, 1730);
    c.expect(near(disc, badge_disc, 12), "t=1.60: the MVP stamp shows ({d},{d},{d})", .{ disc[0], disc[1], disc[2] });
    c.expect(!clippedTitle(&c), "t=1.60: the title does not touch the canvas edges", .{});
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
    c.expect(near(c.at(220, 1850), cream, 3), "t=3.20: the stamp's place is back to paper", .{});
    var duo_px: usize = 0;
    for (800..1300) |y| for (200..880) |px| {
        if (!near(c.at(@floatFromInt(px), @floatFromInt(y)), cream, 20)) duo_px += 1;
    };
    c.expect(duo_px > 12000, "t=3.20: the duo stands in the middle ({d} px)", .{duo_px});
    c.expect(!clippedTitle(&c), "t=3.20: the settled title does not touch the canvas edges", .{});

    try Walk.to(demo, &counter, &per_second, 4.50);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-4.50.png");
    var tap_px: usize = 0;
    for (1985..2035) |y| for (300..780) |px| {
        if (!near(c.at(@floatFromInt(px), @floatFromInt(y)), cream, 30)) tap_px += 1;
    };
    var glyph_px: usize = 0;
    for (1870..1966) |y| for (492..588) |px| {
        if (!near(c.at(@floatFromInt(px), @floatFromInt(y)), cream, 30)) glyph_px += 1;
    };
    c.expect(tap_px > 60 and glyph_px > 300, "t=4.50: 'Tap to close' and the glyph are shown ({d}, {d} px)", .{ tap_px, glyph_px });

    try Walk.to(demo, &counter, &per_second, 7.50);
    try render(a, drawer, target, demo, c.pixels, "artifacts/result/check-7.50.png");
    var same: usize = 0;
    const samples = [_][2]f32{ .{ 540, 1000 }, .{ 100, 100 }, .{ 900, 1800 }, .{ 540, 300 }, .{ 300, 2000 }, .{ 540, 1500 } };
    for (samples) |s| if (near(c.at(s[0], s[1]), Check.pixel(c.reference, s[0], s[1]), 4)) {
        same += 1;
    };
    c.expect(same == samples.len, "t=7.50: faded back to the battle background ({d} of {d} samples)", .{ same, samples.len });

    c.expect(gpu.gpu_counters.textures_created == textures_first and gpu.gpu_counters.violations == violations_first and gpu.gpu_counters.violations == 0, "no GPU object was created while the timeline played (textures {d} -> {d}, violations {d})", .{ textures_first, gpu.gpu_counters.textures_created, gpu.gpu_counters.violations });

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

    try artRegression(io, a, drawer, target, assets, &c);

    if (c.failed != 0) {
        std.debug.print("result-demo: {d} checks passed, {d} FAILED\n", .{ c.passed, c.failed });
        return error.CheckFailed;
    }
    std.debug.print("result-demo check: {d} checks passed, 0 failed\n", .{c.passed});
}
