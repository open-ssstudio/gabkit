//! World-anchored floating text (GKIT-115.7, docs/host.md "World text"): damage numbers, healing pops and labels that follow a
//! world point, drawn through a `View2d`. It is presentation only. Your plugin or view state owns one `WorldText`, and the
//! simulation never reads it.
//!
//!     var text: WorldText = try .init(gpa, .{ .pops = 64, .labels = 96, .glyphs = 2048 });
//!     text.pop(.{ .at = pos, .value = 120, .target = enemy_id, .look = hit });  // pooled, lives for look.life
//!     text.step(world_dt);                                                       // ages the pops
//!     text.label(.{ .at = head, .value = hp, .look = small });                   // this frame only
//!     if (f.text_engine) |te| try f.layer(try text.layer(te, v)); // null without a window, and in replays
//!
//! Numbers draw above the world art and below the HUD (`Frame.layer` sits between them), clipped to `View2d.area`.
//! Positions are world units and sizes are the style's own size in world units. There are no allocations after `init`
//! as long as the text engine reserved a layout class for it (`layout_class`).
const std = @import("std");
const WorldText = @This();
const host = @import("../root.zig");
const gpu = host.gpu;
const draw = host.ui.draw;
const text_api = host.ui.text_api;
const View2d = host.View2d;

/// The colour type of a number: straight alpha, like a sprite tint.
pub const Color = draw.Color;

/// How many bytes of `Item.text` an item keeps. Longer text is cut at a character boundary.
pub const text_bytes = 24;
/// How many bytes of `Look.prefix` an item keeps.
pub const prefix_bytes = 8;
/// The most lanes one target uses. A further simultaneous number shares the last lane.
const max_lanes = 32;

/// Turns a number into text. `out` is `text_bytes` long. Return a slice of `out`, or of static text.
pub const Format = *const fn (value: i64, out: []u8) []const u8;

/// The text engine layout class for this module. Add it to `Engine.reserveText` at setup, so a layout per number allocates
/// nothing, and warm the digits and the prefix (`Engine.prewarmSet`).
pub const layout_class: host.text.Engine.LayoutClass = .{
    .max_text_bytes = text_bytes + prefix_bytes,
    .max_glyphs = text_bytes + prefix_bytes,
    .max_lines = 1,
    .layouts = 4,
};

/// A ring around each glyph, in world units.
pub const Outline = struct { width: f32, color: Color };
/// A copy of each glyph moved by `offset`, in world units.
pub const Shadow = struct { offset: [2]f32, color: Color };

/// How a number looks and moves. Distances are world units, times are seconds.
pub const Look = struct {
    /// The text style. Outline and shadow need an SDF style.
    style: text_api.StyleId,
    /// The colour of the glyphs, straight alpha.
    color: Color = Color.white,
    /// A constant size multiplier on the style's size (0.7 for a small hit, 1.2 for a pet).
    scale: f32 = 1,
    /// How long a pop lives.
    life: f32 = 0.6,
    /// The size at birth, as a multiple of the resting size. It eases down to 1 over `pop_time`.
    pop: f32 = 1.6,
    /// Seconds a pop takes to ease from `pop` down to its resting size.
    pop_time: f32 = 0.15,
    /// How far a pop floats up over its life.
    rise: f32 = 24,
    /// The part of the life after which a pop fades out, 0 to 1.
    fade_from: f32 = 0.6,
    /// A hit on the same target and style within this many seconds of the last one adds to it instead of making a new number.
    merge: f32 = 0.25,
    /// Text put before a value, such as "+". It keeps `prefix_bytes` bytes.
    prefix: []const u8 = "",
    /// Outline width is in world units, so it stays the same while a number pops. SDF styles reach about 3 units at size 24.
    outline: ?Outline = null,
    /// A copy of the glyphs behind them. Needs an SDF style, like `outline`.
    shadow: ?Shadow = null,
    /// Slides the number sideways to stay inside `View2d.area` while its anchor is inside it.
    inside: bool = false,
};

/// A pop or a label.
pub const Item = struct {
    /// The world point the number is centred on.
    at: [2]f32,
    /// The number to show, as `Config.format` writes it. Used when `text` is empty.
    value: i64 = 0,
    /// Text to show instead of a number, up to `text_bytes` bytes.
    text: []const u8 = "",
    /// An id for the thing that was hit, such as an enemy. 0 means none: no merging and no lanes.
    target: u32 = 0,
    /// How far into its life the item starts. A pop starts at 0. A label with no age is steady: full size, opaque, not moving.
    /// With an age it animates as a pop of that age, so a game can derive the motion from its own events.
    age: ?f32 = null,
    /// How the item looks and moves.
    look: Look,
};

/// How much a `WorldText` can hold, and how values become text.
pub const Config = struct {
    /// Live pops. When the pool is full, a new pop replaces the oldest.
    pops: usize = 64,
    /// Labels one frame can hold. A label past that is dropped.
    labels: usize = 96,
    /// Glyphs one frame can draw. A glyph past that is dropped and counted in `dropped_glyphs`.
    glyphs: usize = 2048,
    /// How values become text. The default writes plain decimal digits.
    format: ?Format = null,
};

const Entry = struct {
    at: [2]f32,
    age: f32,
    /// False for a steady label.
    moving: bool,
    value: i64,
    target: u32,
    lane: u8,
    text_len: u8,
    prefix_len: u8,
    text: [text_bytes]u8,
    prefix: [prefix_bytes]u8,
    /// `look.prefix` is empty: the entry owns a copy.
    look: Look,
};

gpa: std.mem.Allocator,
pops: []Entry,
pop_len: usize = 0,
labels: []Entry,
label_len: usize = 0,
commands: []draw.Command,
format: ?Format,
/// Glyphs left out because the command buffer (`Config.glyphs`) was full, since `init`.
dropped_glyphs: u32 = 0,

/// Makes the pools from `config`. Everything is allocated here, so drawing allocates nothing.
pub fn init(gpa: std.mem.Allocator, config: Config) !WorldText {
    const pops = try gpa.alloc(Entry, config.pops);
    errdefer gpa.free(pops);
    const labels = try gpa.alloc(Entry, config.labels);
    errdefer gpa.free(labels);
    // Room for the clip pair around the glyphs.
    const commands = try gpa.alloc(draw.Command, config.glyphs + 2);
    return .{ .gpa = gpa, .pops = pops, .labels = labels, .commands = commands, .format = config.format };
}

/// Frees the pools.
pub fn deinit(wt: *WorldText) void {
    wt.gpa.free(wt.pops);
    wt.gpa.free(wt.labels);
    wt.gpa.free(wt.commands);
    wt.* = undefined;
}

/// Starts a number that floats up and fades. A hit on the same nonzero `target` with the same style, colour, scale and prefix
/// within `look.merge` seconds of the number already there adds to it, moves it to the new point and starts its life again, so
/// a heal never adds into a hit and a crit never into a normal hit. Any other number on that target takes the lowest free lane,
/// one line above the others. A full pool drops its oldest pop. An `age` that is negative or not a number is refused.
pub fn pop(wt: *WorldText, item: Item) void {
    if (wt.pops.len == 0 or !(item.look.life > 0)) return;
    if (item.age) |age| if (!(age >= 0 and age < item.look.life)) return;
    var e = entry(item);
    e.moving = true;
    // The slot a full pool gives up, chosen first so its lane counts as free.
    var victim: ?usize = null;
    if (wt.pop_len == wt.pops.len) {
        var oldest: usize = 0;
        for (wt.pops, 0..) |p, i| {
            if (p.age > wt.pops[oldest].age) oldest = i;
        }
        victim = oldest;
    }
    if (item.target != 0) {
        var lanes: u64 = 0;
        var merge_into: ?*Entry = null;
        for (wt.pops[0..wt.pop_len], 0..) |*p, i| {
            if (p.target != item.target) continue;
            if (i != victim) lanes |= @as(u64, 1) << @intCast(p.lane);
            if (p.age <= item.look.merge and mergeable(p, &e) and (merge_into == null or p.age < merge_into.?.age)) merge_into = p;
        }
        if (merge_into) |p| {
            e.value +|= p.value;
            e.lane = p.lane;
            p.* = e;
            return;
        }
        e.lane = @intCast(@min(@ctz(~lanes), max_lanes - 1));
    }
    if (victim) |i| {
        wt.pops[i] = e;
    } else {
        wt.pops[wt.pop_len] = e;
        wt.pop_len += 1;
    }
}

/// Two number pops that look alike: only those add up.
fn mergeable(a: *const Entry, b: *const Entry) bool {
    return a.text_len == 0 and b.text_len == 0 and a.look.style == b.look.style and a.look.scale == b.look.scale and
        std.meta.eql(a.look.color, b.look.color) and std.mem.eql(u8, a.prefix[0..a.prefix_len], b.prefix[0..b.prefix_len]);
}

/// Ages the pops by `dt` seconds and frees the ones past their life. Call it with the time your game world runs at,
/// so a pause holds the numbers still.
pub fn step(wt: *WorldText, dt: f32) void {
    const d = if (dt > 0) dt else 0;
    var i: usize = 0;
    while (i < wt.pop_len) {
        const p = &wt.pops[i];
        p.age += d;
        if (p.age >= p.look.life) {
            wt.pop_len -= 1;
            p.* = wt.pops[wt.pop_len];
        } else i += 1;
    }
}

/// Shows a number for this frame only: call it every frame you want it, then `layer`. `target` and `look.merge` do nothing. An
/// `age` that is negative or not a number is refused.
pub fn label(wt: *WorldText, item: Item) void {
    if (wt.label_len == wt.labels.len) return;
    if (item.age) |age| if (!(age >= 0 and age < item.look.life)) return;
    wt.labels[wt.label_len] = entry(item);
    wt.label_len += 1;
}

/// Removes every pop, for a new fight or a level reload.
pub fn clear(wt: *WorldText) void {
    wt.pop_len = 0;
    wt.label_len = 0;
}

/// How many pops are alive.
pub fn live(wt: *const WorldText) usize {
    return wt.pop_len;
}

/// The frame's glyphs as one layer for `Frame.layer`, clipped to `v.area`, and forgets this frame's labels. `engine` is
/// `Frame.text_engine`. The commands live in this struct until the next call. Allocates nothing once the text engine
/// has a reserved layout (`layout_class`) and the glyphs are warm.
pub fn layer(wt: *WorldText, engine: text_api.Engine, v: View2d) text_api.Error!gpu.Layer {
    defer wt.label_len = 0;
    var n: usize = 0;
    wt.commands[n] = .{ .scissor_push = v.area };
    n += 1;
    for (wt.pops[0..wt.pop_len]) |*e| try wt.emit(engine, v, e, &n);
    for (wt.labels[0..wt.label_len]) |*e| try wt.emit(engine, v, e, &n);
    wt.commands[n] = .scissor_pop;
    n += 1;
    return .{ .ui = .{ .commands = wt.commands[0..n], .canvas_scale = v.scale } };
}

fn emit(wt: *WorldText, engine: text_api.Engine, v: View2d, e: *const Entry, n: *usize) text_api.Error!void {
    const look = e.look;
    const pose = Pose.at(look, if (e.moving) e.age else null);
    if (pose.alpha <= 0 or !std.math.isFinite(e.at[0]) or !std.math.isFinite(e.at[1])) return;
    var buffer: [prefix_bytes + text_bytes]u8 = undefined;
    const request: text_api.Request = .{
        .style = look.style,
        .text = wt.compose(e, &buffer),
        .max_width = null,
        .wrap = .none,
        .scale = v.scale,
        .use_reserved_layout = true,
    };
    const layout = try engine.layout(&request);
    defer engine.release(layout.id);
    const resting = look.scale;
    const size = resting * pose.scale;
    const k = v.scale * size;
    const w = layout.metrics.w * k;
    const h = layout.metrics.h * k;
    const anchor = v.toScreen(e.at);
    // A lane is one resting line above the one below it.
    const lift = (pose.rise * v.scale) + @as(f32, @floatFromInt(e.lane)) * layout.metrics.h * resting * v.scale;
    var left = anchor[0] - w / 2;
    const top = anchor[1] - lift - h / 2;
    const a = v.area;
    if (look.inside and v.inside(anchor) and w <= a.w) left = std.math.clamp(left, a.x, a.x + a.w - w);
    if (left >= a.x + a.w or left + w <= a.x or top >= a.y + a.h or top + h <= a.y) return;

    const texels = (if (layout.sdf_base > 0 and layout.em > 0) layout.sdf_base / layout.em else 1) / size;
    const tint = fade(look.color, pose.alpha);
    const outline: ?draw.Glyph.Outline = if (look.outline) |o| .{ .width = o.width, .color = fade(o.color, pose.alpha) } else null;
    const shadow: @FieldType(draw.Glyph, "shadow") = if (look.shadow) |s| .{ .offset = s.offset, .color = fade(s.color, pose.alpha) } else null;
    for (engine.glyphs(layout.id)) |g| {
        if (g.dst.h <= 0) continue;
        // The last slot is the clip's pop.
        if (n.* + 1 >= wt.commands.len) {
            wt.dropped_glyphs +|= 1;
            continue;
        }
        wt.commands[n.*] = .{ .glyph = .{
            .atlas = g.atlas,
            .mode = g.mode,
            .src = g.src,
            .dst = .{ .x = left + g.dst.x * k, .y = top + g.dst.y * k, .w = g.dst.w * k, .h = g.dst.h * k },
            .tint = tint,
            .outline = outline,
            .shadow = shadow,
            .sdf_texels_per_canvas = texels,
            .sdf_texels_per_device_pixel = texels / v.scale,
        } };
        n.* += 1;
    }
}

/// The text of `e` in `buffer`.
fn compose(wt: *const WorldText, e: *const Entry, buffer: *[prefix_bytes + text_bytes]u8) []const u8 {
    @memcpy(buffer[0..e.prefix_len], e.prefix[0..e.prefix_len]);
    var len: usize = e.prefix_len;
    if (e.text_len != 0) {
        @memcpy(buffer[len..][0..e.text_len], e.text[0..e.text_len]);
        return buffer[0 .. len + e.text_len];
    }
    var digits: [text_bytes]u8 = undefined;
    const shown = if (wt.format) |format| format(e.value, &digits) else std.fmt.bufPrint(&digits, "{d}", .{e.value}) catch unreachable;
    const kept = fit(shown, text_bytes);
    @memcpy(buffer[len..][0..kept.len], kept);
    len += kept.len;
    return buffer[0..len];
}

fn entry(item: Item) Entry {
    var e: Entry = .{
        .at = item.at,
        .age = item.age orelse 0,
        .moving = item.age != null,
        .value = item.value,
        .target = item.target,
        .lane = 0,
        .text_len = 0,
        .prefix_len = 0,
        .text = undefined,
        .prefix = undefined,
        .look = item.look,
    };
    e.look.prefix = "";
    const text = fit(item.text, text_bytes);
    @memcpy(e.text[0..text.len], text);
    e.text_len = @intCast(text.len);
    const prefix = fit(item.look.prefix, prefix_bytes);
    @memcpy(e.prefix[0..prefix.len], prefix);
    e.prefix_len = @intCast(prefix.len);
    return e;
}

/// The first `max` bytes of `s`, cut so no character is split.
fn fit(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and s[cut] & 0xC0 == 0x80) cut -= 1;
    return s[0..cut];
}

fn fade(c: Color, alpha: f32) Color {
    var out = c;
    out.a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * alpha));
    return out;
}

/// What a pop looks like at an age: a size multiplier, the rise so far and the opacity.
const Pose = struct {
    scale: f32,
    rise: f32,
    alpha: f32,

    fn at(look: Look, age: ?f32) Pose {
        const a = age orelse return .{ .scale = 1, .rise = 0, .alpha = 1 };
        const t = std.math.clamp(a / look.life, 0, 1);
        const settle = if (look.pop_time > 0) std.math.clamp(a / look.pop_time, 0, 1) else 1;
        const out = 1 - (1 - settle) * (1 - settle) * (1 - settle);
        const from = std.math.clamp(look.fade_from, 0, 1);
        return .{
            .scale = look.pop + (1 - look.pop) * out,
            .rise = look.rise * t,
            .alpha = if (t <= from) 1 else std.math.clamp(1 - (t - from) / (1 - from), 0, 1),
        };
    }
};

const testing = std.testing;

const hit: Look = .{ .style = 0 };

fn tiny(gpa: std.mem.Allocator) !WorldText {
    return try .init(gpa, .{ .pops = 4, .labels = 3, .glyphs = 64 });
}

test "world_text.test.hits on one target inside the merge time add up and start the number again" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    t.pop(.{ .at = .{ 0, 0 }, .value = 10, .target = 7, .look = hit });
    t.step(0.2);
    t.pop(.{ .at = .{ 5, 5 }, .value = 7, .target = 7, .look = hit });
    try testing.expectEqual(@as(usize, 1), t.live());
    try testing.expectEqual(@as(i64, 17), t.pops[0].value);
    try testing.expectEqual(@as(f32, 0), t.pops[0].age);
    try testing.expectEqual(@as(f32, 5), t.pops[0].at[0]);
    // The merge window counts from the last hit, so a steady stream keeps adding.
    t.step(0.25);
    t.pop(.{ .at = .{ 5, 5 }, .value = 3, .target = 7, .look = hit });
    try testing.expectEqual(@as(usize, 1), t.live());
    try testing.expectEqual(@as(i64, 20), t.pops[0].value);
    // Later than the window: a new number.
    t.step(0.3);
    t.pop(.{ .at = .{ 5, 5 }, .value = 1, .target = 7, .look = hit });
    try testing.expectEqual(@as(usize, 2), t.live());
}

test "world_text.test.merging needs the same target and style, a target, and a value" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 8, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .look = .{ .style = 1 } });
    try testing.expectEqual(@as(usize, 3), t.live());
    t.clear();
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .text = "miss", .target = 9, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .text = "miss", .target = 9, .look = hit });
    try testing.expectEqual(@as(usize, 4), t.live());
}

test "world_text.test.only pops that look alike merge: a heal never adds into a hit" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    const gold: Color = .{ .r = 255, .g = 200, .b = 40, .a = 255 };
    const heal: Color = .{ .r = 90, .g = 230, .b = 110, .a = 255 };
    t.pop(.{ .at = .{ 0, 0 }, .value = 100, .target = 7, .look = .{ .style = 0, .color = gold } });
    t.pop(.{ .at = .{ 0, 0 }, .value = 30, .target = 7, .look = .{ .style = 0, .color = heal, .prefix = "+" } });
    try testing.expectEqual(@as(usize, 2), t.live());
    t.pop(.{ .at = .{ 0, 0 }, .value = 5, .target = 7, .look = .{ .style = 0, .color = gold, .scale = 1.2 } });
    try testing.expectEqual(@as(usize, 3), t.live());
    t.pop(.{ .at = .{ 0, 0 }, .value = 5, .target = 7, .look = .{ .style = 0, .color = gold } });
    try testing.expectEqual(@as(usize, 3), t.live());
    try testing.expectEqual(@as(i64, 105), t.pops[0].value);
}

test "world_text.test.an age that is negative or not a number is refused" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    for ([_]f32{ -1, std.math.nan(f32), std.math.inf(f32) }) |age| {
        t.pop(.{ .at = .{ 0, 0 }, .value = 1, .age = age, .look = hit });
        t.label(.{ .at = .{ 0, 0 }, .value = 1, .age = age, .look = hit });
    }
    try testing.expectEqual(@as(usize, 0), t.live());
    try testing.expectEqual(@as(usize, 0), t.label_len);
}

test "world_text.test.a full pool gives up the oldest pop's lane to the new one" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .age = 0.5, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 2, .target = 7, .age = 0.4, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 3, .target = 8, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 4, .look = hit });
    try testing.expectEqual(@as(usize, 4), t.live());
    // The pool is full: the oldest (value 1, lane 0) goes, so the new hit takes lane 0, not 2.
    t.pop(.{ .at = .{ 0, 0 }, .value = 9, .target = 7, .look = hit });
    for (t.pops) |p| {
        if (p.value == 9) try testing.expectEqual(@as(u8, 0), p.lane);
        try testing.expect(p.value != 1);
    }
}

test "world_text.test.the other pops on a target take the lowest free lane, and a freed lane is used again" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .look = hit });
    t.step(0.3);
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .look = hit });
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 8, .look = hit });
    try testing.expectEqual(@as(u8, 0), t.pops[0].lane);
    try testing.expectEqual(@as(u8, 1), t.pops[1].lane);
    try testing.expectEqual(@as(u8, 0), t.pops[2].lane);
    // A third hit inside the window joins the younger number, in its lane.
    t.step(0.1);
    t.pop(.{ .at = .{ 0, 0 }, .value = 5, .target = 7, .look = hit });
    try testing.expectEqual(@as(usize, 3), t.live());
    try testing.expectEqual(@as(i64, 6), t.pops[1].value);
    // The first number expires (0.6 s of life), so its lane is free again.
    t.step(0.25);
    try testing.expectEqual(@as(usize, 2), t.live());
    t.step(0.3);
    t.pop(.{ .at = .{ 0, 0 }, .value = 1, .target = 7, .look = hit });
    var lane: ?u8 = null;
    for (t.pops[0..t.pop_len]) |p| {
        if (p.target == 7 and p.value == 1) lane = p.lane;
    }
    try testing.expectEqual(@as(u8, 0), lane.?);
}

test "world_text.test.a full pool replaces the oldest pop, and expired pops free their slot" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    for (0..4) |i| {
        t.pop(.{ .at = .{ 0, 0 }, .value = @intCast(i), .look = hit });
        t.step(0.1);
    }
    t.pop(.{ .at = .{ 0, 0 }, .value = 99, .look = hit });
    try testing.expectEqual(@as(usize, 4), t.live());
    for (t.pops) |p| try testing.expect(p.value != 0);
    t.step(1);
    try testing.expectEqual(@as(usize, 0), t.live());
}

test "world_text.test.an item keeps cut text and a copy of its prefix" {
    var t = try tiny(testing.allocator);
    defer t.deinit();
    var gone = [_]u8{ '+', 'x' };
    t.pop(.{ .at = .{ 0, 0 }, .text = "a long text with more than 24 bytes é", .look = .{ .style = 0, .prefix = &gone } });
    gone[0] = '-';
    var buffer: [prefix_bytes + text_bytes]u8 = undefined;
    const shown = t.compose(&t.pops[0], &buffer);
    try testing.expectEqualStrings("+xa long text with more th", shown);
    t.pop(.{ .at = .{ 0, 0 }, .text = "ééééééééééééé", .look = hit });
    try testing.expectEqual(@as(u8, 24), t.pops[1].text_len);
    try testing.expect(std.unicode.utf8ValidateSlice(t.pops[1].text[0..t.pops[1].text_len]));
    t.pop(.{ .at = .{ 0, 0 }, .value = -42, .look = .{ .style = 0, .prefix = "+" } });
    try testing.expectEqualStrings("+-42", t.compose(&t.pops[2], &buffer));
}

fn thousands(value: i64, out: []u8) []const u8 {
    return std.fmt.bufPrint(out, "{d}K", .{@divTrunc(value, 1000)}) catch "?";
}

test "world_text.test.a format function writes the value, after the prefix" {
    var t: WorldText = try .init(testing.allocator, .{ .pops = 2, .labels = 1, .glyphs = 8, .format = thousands });
    defer t.deinit();
    t.pop(.{ .at = .{ 0, 0 }, .value = 12500, .look = .{ .style = 0, .prefix = "+" } });
    var buffer: [prefix_bytes + text_bytes]u8 = undefined;
    try testing.expectEqualStrings("+12K", t.compose(&t.pops[0], &buffer));
}

test "world_text.test.the pose pops, rises and fades" {
    const look: Look = .{ .style = 0 };
    const born = Pose.at(look, 0);
    try testing.expectEqual(@as(f32, 1.6), born.scale);
    try testing.expectEqual(@as(f32, 1), born.alpha);
    const settled = Pose.at(look, 0.15);
    try testing.expectEqual(@as(f32, 1), settled.scale);
    const late = Pose.at(look, 0.48);
    try testing.expectApproxEqAbs(@as(f32, 0.5), late.alpha, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 19.2), late.rise, 1e-4);
    try testing.expectEqual(@as(f32, 0), Pose.at(look, 0.6).alpha);
    const steady = Pose.at(look, null);
    try testing.expect(steady.scale == 1 and steady.rise == 0 and steady.alpha == 1);
}

/// A text engine with one SDF style, reserved for these tests.
const Fixture = struct {
    engine: host.text.Engine,
    style: text_api.StyleId,

    fn init(self: *Fixture, gpa: std.mem.Allocator) !void {
        self.engine = try host.text.Engine.init(gpa, .failing, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none, .raster_threads = 0 });
        errdefer self.engine.deinit();
        self.style = try self.engine.addStyle(.{ .name = "pop", .fonts = host.text.bundled_fonts, .size = 24, .mode = .sdf });
        try self.engine.reserveText(.{ .classes = &.{layout_class}, .atlas_entries = 128 });
        try testing.expectEqual(@as(usize, 0), try self.engine.prewarmSet(.{ .glyphs = "0123456789+-x" }));
        _ = self.engine.apiEngine().takeUploads();
    }
};

test "world_text.test.a layer clips to the area and draws one glyph per character, with outline, shadow and fade" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator);
    defer fixture.engine.deinit();
    var t: WorldText = try .init(testing.allocator, .{ .pops = 4, .labels = 4, .glyphs = 64 });
    defer t.deinit();
    const v: View2d = .fit(.{ 720, 1600 }, .{ 360, 800 }, .{});
    const look: Look = .{
        .style = fixture.style,
        .prefix = "+",
        .outline = .{ .width = 2, .color = .{ .r = 1, .g = 2, .b = 3, .a = 200 } },
        .shadow = .{ .offset = .{ 1, 1 }, .color = .{ .r = 9, .g = 9, .b = 9, .a = 100 } },
    };
    t.pop(.{ .at = .{ 180, 400 }, .value = 120, .look = look });
    t.step(0.48);
    t.label(.{ .at = .{ 100, 100 }, .value = 5, .look = .{ .style = fixture.style } });
    // Far outside the area: no glyphs.
    t.label(.{ .at = .{ 5000, 100 }, .value = 5, .look = .{ .style = fixture.style } });
    const out = try t.layer(fixture.engine.apiEngine(), v);
    const commands = out.ui.commands;
    // The clip pair, "+120" and "5".
    try testing.expectEqual(@as(usize, 2 + 4 + 1), commands.len);
    try testing.expectEqual(v.area.w, commands[0].scissor_push.w);
    try testing.expect(commands[commands.len - 1] == .scissor_pop);
    const first = commands[1].glyph;
    try testing.expect(first.tint.a == 127 or first.tint.a == 128);
    try testing.expect(first.outline.?.color.a == 100 or first.outline.?.color.a == 99);
    try testing.expect(first.shadow.?.color.a == 50 or first.shadow.?.color.a == 49);
    try testing.expectEqual(@as(f32, 2), first.outline.?.width);
    try testing.expectEqual(@as(f32, 255), @as(f32, @floatFromInt(commands[5].glyph.tint.a)));
    // The labels are gone after one layer.
    try testing.expectEqual(@as(usize, 0), t.label_len);
    // A steady label sits at its anchor, centred.
    const steady = commands[5].glyph;
    const anchor = v.toScreen(.{ 100, 100 });
    try testing.expect(@abs((steady.dst.x + steady.dst.w / 2) - anchor[0]) < 12 * v.scale);
}

test "world_text.test.a full command buffer drops glyphs, keeps the clip pair and counts them" {
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator);
    defer fixture.engine.deinit();
    var t: WorldText = try .init(testing.allocator, .{ .pops = 4, .labels = 4, .glyphs = 3 });
    defer t.deinit();
    const v: View2d = .fit(.{ 720, 1600 }, .{ 360, 800 }, .{});
    t.label(.{ .at = .{ 180, 400 }, .value = 12345, .look = .{ .style = fixture.style } });
    const out = try t.layer(fixture.engine.apiEngine(), v);
    try testing.expectEqual(@as(usize, 5), out.ui.commands.len);
    try testing.expect(out.ui.commands[0] == .scissor_push and out.ui.commands[4] == .scissor_pop);
    try testing.expectEqual(@as(u32, 2), t.dropped_glyphs);
}

test "world_text.test.pops and labels allocate nothing per frame once the engine is warm" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var fixture: Fixture = undefined;
    try fixture.init(counting.allocator());
    defer fixture.engine.deinit();
    var t: WorldText = try .init(testing.allocator, .{ .pops = 8, .labels = 8, .glyphs = 256 });
    defer t.deinit();
    const v: View2d = .fit(.{ 720, 1600 }, .{ 360, 800 }, .{});
    const look: Look = .{ .style = fixture.style, .prefix = "+", .outline = .{ .width = 2, .color = Color.white } };
    const api = fixture.engine.apiEngine();
    // One frame first: the first layout of each string shapes it.
    t.pop(.{ .at = .{ 100, 100 }, .value = 1234567890, .target = 3, .look = look });
    _ = try t.layer(api, v);
    _ = api.takeUploads();
    const before = counting.alloc_index;
    const resizes = counting.resize_index;
    for (0..120) |i| {
        t.pop(.{ .at = .{ 100, 100 }, .value = @intCast(i % 10), .target = @intCast(1 + i % 5), .look = look });
        t.label(.{ .at = .{ 200, 300 }, .value = @intCast(i), .look = .{ .style = fixture.style } });
        t.step(0.016);
        _ = try t.layer(api, v);
        _ = api.takeUploads();
    }
    try testing.expectEqual(before, counting.alloc_index);
    try testing.expectEqual(resizes, counting.resize_index);
    try testing.expectEqual(@as(usize, 0), fixture.engine.stats().reserve_misses);
}
