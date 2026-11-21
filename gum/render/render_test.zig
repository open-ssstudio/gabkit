//! Renderer tests: hand-built command lists rendered offscreen (hidden window) and checked pixel by pixel.
//! One test function, because the GL context is opened once per process.

const std = @import("std");
const rl = @import("rl");
const draw = @import("gk_gum").draw;
const r = @import("renderer.zig");
const diff = @import("diff.zig");
const scene = @import("scene.zig");

const W = 128;
const H = 96;
const bg: draw.Color = .{ .r = 0x1C, .g = 0x15, .b = 0x20, .a = 255 };
const white = scene.white;
const tex_dir = "artifacts/test-tex";
// resss02's removed Gum project (U4b): the glyph case runs only when a checkout from its history is here
const resss_ui = "../../idle-001/ui";

const red = [4]u8{ 255, 0, 0, 255 };
const blue = [4]u8{ 0, 0, 255, 255 };
const green = [4]u8{ 0, 255, 0, 255 };
const yellow = [4]u8{ 255, 255, 0, 255 };
const magenta = [4]u8{ 255, 0, 255, 255 };
const bg_px = [4]u8{ 0x1C, 0x15, 0x20, 255 };

fn writeTexture(comptime name: []const u8, w: u32, h: u32, ctx: anytype, comptime f: fn (@TypeOf(ctx), u32, u32) [4]u8) !void {
    var buf: [64 * 64 * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        buf[(y * w + x) * 4 ..][0..4].* = f(ctx, @intCast(x), @intCast(y));
    };
    try r.writePng(buf[0 .. w * h * 4], w, h, tex_dir ++ "/" ++ name);
}

fn halves(_: void, x: u32, _: u32) [4]u8 {
    return if (x < 2) red else blue;
}

/// 12x12: border 4. Corners green, edges yellow, centre magenta.
fn ninePx(_: void, x: u32, y: u32) [4]u8 {
    const cx = x < 4 or x >= 8;
    const cy = y < 4 or y >= 8;
    if (cx and cy) return green;
    if (cx or cy) return yellow;
    return magenta;
}

fn whitePx(_: void, _: u32, _: u32) [4]u8 {
    return .{ 255, 255, 255, 255 };
}

const Shot = struct {
    px: []u8,

    fn at(s: Shot, x: usize, y: usize) [4]u8 {
        return s.px[(y * W + x) * 4 ..][0..4].*;
    }
    fn expect(s: Shot, x: usize, y: usize, want: [4]u8) !void {
        const got = s.at(x, y);
        for (got, want) |g, w| {
            if (@abs(@as(i32, g) - @as(i32, w)) > 1) {
                std.debug.print("pixel ({d},{d}): got {any}, want {any}\n", .{ x, y, got, want });
                return error.PixelMismatch;
            }
        }
    }
};

fn render(rend: *r.Renderer, cmds: []const draw.Command, textures: []const []const u8) !Shot {
    var off = try r.Offscreen.init(W, H);
    defer off.deinit();
    off.begin(bg);
    try rend.execute(.{ .textures = textures, .commands = cmds }, W, H, .offscreen);
    off.end();
    return .{ .px = try off.readRgba(std.testing.allocator) };
}

fn q(tex: u32, src: draw.Rect, dst: draw.Rect, tint: draw.Color) draw.Command {
    return .{ .quad = .{ .texture = tex, .src = src, .dst = dst, .tint = tint } };
}

test "raylib renderer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = rl.MakeDirectory(tex_dir);
    r.Window.open();
    defer r.Window.close();
    try std.testing.expect(r.Window.isReady());

    try writeTexture("halves.png", 4, 4, {}, halves);
    try writeTexture("nine.png", 12, 12, {}, ninePx);
    try writeTexture("white.png", 4, 4, {}, whitePx);

    var rend = try r.Renderer.init(std.testing.allocator, tex_dir, .{});
    defer rend.deinit();

    // ── sprite: 4x4 (red | blue) stretched to 40x40 at (10,10); nearest keeps the edge exact ──
    {
        const s = try render(&rend, &.{q(0, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .x = 10, .y = 10, .w = 40, .h = 40 }, white)}, &.{"halves.png"});
        defer std.testing.allocator.free(s.px);
        try s.expect(5, 5, bg_px);
        try s.expect(11, 30, red);
        try s.expect(29, 30, red);
        try s.expect(30, 30, blue);
        try s.expect(48, 48, blue);
        try s.expect(50, 30, bg_px);
        // source sub-rect: right half only
        const s2 = try render(&rend, &.{q(0, .{ .x = 2, .y = 0, .w = 2, .h = 4 }, .{ .x = 10, .y = 10, .w = 40, .h = 40 }, white)}, &.{"halves.png"});
        defer std.testing.allocator.free(s2.px);
        try s2.expect(11, 30, blue);
        try s2.expect(48, 30, blue);
    }

    // ── tint: multiply + straight (non-premultiplied) alpha blend over the background ──
    {
        const half: draw.Color = .{ .r = 255, .g = 128, .b = 0, .a = 128 };
        const s = try render(&rend, &.{q(0, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .x = 10, .y = 10, .w = 20, .h = 20 }, half)}, &.{"white.png"});
        defer std.testing.allocator.free(s.px);
        const a: f32 = 128.0 / 255.0;
        const mix = struct {
            fn f(src: f32, dst: u8) u8 {
                return @intFromFloat(@round(src * a + @as(f32, @floatFromInt(dst)) * (1 - a)));
            }
        }.f;
        // Destination alpha follows XNA NonPremultiplied too (src.a*src.a + dst.a*(1-src.a)), which raylib's default matches.
        try s.expect(20, 20, .{ mix(255, bg.r), mix(128, bg.g), mix(0, bg.b), mix(a * 255, 255) });
    }

    // ── nine-slice, corners drawn at 8 (src border 4): stretched edges and centre ──
    {
        const n: draw.Command = .{ .nine_slice = .{
            .texture = 0,
            .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
            .border = 4,
            .dst_border = 8,
            .dst = .{ .x = 10, .y = 10, .w = 100, .h = 60 },
            .tint = white,
        } };
        const s = try render(&rend, &.{n}, &.{"nine.png"});
        defer std.testing.allocator.free(s.px);
        try s.expect(12, 12, green); // top-left corner
        try s.expect(17, 17, green); // still inside the 8px corner
        try s.expect(19, 12, yellow); // top edge starts right after the corner
        try s.expect(60, 12, yellow);
        try s.expect(12, 40, yellow); // left edge
        try s.expect(60, 40, magenta); // centre
        try s.expect(102, 62, green); // bottom-right corner
        try s.expect(108, 40, yellow); // right edge
        try s.expect(9, 40, bg_px);
        try s.expect(111, 40, bg_px);
    }

    // ── nine-slice smaller than two corners: corner shrinks with the destination (Gum rule) ──
    {
        const n: draw.Command = .{ .nine_slice = .{
            .texture = 0,
            .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
            .border = 4,
            .dst_border = 4,
            .dst = .{ .x = 10, .y = 10, .w = 6, .h = 6 },
            .tint = white,
        } };
        const s = try render(&rend, &.{n}, &.{"nine.png"});
        defer std.testing.allocator.free(s.px);
        try s.expect(11, 11, green);
        try s.expect(14, 14, green);
        try s.expect(16, 16, bg_px);
    }

    // ── scissor: single, nested (intersection), and restored after pop ──
    {
        const full: draw.Rect = .{ .x = 0, .y = 0, .w = W, .h = H };
        const src: draw.Rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 };
        const cmds = [_]draw.Command{
            .{ .scissor_push = .{ .x = 20, .y = 20, .w = 40, .h = 40 } },
            q(2, src, full, white), // white, clipped to (20..60)^2
            .{ .scissor_push = .{ .x = 40, .y = 40, .w = 100, .h = 100 } },
            q(0, src, .{ .x = 0, .y = 0, .w = 128, .h = 96 }, .{ .r = 255, .g = 0, .b = 0, .a = 255 }), // clipped to (40..60)^2
            .scissor_pop,
            .scissor_pop,
            q(0, src, .{ .x = 100, .y = 80, .w = 10, .h = 10 }, .{ .r = 0, .g = 255, .b = 0, .a = 255 }), // unclipped after pops
        };
        const s = try render(&rend, &cmds, &.{ "halves.png", "nine.png", "white.png" });
        defer std.testing.allocator.free(s.px);
        try s.expect(10, 10, bg_px);
        try s.expect(25, 25, .{ 255, 255, 255, 255 });
        try s.expect(59, 30, .{ 255, 255, 255, 255 });
        try s.expect(60, 30, bg_px);
        try s.expect(45, 45, .{ 255, 0, 0, 255 }); // red * (halves left = red)
        try s.expect(55, 55, .{ 255, 0, 0, 255 }); // inside the intersection (40..60)^2
        try s.expect(39, 45, .{ 255, 255, 255, 255 }); // outside the inner scissor: only the white quad
        try s.expect(45, 61, bg_px);
        try s.expect(70, 70, bg_px);
        try s.expect(101, 85, .{ 0, 0, 0, 255 }); // green * red texel = black
    }

    // ── tinted glyph quads from a real BMFont page ──
    if (rl.DirectoryExists(resss_ui ++ "/FontCache")) {
        var frend = try r.Renderer.init(std.testing.allocator, resss_ui, .{});
        defer frend.deinit();
        const font = try scene.BmFont.parse(arena, try scene.readFile(arena, resss_ui ++ "/" ++ scene.demo_font_fnt));
        const page = try std.fs.path.join(arena, &.{ "FontCache", font.page_file });
        var cmds: std.ArrayList(draw.Command) = .empty;
        try font.layout(arena, &cmds, 0, "HELLO", 8, 8, .{ .r = 255, .g = 0, .b = 0, .a = 255 });
        try std.testing.expect(cmds.items.len == 5);
        const s = try render(&frend, cmds.items, &.{page});
        defer std.testing.allocator.free(s.px);
        // Red tint over the dark background: every pixel is bg blended toward red, so g and b never exceed bg's,
        // r never drops below bg's, and glyph cores are pure red.
        var solid: usize = 0;
        var touched: usize = 0;
        for (0..H) |y| for (0..W) |x| {
            const p = s.at(x, y);
            try std.testing.expect(p[1] <= @as(u32, bg.g) + 1 and p[2] <= @as(u32, bg.b) + 1 and @as(u32, p[0]) + 1 >= bg.r);
            if (!std.mem.eql(u8, &p, &bg_px)) touched += 1;
            if (std.mem.eql(u8, &p, &red)) solid += 1;
        };
        try std.testing.expect(touched > 40);
        try std.testing.expect(solid > 15);
        // nothing drawn outside the text box
        try s.expect(100, 80, bg_px);
    }

    // ── bilinear option: the red|blue seam blends instead of snapping ──
    {
        var brend = try r.Renderer.init(std.testing.allocator, tex_dir, .{ .filter = .bilinear });
        defer brend.deinit();
        const s = try render(&brend, &.{q(0, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .x = 10, .y = 10, .w = 40, .h = 40 }, white)}, &.{"halves.png"});
        defer std.testing.allocator.free(s.px);
        const seam = s.at(29, 30);
        try std.testing.expect(seam[0] > 20 and seam[0] < 235 and seam[2] > 20 and seam[2] < 235);
    }

    // ── window path: the host's BeginDrawing framebuffer matches the offscreen result and leaves GL state alone ──
    {
        rl.SetWindowSize(W, H);
        rl.PollInputEvents();
        try std.testing.expect(rl.rlGetFramebufferWidth() >= W and rl.rlGetFramebufferHeight() >= H);
        const fb_w: usize = @intCast(rl.rlGetFramebufferWidth());
        const full: draw.Rect = .{ .x = 0, .y = 0, .w = W, .h = H };
        const src: draw.Rect = .{ .x = 0, .y = 0, .w = 4, .h = 4 };
        const nine: draw.Command = .{ .nine_slice = .{
            .texture = 1,
            .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
            .border = 4,
            .dst_border = 8,
            .dst = .{ .x = 2, .y = 70, .w = 60, .h = 24 },
            .tint = white,
        } };
        const cmds = [_]draw.Command{
            .{ .scissor_push = .{ .x = 20, .y = 20, .w = 40, .h = 40 } },
            q(2, src, full, white),
            .{ .scissor_push = .{ .x = 40, .y = 40, .w = 100, .h = 100 } },
            q(0, src, full, .{ .r = 255, .g = 0, .b = 0, .a = 255 }),
            .scissor_pop,
            .scissor_pop,
            q(0, src, .{ .x = 100, .y = 80, .w = 10, .h = 10 }, .{ .r = 0, .g = 255, .b = 0, .a = 255 }),
            nine,
        };
        const list: draw.CommandList = .{ .textures = &.{ "halves.png", "nine.png", "white.png" }, .commands = &cmds };
        const want = try render(&rend, &cmds, list.textures);
        defer std.testing.allocator.free(want.px);

        // Two host states: raylib's default (culling on, scissor off) and the opposite (culling off, scissor on).
        const hosts = [_]struct { cull: bool, scissor: bool }{ .{ .cull = true, .scissor = false }, .{ .cull = false, .scissor = true } };
        for (hosts) |h| {
            rl.BeginDrawing();
            rl.ClearBackground(r.tint(bg));
            if (h.cull) rl.rlEnableBackfaceCulling() else rl.rlDisableBackfaceCulling();
            if (h.scissor) {
                rl.rlEnableScissorTest();
                rl.rlScissor(0, 0, @intCast(fb_w), rl.rlGetFramebufferHeight());
            } else rl.rlDisableScissorTest();
            const before = r.HostState.save();
            try rend.execute(list, W, H, .window);
            const after = r.HostState.save();
            try std.testing.expectEqual(before, after);
            try std.testing.expectEqual(h.cull, after.cull);
            try std.testing.expectEqual(h.scissor, after.scissor);

            var img = rl.LoadImageFromScreen();
            defer rl.UnloadImage(img);
            rl.ImageFormat(&img, rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8);
            const px: [*]const u8 = @ptrCast(img.data.?);
            // crop the top-left W x H (the window may be larger) and compare with the offscreen render, alpha ignored
            const got = try std.testing.allocator.alloc(u8, W * H * 4);
            defer std.testing.allocator.free(got);
            for (0..H) |y| @memcpy(got[y * W * 4 ..][0 .. W * 4], px[y * fb_w * 4 ..][0 .. W * 4]);
            r.flattenToOpaque(got);
            const ref = try std.testing.allocator.dupe(u8, want.px);
            defer std.testing.allocator.free(ref);
            r.flattenToOpaque(ref);
            const res = diff.compareRgba(got, ref, .{}, null);
            if (!res.pass) std.debug.print("window path differs from offscreen: {d} px, max delta {d}\n", .{ res.differing, res.max_delta });
            try std.testing.expect(res.pass);
            rl.EndDrawing();
        }
    }

    // ── PNG round trip + diff: identical passes, a changed region fails and the diff image is written ──
    {
        const cmds = [_]draw.Command{q(0, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .x = 10, .y = 10, .w = 40, .h = 40 }, white)};
        var rend2 = try r.Renderer.init(std.testing.allocator, tex_dir, .{});
        defer rend2.deinit();
        try r.renderToPng(std.testing.allocator, &rend2, .{ .textures = &.{"halves.png"}, .commands = &cmds }, W, H, bg, tex_dir ++ "/a.png");
        try r.renderToPng(std.testing.allocator, &rend2, .{ .textures = &.{"halves.png"}, .commands = &cmds }, W, H, bg, tex_dir ++ "/b.png");
        const same = try diff.compareFiles(std.testing.allocator, tex_dir ++ "/a.png", tex_dir ++ "/b.png", tex_dir ++ "/d.png", .{});
        try std.testing.expect(same.pass and same.differing == 0);
        const cmds2 = [_]draw.Command{q(0, .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .{ .x = 10, .y = 10, .w = 40, .h = 40 }, .{ .r = 255, .g = 255, .b = 255, .a = 128 })};
        try r.renderToPng(std.testing.allocator, &rend2, .{ .textures = &.{"halves.png"}, .commands = &cmds2 }, W, H, bg, tex_dir ++ "/c.png");
        const bad = try diff.compareFiles(std.testing.allocator, tex_dir ++ "/a.png", tex_dir ++ "/c.png", tex_dir ++ "/d.png", .{ .tolerance = 4 });
        try std.testing.expect(!bad.pass);
        try std.testing.expectEqual(@as(u64, 40 * 40), bad.differing);
        const ok = try diff.compareFiles(std.testing.allocator, tex_dir ++ "/a.png", tex_dir ++ "/c.png", null, .{ .tolerance = 255 });
        try std.testing.expect(ok.pass);
        try std.testing.expectError(error.LoadFailed, diff.compareFiles(std.testing.allocator, tex_dir ++ "/nope.png", tex_dir ++ "/b.png", null, .{}));
    }
}
