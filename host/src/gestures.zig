//! System gestures: the back-gesture strips and the exclusion rects (docs/host.md "System bars, cutout and gesture
//! exclusion"). Android takes a back swipe from the left and right screen edges; a game with a drag there (a slider, a
//! scroll bar at the edge) asks the system to leave a region to it with `setExclusion`. The safe area no longer contains
//! the strips (they are not a layout concern), so `insets()` is where a game reads their width.
//!
//!   * Android: the activity publishes the system gesture insets in `MainActivity.gkGestureInsets`; they are read on every
//!     metrics change (never per frame). `setExclusion` queues `View.setSystemGestureExclusionRects` on the UI thread
//!     through `MainActivity.gkSetGestureExclusion`. Both exist only for `Identity.system_bars = .immersive`; with
//!     `.visible` the insets stay zero and `setExclusion` logs once and keeps the rects on the Zig side only.
//!   * Desktop: `insets()` are the `--gk-device` preset's gesture insets (zero otherwise) and the rects are only recorded,
//!     so `applied()` shows what a phone would honour.
//!
//! The rects are drawable pixels, the surface's own coordinates. They are cleared when the drawable size changes (a
//! rotation or a resize): a game sets them again in `.resized`. Call from the SDL callback thread only.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const hostlog = @import("log.zig");

const log = hostlog.scoped(.gk_gestures);

/// Drawable pixels, the fields of `touch.layout.Rect`: `setExclusion` takes the slice `controlRegions` returns as it is.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

/// Android honours a few rects per edge; GabKit holds eight.
pub const max_rects = 8;
/// Android keeps at most this much of an edge's exclusion, counted from the bottom (`View.setSystemGestureExclusionRects`).
pub const max_exclusion_dp: f32 = 200;

/// A vertical range of an edge strip, `[y0, y1)` in drawable pixels.
pub const Span = struct { y0: f32, y1: f32 };

/// The part of one edge strip the system leaves to the game: ascending, disjoint spans.
pub const Edge = struct {
    spans: [max_rects]Span = @splat(.{ .y0 = 0, .y1 = 0 }),
    len: u8 = 0,

    pub fn slice(e: *const Edge) []const Span {
        return e.spans[0..e.len];
    }
};

/// What the platform keeps of the requested rects. Top and bottom are not excludable: only the two side strips are.
pub const Applied = struct { left: Edge = .{}, right: Edge = .{} };

/// The metrics `onMetrics` needs, so this module does not depend on the app shell.
pub const View = struct {
    pixels: [2]f32,
    window: [2]f32,
    display_scale: f32,
};

/// Whether Android's 200 dp limit applies to this build: not to an immersive game (a window whose navigation bar is hidden
/// with transient bars by swipe is exempt, so it gets every rect it asks for), only to `Identity.system_bars = .visible`.
/// From the `android-system-bars` build option; desktop builds default to immersive.
pub const capped = std.mem.eql(u8, host_options.android_system_bars, "visible");

/// Pure model of Android's exclusion rule. Per side strip (the width of `gesture_insets` left or right, drawable pixels),
/// the union of the requested rects that touch it and, when `limit` is set (visible bars), cut to the bottom
/// `max_exclusion_dp` (`display_scale` pixels per dp).
pub fn effective(req: []const Rect, pixels: [2]f32, gesture_insets: [4]f32, display_scale: f32, limit: bool) Applied {
    const budget = if (!limit) std.math.inf(f32) else if (std.math.isFinite(display_scale) and display_scale > 0) max_exclusion_dp * display_scale else 0;
    const rects = req[0..@min(req.len, max_rects)];
    return .{
        .left = edge(rects, 0, gesture_insets[0], pixels[1], budget),
        .right = edge(rects, pixels[0] - gesture_insets[2], pixels[0], pixels[1], budget),
    };
}

fn edge(rects: []const Rect, x0: f32, x1: f32, height: f32, budget: f32) Edge {
    if (!(x1 > x0) or !(budget > 0)) return .{};
    var spans: [max_rects]Span = undefined;
    var n: usize = 0;
    for (rects) |r| {
        if (!valid(r)) continue;
        if (r.x + r.w <= x0 or r.x >= x1) continue;
        const top = std.math.clamp(r.y, 0, height);
        const bottom = std.math.clamp(r.y + r.h, 0, height);
        if (bottom <= top) continue;
        spans[n] = .{ .y0 = top, .y1 = bottom };
        n += 1;
    }
    std.mem.sort(Span, spans[0..n], {}, struct {
        fn less(_: void, a: Span, b: Span) bool {
            return a.y0 < b.y0;
        }
    }.less);
    // Union: touching spans join.
    var merged: usize = 0;
    for (spans[0..n]) |s| {
        if (merged > 0 and s.y0 <= spans[merged - 1].y1) {
            spans[merged - 1].y1 = @max(spans[merged - 1].y1, s.y1);
        } else {
            spans[merged] = s;
            merged += 1;
        }
    }
    // Keep from the bottom up until the budget is spent, then flip back to ascending.
    var out: Edge = .{};
    var remaining = budget;
    var i = merged;
    while (i > 0 and remaining > 0) {
        i -= 1;
        const s = spans[i];
        const length = s.y1 - s.y0;
        out.spans[out.len] = if (length <= remaining) s else .{ .y0 = s.y1 - remaining, .y1 = s.y1 };
        out.len += 1;
        remaining -= length;
    }
    std.mem.reverse(Span, out.spans[0..out.len]);
    return out;
}

var requested: [max_rects]Rect = undefined;
var count: u8 = 0;
/// The platform holds `requested`. False after a failed push, so the same list is pushed again.
var synced = true;
var warned_unavailable = false;
var seen_pixels: ?[2]f32 = null;
var seen_view: View = .{ .pixels = .{ 0, 0 }, .window = .{ 1, 1 }, .display_scale = 1 };
var gesture_px: [4]f32 = .{ 0, 0, 0, 0 };

pub const Error = error{TooManyRects};

/// Asks the system to leave these regions to the game (drawable pixels). `rects` is a slice or array pointer of any struct
/// with numeric `x`, `y`, `w`, `h` fields, so `touch.Pad.controlRegions`' slice goes in as it is. Replaces the previous list;
/// rects with no area (or not finite) and duplicates are dropped, more than `max_rects` distinct ones is `TooManyRects`
/// (nothing changes). Nothing crosses into Java when the list is the one already held. The system takes whole pixels: a
/// region is widened to the pixels it touches.
pub fn setExclusion(rects: anytype) Error!void {
    var next: [max_rects]Rect = undefined;
    var n: usize = 0;
    for (rects) |item| {
        const r: Rect = .{ .x = number(item.x), .y = number(item.y), .w = number(item.w), .h = number(item.h) };
        if (!valid(r)) continue;
        if (contains(next[0..n], r)) continue;
        if (n == max_rects) return error.TooManyRects;
        next[n] = r;
        n += 1;
    }
    replace(next[0..n]);
}

fn replace(next: []const Rect) void {
    if (synced and sameRects(next, requested[0..count])) return;
    @memcpy(requested[0..next.len], next);
    count = @intCast(next.len);
    synced = push(requested[0..count]);
}

fn number(v: anytype) f32 {
    return switch (@typeInfo(@TypeOf(v))) {
        .float => @floatCast(v),
        .int, .comptime_int => @floatFromInt(v),
        .comptime_float => v,
        else => @compileError("exclusion rect fields are numbers"),
    };
}

fn valid(r: Rect) bool {
    // Bounded so the pixel conversion for Java cannot overflow.
    const limit = 1e9;
    return @abs(r.x) < limit and @abs(r.y) < limit and r.w > 0 and r.h > 0 and r.x + r.w < limit and r.y + r.h < limit;
}

fn contains(list: []const Rect, rect: Rect) bool {
    for (list) |have| if (std.meta.eql(have, rect)) return true;
    return false;
}

fn sameRects(a: []const Rect, b: []const Rect) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
    return true;
}

/// Drops every exclusion.
pub fn clear() void {
    replace(&.{});
}

/// The back-gesture strips in drawable pixels: left, top, right, bottom. Refreshed with every metrics change.
pub fn insets() [4]f32 {
    return gesture_px;
}

/// What the platform keeps of the requested rects now (`effective` over the held rects, strips and scale).
pub fn applied() Applied {
    return effective(requested[0..count], seen_view.pixels, gesture_px, seen_view.display_scale, capped);
}

/// The host calls this on every `Metrics` fetch, before it delivers `.resized`: a changed drawable size clears the
/// exclusion (the rects were in the old surface's pixels) and the gesture insets are read again. `fake_gesture` is the
/// desktop preset's gesture insets in window points.
pub fn onMetrics(view: View, fake_gesture: ?[4]f32) void {
    const resized = if (seen_pixels) |p| p[0] != view.pixels[0] or p[1] != view.pixels[1] else false;
    seen_pixels = view.pixels;
    seen_view = view;
    if (resized and count != 0) {
        log.info("drawable size changed to {d}x{d}: {d} exclusion rects cleared", .{ view.pixels[0], view.pixels[1], count });
        clear();
    }
    // A minimised window can report no size: no strip rather than NaN or Inf (which would also break the query's JSON).
    const sized = view.window[0] > 0 and view.window[1] > 0;
    gesture_px = if (fake_gesture) |g| if (!sized) .{ 0, 0, 0, 0 } else .{
        g[0] * view.pixels[0] / view.window[0],
        g[1] * view.pixels[1] / view.window[1],
        g[2] * view.pixels[0] / view.window[0],
        g[3] * view.pixels[1] / view.window[1],
    } else if (comptime builtin.abi.isAndroid()) Android.pollInsets() orelse gesture_px else .{ 0, 0, 0, 0 };
}

/// `gk-ctl get gestures`: the strips, the held rects and what the platform keeps of them.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const g = insets();
    try w.print("{{\"insets\":[{d},{d},{d},{d}],\"requested\":[", .{ g[0], g[1], g[2], g[3] });
    for (requested[0..count], 0..) |r, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("[{d},{d},{d},{d}]", .{ r.x, r.y, r.w, r.h });
    }
    const a = applied();
    try w.print("],\"max_dp\":{d},\"capped\":{any},\"synced\":{any},\"applied\":{{\"left\":[", .{ max_exclusion_dp, capped, synced });
    try writeEdge(w, &a.left);
    try w.writeAll("],\"right\":[");
    try writeEdge(w, &a.right);
    try w.writeAll("]}}");
}

fn writeEdge(w: *std.Io.Writer, e: *const Edge) !void {
    for (e.slice(), 0..) |s, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("[{d},{d}]", .{ s.y0, s.y1 });
    }
}

/// Calls into the platform; counted so a test can see that an unchanged list crosses nothing.
var pushes: u32 = 0;

fn push(rects: []const Rect) bool {
    pushes += 1;
    if (comptime !builtin.abi.isAndroid()) return true;
    switch (Android.setRects(rects)) {
        .queued => return true,
        // A `.visible` activity has no method, now or ever: the rects stay on the Zig side and count as held, so the same
        // list is not looked up (and thrown at) again every frame.
        .missing => {
            if (!warned_unavailable) {
                warned_unavailable = true;
                log.warn("the activity has no gkSetGestureExclusion (Identity.system_bars is .visible): the exclusion stays on the Zig side", .{});
            }
            return true;
        },
        .failed => return false,
    }
}

const Android = struct {
    const ndk = @import("asset_ndk");
    const sdl = @import("sdl");

    const Env = *ndk.JNIEnv;
    const Table = *const ndk.struct_JNINativeInterface;

    // The activity class is process-lifetime: the global ref, the field id and the method id are cached once. A missing field
    // or method is permanent (a `.visible` activity), a missing activity is transient.
    var class: ndk.jclass = null;
    var field: ndk.jfieldID = null;
    var field_missing = false;
    var method: ndk.jmethodID = null;
    var method_missing = false;

    const Push = enum { queued, missing, failed };

    fn setRects(rects: []const Rect) Push {
        if (method_missing) return .missing;
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return .failed));
        const jni: Table = env.*;
        if (jni.ExceptionCheck.?(env) != 0) return .failed;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return .failed);
        defer jni.DeleteLocalRef.?(env, activity);
        if (method == null) {
            const local = jni.GetObjectClass.?(env, activity) orelse return .failed;
            defer jni.DeleteLocalRef.?(env, local);
            const id = jni.GetMethodID.?(env, local, "gkSetGestureExclusion", "([I)Z") orelse {
                method_missing = true;
                return .missing;
            };
            // The class ref is shared with `pollInsets`.
            if (class == null) class = jni.NewGlobalRef.?(env, local) orelse return .failed;
            method = id;
        }
        const quads = jni.NewIntArray.?(env, @intCast(rects.len * 4)) orelse return .failed;
        defer jni.DeleteLocalRef.?(env, quads);
        for (rects, 0..) |r, i| {
            // Whole pixels, widened: floor the origin, ceil the far edge.
            const x: i32 = @intFromFloat(@floor(r.x));
            const y: i32 = @intFromFloat(@floor(r.y));
            const quad = [4]i32{ x, y, @as(i32, @intFromFloat(@ceil(r.x + r.w))) - x, @as(i32, @intFromFloat(@ceil(r.y + r.h))) - y };
            jni.SetIntArrayRegion.?(env, quads, @intCast(i * 4), 4, &quad);
        }
        const args = [_]ndk.jvalue{.{ .l = quads }};
        const queued = jni.CallBooleanMethodA.?(env, activity, method, &args);
        return if (jni.ExceptionCheck.?(env) == 0 and queued != 0) .queued else .failed;
    }

    fn pollInsets() ?[4]f32 {
        if (field_missing) return null;
        const env: Env = @ptrCast(@alignCast(sdl.SDL_GetAndroidJNIEnv() orelse return null));
        const jni: Table = env.*;
        if (jni.ExceptionCheck.?(env) != 0) return null;
        defer if (jni.ExceptionCheck.?(env) != 0) jni.ExceptionClear.?(env);
        if (field == null) {
            const activity: ndk.jobject = @ptrCast(sdl.SDL_GetAndroidActivity() orelse return null);
            defer jni.DeleteLocalRef.?(env, activity);
            const local = jni.GetObjectClass.?(env, activity) orelse return null;
            defer jni.DeleteLocalRef.?(env, local);
            const id = jni.GetStaticFieldID.?(env, local, "gkGestureInsets", "[I") orelse {
                field_missing = true;
                return null;
            };
            if (class == null) class = jni.NewGlobalRef.?(env, local) orelse return null;
            field = id;
        }
        const array: ndk.jintArray = @ptrCast(jni.GetStaticObjectField.?(env, class, field) orelse return null);
        defer jni.DeleteLocalRef.?(env, array);
        if (jni.GetArrayLength.?(env, array) != 4) return null;
        var v: [4]i32 = undefined;
        jni.GetIntArrayRegion.?(env, array, 0, 4, &v);
        return .{ @floatFromInt(v[0]), @floatFromInt(v[1]), @floatFromInt(v[2]), @floatFromInt(v[3]) };
    }
};

fn reset() void {
    count = 0;
    synced = true;
    warned_unavailable = false;
    seen_pixels = null;
    seen_view = .{ .pixels = .{ 0, 0 }, .window = .{ 1, 1 }, .display_scale = 1 };
    gesture_px = .{ 0, 0, 0, 0 };
}

const eq = std.testing.expectEqual;

fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .w = w, .h = h };
}

// A 1080x2400 phone at 2.625 px per dp: 200 dp is 525 px; the strips are 66 px wide.
const phone = [2]f32{ 1080, 2400 };
const strips = [4]f32{ 66, 0, 66, 0 };

test "effective: a rect outside the strips excludes nothing" {
    const a = effective(&.{box(100, 0, 800, 2400)}, phone, strips, 2.625, true);
    try eq(@as(u8, 0), a.left.len);
    try eq(@as(u8, 0), a.right.len);
}

test "effective: a 300 dp rect on the left edge keeps its bottom 200 dp" {
    const a = effective(&.{box(0, 1500, 60, 787)}, phone, strips, 2.625, true);
    try eq(@as(u8, 1), a.left.len);
    try eq(@as(f32, 2287 - 525), a.left.spans[0].y0);
    try eq(@as(f32, 2287), a.left.spans[0].y1);
    try eq(@as(u8, 0), a.right.len);
}

test "effective: overlapping rects union and touching ones join" {
    const a = effective(&.{ box(0, 100, 30, 200), box(10, 250, 30, 200), box(0, 450, 30, 50), box(0, 1000, 30, 10) }, phone, strips, 2.625, true);
    try eq(@as(u8, 2), a.left.len);
    try eq(Span{ .y0 = 100, .y1 = 500 }, a.left.spans[0]);
    try eq(Span{ .y0 = 1000, .y1 = 1010 }, a.left.spans[1]);
}

test "effective: the budget is per edge and spent from the bottom across spans" {
    const a = effective(&.{ box(0, 0, 30, 400), box(0, 1000, 30, 300), box(1030, 0, 50, 2400) }, phone, strips, 2.625, true);
    // Left: 300 px at the bottom, then 225 px of the 400 px span's lower part.
    try eq(@as(u8, 2), a.left.len);
    try eq(Span{ .y0 = 175, .y1 = 400 }, a.left.spans[0]);
    try eq(Span{ .y0 = 1000, .y1 = 1300 }, a.left.spans[1]);
    // Right: its own 525 px, from the bottom of the screen.
    try eq(@as(u8, 1), a.right.len);
    try eq(Span{ .y0 = 2400 - 525, .y1 = 2400 }, a.right.spans[0]);
}

test "effective: immersive keeps every rect, only the strips and the screen limit it" {
    const a = effective(&.{ box(0, 1500, 60, 787), box(0, 0, 30, 400), box(1000, 100, 80, 2000) }, phone, strips, 2.625, false);
    try eq(@as(u8, 2), a.left.len);
    try eq(Span{ .y0 = 0, .y1 = 400 }, a.left.spans[0]);
    try eq(Span{ .y0 = 1500, .y1 = 2287 }, a.left.spans[1]);
    try eq(@as(u8, 1), a.right.len);
    try eq(Span{ .y0 = 100, .y1 = 2100 }, a.right.spans[0]);
    // The 200 dp limit is only for visible bars.
    try eq(@as(u8, 1), effective(&.{box(1000, 100, 80, 2000)}, phone, strips, 2.625, true).right.len);
    try eq(Span{ .y0 = 1575, .y1 = 2100 }, effective(&.{box(1000, 100, 80, 2000)}, phone, strips, 2.625, true).right.spans[0]);
}

test "an unchanged list crosses nothing into the platform" {
    reset();
    defer reset();
    pushes = 0;
    try setExclusion(&[_]Rect{box(0, 100, 40, 300)});
    try eq(@as(u32, 1), pushes);
    try setExclusion(&[_]Rect{box(0, 100, 40, 300)});
    try setExclusion(&[_]Rect{ box(0, 100, 40, 300), box(0, 100, 40, 300) });
    try eq(@as(u32, 1), pushes);
    try setExclusion(&[_]Rect{box(0, 100, 40, 301)});
    try eq(@as(u32, 2), pushes);
    clear();
    clear();
    try eq(@as(u32, 3), pushes);
}

test "a window with no size gives no strips, not NaN" {
    reset();
    defer reset();
    onMetrics(.{ .pixels = .{ 750, 1624 }, .window = .{ 0, 0 }, .display_scale = 2 }, .{ 0, 0, 0, 21 });
    try eq([4]f32{ 0, 0, 0, 0 }, insets());
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try query(null, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "nan") == null and std.mem.indexOf(u8, w.buffered(), "inf") == null);
}

test "effective: no strip, no scale and clipped or empty rects" {
    try eq(@as(u8, 0), effective(&.{box(0, 0, 30, 100)}, phone, .{ 0, 0, 0, 0 }, 2.625, true).left.len);
    try eq(@as(u8, 0), effective(&.{box(0, 0, 30, 100)}, phone, strips, 0, true).left.len);
    const clipped = effective(&.{ box(0, -50, 30, 100), box(0, 2390, 30, 100), box(0, 10, 0, 100) }, phone, strips, 2.625, true);
    try eq(@as(u8, 2), clipped.left.len);
    try eq(Span{ .y0 = 0, .y1 = 50 }, clipped.left.spans[0]);
    try eq(Span{ .y0 = 2390, .y1 = 2400 }, clipped.left.spans[1]);
}

test "setExclusion: dedupes, drops empty rects, refuses a ninth distinct rect and clear empties" {
    reset();
    defer reset();
    try setExclusion(&[_]Rect{ box(0, 0, 10, 10), box(0, 0, 10, 10), box(1, 1, 0, 5) });
    try eq(@as(u8, 1), count);
    var nine: [max_rects + 1]Rect = undefined;
    for (&nine, 0..) |*x, i| x.* = box(@floatFromInt(i), 0, 5, 5);
    try std.testing.expectError(error.TooManyRects, setExclusion(&nine));
    try eq(@as(u8, 1), count); // unchanged by the refusal
    try setExclusion(nine[0..max_rects]);
    try eq(@as(u8, max_rects), count);
    clear();
    try eq(@as(u8, 0), count);
}

test "setExclusion takes touch's Rect shape and integer fields as they are, and widens to whole pixels" {
    reset();
    defer reset();
    const Foreign = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };
    const regions = [_]Foreign{ .{ .x = 0.5, .y = 10.25, .w = 20, .h = 30 }, .{ .w = 0, .h = 5 }, .{ .x = std.math.nan(f32), .w = 5, .h = 5 } };
    try setExclusion(regions[0..]);
    try eq(@as(u8, 1), count);
    try eq(box(0.5, 10.25, 20, 30), requested[0]);
    const Ints = struct { x: i32, y: i32, w: i32, h: i32 };
    try setExclusion(&[_]Ints{.{ .x = 1, .y = 2, .w = 3, .h = 4 }});
    try eq(box(1, 2, 3, 4), requested[0]);
}

test "onMetrics: a drawable size change clears the rects, a same-size refetch (safe area, resume) does not" {
    reset();
    defer reset();
    const portrait: View = .{ .pixels = .{ 1080, 2400 }, .window = .{ 411, 914 }, .display_scale = 2.625 };
    onMetrics(portrait, null);
    try setExclusion(&[_]Rect{box(0, 100, 40, 300)});
    onMetrics(portrait, null);
    try eq(@as(u8, 1), count);
    onMetrics(.{ .pixels = .{ 2400, 1080 }, .window = .{ 914, 411 }, .display_scale = 2.625 }, null);
    try eq(@as(u8, 0), count);
}

test "desktop: insets come from the preset's window points, scaled to drawable pixels" {
    reset();
    defer reset();
    onMetrics(.{ .pixels = .{ 750, 1624 }, .window = .{ 375, 812 }, .display_scale = 2 }, .{ 0, 0, 0, 21 });
    try eq([4]f32{ 0, 0, 0, 42 }, insets());
    onMetrics(.{ .pixels = .{ 750, 1624 }, .window = .{ 375, 812 }, .display_scale = 2 }, null);
    try eq([4]f32{ 0, 0, 0, 0 }, insets());
    // The preset's side strips drive `applied`.
    onMetrics(.{ .pixels = .{ 1624, 750 }, .window = .{ 812, 375 }, .display_scale = 2 }, .{ 10, 0, 10, 0 });
    try setExclusion(&[_]Rect{box(0, 0, 40, 750)});
    // The default build is immersive: the whole rect is kept. With visible bars only the bottom 200 dp (400 px here) is.
    const a = applied();
    try eq(@as(u8, 1), a.left.len);
    try eq(Span{ .y0 = 0, .y1 = 750 }, a.left.spans[0]);
    try eq(@as(u8, 0), a.right.len);
    const visible = effective(requested[0..count], seen_view.pixels, gesture_px, seen_view.display_scale, true);
    try eq(Span{ .y0 = 350, .y1 = 750 }, visible.left.spans[0]);
}

test "query is one JSON object" {
    reset();
    defer reset();
    onMetrics(.{ .pixels = .{ 1080, 2400 }, .window = .{ 360, 800 }, .display_scale = 3 }, .{ 20, 0, 20, 0 });
    try setExclusion(&[_]Rect{box(0, 2000, 30, 400)});
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try query(null, &w);
    try std.testing.expectEqualStrings(
        "{\"insets\":[60,0,60,0],\"requested\":[[0,2000,30,400]],\"max_dp\":200,\"capped\":false,\"synced\":true,\"applied\":{\"left\":[[2000,2400]],\"right\":[]}}",
        w.buffered(),
    );
}
