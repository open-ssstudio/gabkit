//! The 2D camera and world view (GKIT-115.6, docs/host.md "2D camera and world view"). It is presentation only: it maps the
//! canvas your game draws in, or a world seen through a camera, to window pixels. Nothing here is read by the simulation.
//! A tap goes the other way: map it with `View2d.toWorld` and give the result to the simulation as a command.
//!
//! `View2d` is a small value, made again every frame. `Camera2d` is the state you keep: pan, zoom, shake and punch.
//! There is no smooth follow: set the position you want with `move` or `lookAt`.
//!
//!     const screen: View2d = .fit(hc.metrics.pixels, .{ 480, 800 }, .{});
//!     cam.move(.{ -drag[0], -drag[1] });
//!     cam.shake(6, 0.2);
//!     cam.step(f.dt);
//!     const v = cam.view(screen);
//!     try f.world(v.sprite(hero));
//!     const bars = screen.bars();
//!     for (bars.slice()) |r| try f.solid(r.x, r.y, r.w, r.h, black);
//!
//! Give every `v.*` call canvas units only. Scale the result yourself and the picture drifts.
const std = @import("std");
const host = @import("../../root.zig");
const batch = @import("batch.zig");
const Shake = @import("gk_ui_policy").shake.Shake;
const spring = @import("gk_ui_policy").spring;
const Rng = @import("gk_rng").Rng;

/// The rectangle type of a view.
pub const Rect = host.ui.draw.Rect;
/// The sprite type that `View2d.sprite` maps.
pub const Sprite = batch.Sprite;
/// The draw command that `View2d.sprite` returns.
pub const World = batch.World;

/// How a canvas fills the window.
pub const Mode = enum {
    /// The whole canvas is visible. The window may show bars on the sides or at the top and bottom.
    fit,
    /// The window is full. The canvas may be cropped on one axis.
    cover,
};

/// Where the canvas sits in the window.
pub const Options = struct {
    /// Where the canvas sits in the free space, 0 to 1 on each axis. `.{ 0.5, 0.5 }` centres it. `.{ 0.5, 0 }` pins it to the top.
    anchor: [2]f32 = .{ 0.5, 0.5 },
    /// Pixels kept free on the left, top, right and bottom (a safe area, a dock). The canvas is fitted inside what is left.
    insets: [4]f32 = .{ 0, 0, 0, 0 },
};

/// Up to four rectangles around the canvas, in window pixels. Draw them in the colour you want for the bars.
pub const Bars = struct {
    items: [4]Rect = undefined,
    len: usize = 0,

    /// The bars that are in use.
    pub fn slice(b: *const Bars) []const Rect {
        return b.items[0..b.len];
    }
};

/// A map from world units to window pixels: `pixel = origin + world * scale`.
pub const View2d = struct {
    /// Pixels per world unit.
    scale: f32,
    /// The window pixel of the world point (0, 0).
    origin: [2]f32,
    /// The part of the window that shows the world, in pixels. Taps outside it are not on the canvas.
    area: Rect,
    /// The whole drawable, in pixels. `bars` is everything of it that is not `area`.
    pixels: [2]f32,

    /// Fits `canvas` (world units) in the window with all of it visible. `pixels` is the drawable size. The origin is a whole
    /// pixel, so `area` and `bars` meet on pixel edges.
    pub fn fit(pixels: [2]f32, canvas: [2]f32, options: Options) View2d {
        return make(.fit, pixels, canvas, options);
    }

    /// Fills the window with `canvas`, cropping what does not fit. `area` is the window (less the insets).
    pub fn cover(pixels: [2]f32, canvas: [2]f32, options: Options) View2d {
        return make(.cover, pixels, canvas, options);
    }

    /// `fit` or `cover` by `mode`.
    pub fn make(mode: Mode, pixels: [2]f32, canvas: [2]f32, options: Options) View2d {
        std.debug.assert(canvas[0] > 0 and canvas[1] > 0);
        const left = @max(options.insets[0], 0);
        const top = @max(options.insets[1], 0);
        const free: [2]f32 = .{ @max(pixels[0] - left - @max(options.insets[2], 0), 0), @max(pixels[1] - top - @max(options.insets[3], 0), 0) };
        const sx = free[0] / canvas[0];
        const sy = free[1] / canvas[1];
        const raw = switch (mode) {
            .fit => @min(sx, sy),
            .cover => @max(sx, sy),
        };
        // A window of zero size (minimised) keeps a usable map.
        const scale = if (raw > 0) raw else 1;
        const used: [2]f32 = .{ canvas[0] * scale, canvas[1] * scale };
        // Whole pixels, so the bars and the area meet on pixel edges. The scale stays exact.
        const origin: [2]f32 = .{
            @round(left + (free[0] - used[0]) * std.math.clamp(options.anchor[0], 0, 1)),
            @round(top + (free[1] - used[1]) * std.math.clamp(options.anchor[1], 0, 1)),
        };
        return .{
            .scale = scale,
            .origin = origin,
            .area = switch (mode) {
                .fit => .{ .x = origin[0], .y = origin[1], .w = @round(used[0]), .h = @round(used[1]) },
                .cover => .{ .x = left, .y = top, .w = free[0], .h = free[1] },
            },
            .pixels = pixels,
        };
    }

    /// The world point under a window pixel.
    pub fn toWorld(v: View2d, p: [2]f32) [2]f32 {
        return .{ (p[0] - v.origin[0]) / v.scale, (p[1] - v.origin[1]) / v.scale };
    }

    /// The window pixel of a world point.
    pub fn toScreen(v: View2d, p: [2]f32) [2]f32 {
        return .{ v.origin[0] + p[0] * v.scale, v.origin[1] + p[1] * v.scale };
    }

    /// Whether a window pixel is on the canvas. It is false on the bars.
    pub fn inside(v: View2d, p: [2]f32) bool {
        return p[0] >= v.area.x and p[0] < v.area.x + v.area.w and p[1] >= v.area.y and p[1] < v.area.y + v.area.h;
    }

    /// A world rectangle in window pixels.
    pub fn rect(v: View2d, r: Rect) Rect {
        return .{ .x = v.origin[0] + r.x * v.scale, .y = v.origin[1] + r.y * v.scale, .w = r.w * v.scale, .h = r.h * v.scale };
    }

    /// A sprite whose `dst` is in world units, ready for `Frame.world`. Its other fields are kept. For pixel art set the
    /// sprite's `snap` or use `Filter.sharp`.
    pub fn sprite(v: View2d, s: Sprite) World {
        var out = s;
        out.dst = v.rect(s.dst);
        return .{ .sprite = out };
    }

    /// The window outside `area`: letterbox bars and the insets. Cover mode with no insets has none.
    pub fn bars(v: View2d) Bars {
        var out: Bars = .{};
        const a = v.area;
        const right = a.x + a.w;
        const bottom = a.y + a.h;
        const candidates = [4]Rect{
            .{ .x = 0, .y = 0, .w = v.pixels[0], .h = a.y },
            .{ .x = 0, .y = bottom, .w = v.pixels[0], .h = v.pixels[1] - bottom },
            .{ .x = 0, .y = a.y, .w = a.x, .h = a.h },
            .{ .x = right, .y = a.y, .w = v.pixels[0] - right, .h = a.h },
        };
        for (candidates) |r| {
            if (r.w > min_bar and r.h > min_bar) {
                out.items[out.len] = r;
                out.len += 1;
            }
        }
        return out;
    }
};

/// A bar thinner than this is rounding noise, not a bar.
const min_bar: f32 = 0.01;
/// Noise rate of a shake, in Hz: a new direction every other frame at 60 fps.
const shake_hz: f32 = 30;
/// The punch spring, as snkrx tuned it.
const punch_tuning: spring.Params = .{ .stiffness = 300, .damping = 18 };
/// The most a punch can add up to, either way.
const max_punch: f32 = 10;
/// A punch never shrinks the view below this fraction of its zoom.
const min_punch_zoom: f32 = 0.05;

/// The state of a 2D camera. The world is in canvas units: at `zoom` 1 with `center` at the middle of the canvas the view is
/// the identity. A game or its plugin owns one, steps it once per frame and asks it for a `View2d`.
pub const Camera2d = struct {
    /// The world point at the middle of the canvas.
    center: [2]f32,
    /// The world size the camera shows at `zoom` 1. Use the canvas you gave `View2d.fit`.
    canvas: [2]f32,
    /// How far the window shows from `center` at `zoom` 1, in world units: left and right, then up and down. It starts as half the
    /// canvas. `view` sets it from the window, so a `cover` view that crops the canvas can reach the edges of `bounds`.
    reach: [2][2]f32,
    /// 1 shows the canvas, 2 shows half of it, magnified.
    zoom: f32 = 1,
    /// The world rectangle the view may not leave. `move` and `view` keep the part of the world the window shows inside it. That is
    /// the whole canvas for `fit`, and less of it for `cover`. Where the bounds are smaller than that, the view is centred on them.
    /// Null is unbounded. Shake and `offset` may leave it.
    bounds: ?Rect = null,
    /// Moves the picture, in canvas units: a shake your game computed. It is scaled by `comfort`.
    offset: [2]f32 = .{ 0, 0 },
    /// 0 to 1. Scales `offset`, shake and punch: 0 is a calm camera, 1 is full.
    comfort: f32 = 1,
    /// Do not touch: the shake, the punch spring (value, velocity; named `punching` before 0.2.2) and the generator that aims the shake.
    shaking: Shake = .{},
    punch_spring: [2]f64 = .{ 0, 0 },
    rng: Rng = .{},

    /// A camera over `canvas` units, looking at the middle of it. `seed` aims the shake, so a replay shakes the same way.
    pub fn init(canvas: [2]f32, seed: u64) Camera2d {
        const half: [2]f32 = .{ canvas[0] / 2, canvas[1] / 2 };
        return .{ .center = half, .canvas = canvas, .reach = .{ .{ half[0], half[0] }, .{ half[1], half[1] } }, .rng = Rng.init(seed) };
    }

    /// Pans by a world distance. The result stays inside `bounds`. A distance that is not a number is ignored.
    pub fn move(c: *Camera2d, delta: [2]f32) void {
        c.lookAt(.{ c.center[0] + delta[0], c.center[1] + delta[1] });
    }

    /// Puts the middle of the canvas on a world point, inside `bounds`. A point that is not a number is ignored.
    pub fn lookAt(c: *Camera2d, point: [2]f32) void {
        if (!std.math.isFinite(point[0]) or !std.math.isFinite(point[1])) return;
        c.center = clampCenter(point, c.reach, c.zoom, c.bounds);
    }

    /// Shakes the picture. `amplitude` is in canvas units and fades to zero over `seconds`. A weaker shake does not cut a
    /// stronger one that is still running.
    pub fn shake(c: *Camera2d, amplitude: f32, seconds: f32) void {
        c.shaking.add(amplitude, seconds, shake_hz);
    }

    /// Kicks the zoom: 0.05 grows the picture by 5 percent, then it springs back. Negative values shrink it first. The total
    /// kick stays between -10 and 10.
    pub fn punch(c: *Camera2d, amount: f32) void {
        if (std.math.isFinite(amount)) c.punch_spring[0] = std.math.clamp(c.punch_spring[0] + amount, -max_punch, max_punch);
    }

    /// Advances the shake and the punch by `dt` seconds. Call it once per frame, on the clock the camera should follow.
    pub fn step(c: *Camera2d, dt: f32) void {
        c.shaking.step(dt, &c.rng);
        spring.advance(&c.punch_spring[0], &c.punch_spring[1], 0, punch_tuning, dt);
    }

    /// True while a shake or a punch is still moving the picture.
    pub fn moving(c: *const Camera2d) bool {
        return c.shaking.elapsed < c.shaking.duration or c.punch_spring[0] != 0 or c.punch_spring[1] != 0;
    }

    /// The view for this frame, from the `screen` made by `View2d.fit` or `cover` for the same canvas. It also learns how much of
    /// the world the window shows, for the next `move`.
    pub fn view(c: *Camera2d, screen: View2d) View2d {
        std.debug.assert(c.zoom > 0);
        const middle = screen.toScreen(.{ c.canvas[0] / 2, c.canvas[1] / 2 });
        const area = screen.area;
        c.reach = .{
            .{ (middle[0] - area.x) / screen.scale, (area.x + area.w - middle[0]) / screen.scale },
            .{ (middle[1] - area.y) / screen.scale, (area.y + area.h - middle[1]) / screen.scale },
        };
        const comfort = std.math.clamp(c.comfort, 0, 1);
        const zoom = @max(c.zoom * (1 + @as(f32, @floatCast(c.punch_spring[0])) * comfort), c.zoom * min_punch_zoom);
        const center = clampCenter(c.center, c.reach, zoom, c.bounds);
        const scale = screen.scale * zoom;
        // The canvas middle is where the screen view puts it. The camera keeps its own world point there.
        const shift: [2]f32 = .{
            (c.offset[0] + c.shaking.offset[0]) * comfort * screen.scale,
            (c.offset[1] + c.shaking.offset[1]) * comfort * screen.scale,
        };
        return .{
            .scale = scale,
            .origin = .{ middle[0] - center[0] * scale + shift[0], middle[1] - center[1] * scale + shift[1] },
            .area = screen.area,
            .pixels = screen.pixels,
        };
    }
};

/// Keeps a view that reaches `reach / zoom` on each side of the centre inside `bounds`, or centred on it where it is the larger one.
fn clampCenter(point: [2]f32, reach: [2][2]f32, zoom: f32, bounds: ?Rect) [2]f32 {
    const b = bounds orelse return point;
    const origin: [2]f32 = .{ b.x, b.y };
    const size: [2]f32 = .{ b.w, b.h };
    var out = point;
    for (0..2) |i| {
        const before = reach[i][0] / zoom;
        const after = reach[i][1] / zoom;
        const low = origin[i] + before;
        const high = origin[i] + size[i] - after;
        out[i] = if (low > high) origin[i] + (size[i] - after + before) / 2 else std.math.clamp(point[i], low, high);
    }
    return out;
}

const testing = std.testing;
const eps = 0.001;

fn expectPoint(want: [2]f32, got: [2]f32) !void {
    try testing.expectApproxEqAbs(want[0], got[0], eps);
    try testing.expectApproxEqAbs(want[1], got[1], eps);
}

test "view2d fit centres the canvas and maps pixels both ways" {
    const v: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{});
    try testing.expectApproxEqAbs(@as(f32, 1.5), v.scale, eps);
    try testing.expectEqual(Rect{ .x = 0, .y = 200, .w = 720, .h = 1200 }, v.area);
    for ([_][2]f32{ .{ 0, 0 }, .{ 480, 800 }, .{ 123.5, 77.25 }, .{ -40, 900 } }) |p| {
        try expectPoint(p, v.toWorld(v.toScreen(p)));
    }
    for ([_][2]f32{ .{ 0, 200 }, .{ 719, 1399 }, .{ 360, 800 } }) |p| try testing.expect(v.inside(p));
    for ([_][2]f32{ .{ 360, 199 }, .{ 360, 1400 }, .{ -1, 800 }, .{ 720, 800 } }) |p| try testing.expect(!v.inside(p));
}

test "view2d bars fill the window around the fitted canvas" {
    const tall: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{});
    const tall_bars = tall.bars();
    try testing.expectEqual(@as(usize, 2), tall_bars.slice().len);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 720, .h = 200 }, tall_bars.items[0]);
    try testing.expectEqual(Rect{ .x = 0, .y = 1400, .w = 720, .h = 200 }, tall_bars.items[1]);

    const wide: View2d = .fit(.{ 1600, 900 }, .{ 480, 800 }, .{});
    const wide_bars = wide.bars();
    try testing.expectEqual(@as(usize, 2), wide_bars.slice().len);
    var covered: f32 = wide.area.w * wide.area.h;
    for (wide_bars.slice()) |r| covered += r.w * r.h;
    try testing.expectApproxEqAbs(@as(f32, 1600 * 900), covered, 1);

    const exact: View2d = .fit(.{ 480, 800 }, .{ 480, 800 }, .{});
    try testing.expectEqual(@as(usize, 0), exact.bars().slice().len);
}

test "view2d cover fills the window and crops the canvas" {
    const v: View2d = .cover(.{ 1600, 900 }, .{ 480, 800 }, .{});
    try testing.expectApproxEqAbs(@as(f32, 1600.0 / 480.0), v.scale, eps);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1600, .h = 900 }, v.area);
    try testing.expectEqual(@as(usize, 0), v.bars().slice().len);
    // The middle of the canvas stays the middle of the window, and the top and bottom of the canvas fall outside it.
    const middle = v.toScreen(.{ 240, 400 });
    try testing.expectApproxEqAbs(@as(f32, 800), middle[0], 0.5);
    try testing.expectApproxEqAbs(@as(f32, 450), middle[1], 0.5);
    try testing.expect(v.toScreen(.{ 0, 0 })[1] < 0);
    try testing.expect(v.toScreen(.{ 0, 800 })[1] > 900);
}

test "view2d anchor and insets place the canvas in the free space" {
    const top: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{ .anchor = .{ 0.5, 0 } });
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 720, .h = 1200 }, top.area);
    try testing.expectEqual(@as(usize, 1), top.bars().slice().len);

    const inset: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{ .insets = .{ 0, 100, 0, 300 }, .anchor = .{ 0.5, 1 } });
    // 1200 pixels tall are free and the fit needs 1200: the insets are exact.
    try testing.expectEqual(Rect{ .x = 0, .y = 100, .w = 720, .h = 1200 }, inset.area);
    const bars = inset.bars();
    try testing.expectEqual(@as(usize, 2), bars.slice().len);
    try testing.expectEqual(@as(f32, 100), bars.items[0].h);
    try testing.expectEqual(@as(f32, 300), bars.items[1].h);

    const narrow: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{ .insets = .{ 120, 0, 0, 0 }, .anchor = .{ 1, 0.5 } });
    try testing.expectApproxEqAbs(@as(f32, 1.25), narrow.scale, eps);
    try testing.expectApproxEqAbs(@as(f32, 120), narrow.area.x, eps);

    // A window with no free space still maps without dividing by zero.
    const empty: View2d = .fit(.{ 0, 0 }, .{ 480, 800 }, .{});
    try testing.expect(std.math.isFinite(empty.toWorld(.{ 3, 4 })[0]));
}

test "view2d sprite maps the destination and keeps the other fields" {
    const v: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{});
    const s: Sprite = .{
        .texture = undefined,
        .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .dst = .{ .x = 100, .y = 40, .w = 16, .h = 8 },
        .tint = .{ .r = 1, .g = 2, .b = 3, .a = 4 },
        .rotation = 0.5,
        .snap = true,
    };
    const out = v.sprite(s).sprite;
    try testing.expectEqual(Rect{ .x = 150, .y = 260, .w = 24, .h = 12 }, out.dst);
    try testing.expectEqual(@as(f32, 0.5), out.rotation);
    try testing.expect(out.snap);
    try testing.expectEqual(s.src, out.src);
}

test "camera2d at its start is the identity map" {
    const screen: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{});
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    const v = cam.view(screen);
    try testing.expectEqual(screen.scale, v.scale);
    try expectPoint(screen.origin, v.origin);
}

test "camera2d move clamps to the bounds and centres a small world" {
    const screen: View2d = .fit(.{ 480, 800 }, .{ 480, 800 }, .{});
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    cam.bounds = .{ .x = 0, .y = 0, .w = 960, .h = 1600 };
    cam.move(.{ -1000, -1000 });
    try expectPoint(.{ 240, 400 }, cam.center);
    // At the corner the world origin is the top left of the canvas.
    try expectPoint(.{ 0, 0 }, cam.view(screen).toScreen(.{ 0, 0 }));
    cam.move(.{ 5000, 5000 });
    try expectPoint(.{ 720, 1200 }, cam.center);
    try expectPoint(.{ 480, 800 }, cam.view(screen).toScreen(.{ 960, 1600 }));
    cam.move(.{ -100, 0 });
    try expectPoint(.{ 620, 1200 }, cam.center);

    // Zoomed in, less is visible, so the camera may go further. Zoomed out it must stay inside.
    cam.zoom = 2;
    cam.lookAt(.{ 0, 0 });
    try expectPoint(.{ 120, 200 }, cam.center);

    // Bounds smaller than the view are centred, whatever the camera asked for.
    var small: Camera2d = .init(.{ 480, 800 }, 1);
    small.bounds = .{ .x = 100, .y = 100, .w = 200, .h = 300 };
    small.move(.{ 900, -900 });
    try expectPoint(.{ 200, 250 }, small.center);
    try expectPoint(.{ 200, 250 }, small.view(screen).toWorld(.{ 240, 400 }));
}

test "camera2d punch and shake are deterministic and settle" {
    const screen: View2d = .fit(.{ 720, 1600 }, .{ 480, 800 }, .{});
    var a: Camera2d = .init(.{ 480, 800 }, 77);
    var b: Camera2d = .init(.{ 480, 800 }, 77);
    var other: Camera2d = .init(.{ 480, 800 }, 78);
    for ([_]*Camera2d{ &a, &b, &other }) |c| {
        c.shake(6, 0.2);
        c.punch(0.05);
    }
    try testing.expect(a.moving());
    var differs = false;
    for (0..30) |i| {
        const dt: f32 = if (i % 4 == 0) 0.025 else 1.0 / 60.0;
        a.step(dt);
        b.step(dt);
        other.step(dt);
        try testing.expectEqual(a.view(screen), b.view(screen));
        if (i < 12 and !std.meta.eql(a.view(screen), other.view(screen))) differs = true;
        const o = a.shaking.offset;
        try testing.expect(@sqrt(o[0] * o[0] + o[1] * o[1]) <= 6 + eps);
    }
    try testing.expect(differs);
    for (0..300) |_| a.step(1.0 / 60.0);
    try testing.expect(!a.moving());
    try testing.expectEqual(screen, a.view(screen));
}

test "camera2d punch grows the picture about the canvas middle and comfort calms it" {
    const screen: View2d = .fit(.{ 480, 800 }, .{ 480, 800 }, .{});
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    cam.punch(0.1);
    const v = cam.view(screen);
    try testing.expectApproxEqAbs(@as(f32, 1.1), v.scale, eps);
    try expectPoint(.{ 240, 400 }, v.toScreen(.{ 240, 400 }));
    cam.comfort = 0;
    cam.offset = .{ 9, 9 };
    cam.shake(5, 1);
    cam.step(0.1);
    try testing.expectEqual(screen, cam.view(screen));
    cam.comfort = 0.5;
    cam.punch_spring = .{ 0, 0 };
    cam.shaking = .{};
    try expectPoint(.{ 4.5, 4.5 }, cam.view(screen).toScreen(.{ 0, 0 }));
}

test "camera2d offset and shake may leave the bounds" {
    const screen: View2d = .fit(.{ 480, 800 }, .{ 480, 800 }, .{});
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    cam.bounds = .{ .x = 0, .y = 0, .w = 480, .h = 800 };
    cam.offset = .{ 10, -20 };
    try expectPoint(.{ 10, -20 }, cam.view(screen).toScreen(.{ 0, 0 }));
}

test "camera2d cover reaches every edge of the bounds" {
    const screen: View2d = .cover(.{ 1600, 900 }, .{ 480, 800 }, .{});
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    cam.bounds = .{ .x = 0, .y = 0, .w = 960, .h = 1600 };
    _ = cam.view(screen);
    // The window shows 480 x 270 world units (the origin is a whole pixel, so within a fraction), so the camera may go 135 from the top.
    cam.move(.{ -5000, -5000 });
    try testing.expectApproxEqAbs(@as(f32, 240), cam.center[0], 0.01);
    try testing.expectApproxEqAbs(@as(f32, 135), cam.center[1], 0.5);
    try expectPoint(.{ screen.area.x, screen.area.y }, cam.view(screen).toScreen(.{ 0, 0 }));
    cam.move(.{ 5000, 5000 });
    try testing.expectApproxEqAbs(@as(f32, 1465), cam.center[1], 0.5);
    const far = cam.view(screen).toScreen(.{ 960, 1600 });
    try expectPoint(.{ screen.area.x + screen.area.w, screen.area.y + screen.area.h }, far);
    // Zoomed in, the window shows less and the camera goes closer to the edge.
    cam.zoom = 2;
    cam.lookAt(.{ 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 67.5), cam.center[1], 0.5);
}

test "camera2d ignores a point or distance that is not a number" {
    var cam: Camera2d = .init(.{ 480, 800 }, 1);
    cam.move(.{ std.math.nan(f32), 3 });
    cam.move(.{ 1, std.math.inf(f32) });
    cam.lookAt(.{ std.math.nan(f32), std.math.nan(f32) });
    try expectPoint(.{ 240, 400 }, cam.center);
    cam.bounds = .{ .x = 0, .y = 0, .w = 960, .h = 1600 };
    cam.move(.{ std.math.nan(f32), 0 });
    try expectPoint(.{ 240, 400 }, cam.center);
    cam.punch(1e30);
    try testing.expectEqual(@as(f64, 10), cam.punch_spring[0]);
}

test "view2d keeps the origin on a whole pixel and the bars contiguous" {
    for ([_][2]f32{ .{ 721, 1600 }, .{ 1081, 1921 }, .{ 719, 1599 } }) |size| {
        const v: View2d = .fit(size, .{ 480, 800 }, .{});
        try testing.expectEqual(@round(v.origin[0]), v.origin[0]);
        try testing.expectEqual(@round(v.origin[1]), v.origin[1]);
        var covered: f32 = v.area.w * v.area.h;
        const bars = v.bars();
        for (bars.slice()) |r| {
            try testing.expectEqual(@round(r.x), r.x);
            try testing.expectEqual(@round(r.y), r.y);
            try testing.expectEqual(@round(r.w), r.w);
            try testing.expectEqual(@round(r.h), r.h);
            covered += r.w * r.h;
        }
        try testing.expectEqual(size[0] * size[1], covered);
    }
}
