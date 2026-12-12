//! The UI editor's timeline dock (M7): the model it shows and the edits it writes. The editor wires it in (its
//! "timeline" section in `ui-editor.zig`); this file reads the open document's clips from the source and turns a drag, a
//! trim, a split, a paste, a delete or a recorded key into `zon_edit` calls, so every edit is one write with undo.
//!
//! What it shows is the source, not the bake: a block's time is its `.at` resolved through the clip's marks, a `uses`
//! entry is one grouped bar (the bake expands it), and the keys share one row. Track targets are shown by their source
//! spelling: a material parameter is `material.NAME`, one row per parameter, as the reader takes it back.
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const ui = host.ui;
const schema = ui.schema;
const zon_edit = ui.zon_edit;
const tlk = kit.timeline;
const Allocator = std.mem.Allocator;
const Id = ui.host.Id;

pub const Item = zon_edit.Source.ClipItem;
pub const Ease = tlk.Ease;

/// Pixels per row of the track list and the lanes.
pub const row_h: f32 = 18;
/// The shortest block a trim leaves, in seconds.
pub const min_dur: f32 = 0.01;
/// How close, in pixels, a dragged edge snaps.
pub const snap_px: f32 = 8;
/// Times are written to the millisecond, and never as `-0`.
pub fn round(t: f32) f32 {
    const r = @round(t * 1000) / 1000;
    return if (r == 0) 0 else r;
}

/// `v` clamped to `lo..hi`, or `v` itself when the bounds are out of order (a hand-edited clip whose length or times do
/// not bake): the dock shows such a source and must not trip `std.math.clamp`'s assertion.
pub fn clampTo(v: f32, lo: f32, hi: f32) f32 {
    return if (lo <= hi) std.math.clamp(v, lo, hi) else v;
}

pub const speeds = [_]f32{ 0.1, 0.25, 0.5, 1, 2 };
pub const speed_names = [_][]const u8{ "0.1x", "0.25x", "0.5x", "1x", "2x" };

/// The easings a block may name (`unset` and `custom_curve` are not authorable), in declaration order.
pub const eases = blk: {
    var out: [64]Ease = undefined;
    var n: usize = 0;
    for (std.meta.fieldNames(Ease)) |name| {
        const v: Ease = @field(Ease, name);
        if (v == .unset or v == .custom_curve) continue;
        out[n] = v;
        n += 1;
    }
    const final: [n]Ease = out[0..n].*;
    break :blk final;
};

pub const ease_names = blk: {
    var out: [eases.len][]const u8 = undefined;
    for (eases, 0..) |v, i| out[i] = @tagName(v);
    const final = out;
    break :blk final;
};

pub const RowKind = enum { track, use, keys };

pub const RowInfo = struct {
    kind: RowKind,
    label: []const u8,
    /// A track's place in `.tracks`, its node path and its target's source spelling.
    track: u32 = 0,
    node: []const u8 = "",
    target: []const u8 = "",
    first: u32,
    count: u32,
};

/// What the dock knows of one bar besides what it draws.
pub const BarSrc = struct {
    item: Item,
    row: u32,
    /// The mark `.at` names ("" for a plain time) and that mark's time: a move keeps the mark and changes the offset.
    mark: []const u8 = "",
    mark_t: f32 = 0,
    block: ?schema.ClipBlock = null,
    /// A use: the clip it plays.
    use_clip: []const u8 = "",
    /// A key: its event.
    event: []const u8 = "",
};

/// The open document's clips as the dock shows them. Rebuilt from the source after every write, reload and document
/// change, never per frame.
pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    doc: ?schema.Document = null,
    /// The shown clip: its place in `doc.clips`.
    clip: ?usize = null,
    length: f32 = 0,
    marks: std.ArrayList(tlk.TimeRuler.Mark) = .empty,
    mark_times: std.ArrayList(f32) = .empty,
    rows: std.ArrayList(RowInfo) = .empty,
    bars: std.ArrayList(tlk.Bar) = .empty,
    srcs: std.ArrayList(BarSrc) = .empty,
    views: std.ArrayList(tlk.Row) = .empty,
    labels: std.ArrayList([]const u8) = .empty,
    row_sel: std.ArrayList(bool) = .empty,
    clip_names: std.ArrayList([]const u8) = .empty,
    /// Why the source could not be read, for the console.
    problem: []const u8 = "",

    pub fn init(gpa: Allocator) Model {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(m: *Model) void {
        m.arena.deinit();
    }

    pub fn reset(m: *Model) void {
        _ = m.arena.reset(.retain_capacity);
        const arena = m.arena;
        m.* = .{ .arena = arena };
    }

    pub fn currentClip(m: *const Model) ?schema.Clip {
        const doc = m.doc orelse return null;
        return doc.clips[m.clip orelse return null];
    }

    pub fn clipNamed(m: *const Model, name: []const u8) ?usize {
        const doc = m.doc orelse return null;
        for (doc.clips, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
        return null;
    }

    /// Reads `text` (the document's source) and shows clip `want`, else its first clip.
    pub fn load(m: *Model, text: []const u8, want: []const u8) !void {
        m.reset();
        const a = m.arena.allocator();
        const z = try a.dupeSentinel(u8, text, 0);
        var diag: ui.zon.Diagnostics = .{ .arena = a };
        m.doc = ui.zon.parse(a, "timeline.ui.zon", z, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                m.problem = if (diag.messages.items.len != 0) diag.messages.items[0] else "the source does not parse";
                return;
            },
        };
        const doc = m.doc.?;
        for (doc.clips) |c| try m.clip_names.append(a, c.name);
        if (doc.clips.len == 0) return;
        m.clip = m.clipNamed(want) orelse 0;
        try m.build(a);
    }

    /// Seconds from the clip's start of `at`, through the marks; 0 for a mark that is not there.
    pub fn resolve(clip: schema.Clip, at: schema.ClipTime) f32 {
        var t = at;
        var total: f32 = 0;
        var steps: usize = 0;
        while (t.mark.len != 0 and steps <= clip.marks.len) : (steps += 1) {
            total += t.offset;
            t = for (clip.marks) |mk| {
                if (std.mem.eql(u8, mk.name, t.mark)) break mk.at;
            } else return total;
        }
        return total + t.offset;
    }

    /// The length of library clip `name` (`"GkMotion/pop_in"`), read from the library GabKit ships; null for another name.
    fn libraryLength(a: Allocator, name: []const u8) !?f32 {
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
        const source = ui.builtinClipLibrary(name[0..slash]) orelse return null;
        var diag: ui.zon.Diagnostics = .{ .arena = a };
        const lib = ui.zon.parse(a, "library.ui.zon", source, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        for (lib.clips) |c| if (std.mem.eql(u8, c.name, name[slash + 1 ..])) return c.length;
        return null;
    }

    fn build(m: *Model, a: Allocator) !void {
        const doc = m.doc.?;
        const clip = doc.clips[m.clip.?];
        m.length = clip.length;
        for (clip.marks) |mk| {
            const t = resolve(clip, .{ .mark = mk.name });
            try m.marks.append(a, .{ .name = mk.name, .t = t });
            try m.mark_times.append(a, t);
        }
        for (clip.tracks, 0..) |track, ti| {
            const first: u32 = @intCast(m.bars.items.len);
            for (track.blocks, 0..) |b, bi| {
                const kind: tlk.BarKind = switch (b.shape) {
                    .tween => if (b.dur == null) .step else .tween,
                    else => .oscillation,
                };
                const ease: Ease = switch (b.shape) {
                    .tween => |tw| tw.ease,
                    else => .linear,
                };
                try m.push(a, .{ .start = resolve(clip, b.at), .dur = b.dur orelse 0, .kind = kind, .ease = ease }, .{
                    .item = .{ .block = .{ .track = @intCast(ti), .block = @intCast(bi) } },
                    .row = @intCast(m.rows.items.len),
                    .mark = b.at.mark,
                    .mark_t = resolve(clip, .{ .mark = b.at.mark }),
                    .block = b,
                });
            }
            const target: []const u8 = if (track.target == .material) try std.fmt.allocPrint(a, "material.{s}", .{track.param}) else @tagName(track.target);
            const label = try std.fmt.allocPrint(a, "{s} {s}", .{ if (track.node.len == 0) "root" else track.node, target });
            try m.rows.append(a, .{ .kind = .track, .label = label, .track = @intCast(ti), .node = track.node, .target = target, .first = first, .count = @intCast(m.bars.items.len - first) });
        }
        for (clip.uses, 0..) |u, ui_| {
            const first: u32 = @intCast(m.bars.items.len);
            const used_len: f32 = if (m.clipNamed(u.clip)) |ci| doc.clips[ci].length else try libraryLength(a, u.clip) orelse 0.1;
            const rows_n: f32 = @floatFromInt(@max(u.on.len, 1));
            try m.push(a, .{ .start = resolve(clip, u.at), .dur = used_len + u.stagger * (rows_n - 1), .kind = .use }, .{
                .item = .{ .use = @intCast(ui_) },
                .row = @intCast(m.rows.items.len),
                .mark = u.at.mark,
                .mark_t = resolve(clip, .{ .mark = u.at.mark }),
                .use_clip = u.clip,
            });
            const on: []const u8 = if (u.on.len == 0) "" else u.on[0];
            const label = if (u.on.len > 1)
                try std.fmt.allocPrint(a, "use {s} on {s} +{d}", .{ u.clip, on, u.on.len - 1 })
            else
                try std.fmt.allocPrint(a, "use {s} on {s}", .{ u.clip, if (on.len == 0) "root" else on });
            try m.rows.append(a, .{ .kind = .use, .label = label, .first = first, .count = 1 });
        }
        if (clip.keys.len != 0) {
            const first: u32 = @intCast(m.bars.items.len);
            for (clip.keys, 0..) |k, ki| {
                try m.push(a, .{ .start = resolve(clip, k.at), .kind = .key }, .{
                    .item = .{ .key = @intCast(ki) },
                    .row = @intCast(m.rows.items.len),
                    .mark = k.at.mark,
                    .mark_t = resolve(clip, .{ .mark = k.at.mark }),
                    .event = k.event,
                });
            }
            try m.rows.append(a, .{ .kind = .keys, .label = "events", .first = first, .count = @intCast(m.bars.items.len - first) });
        }
        for (m.rows.items) |r| {
            try m.views.append(a, .{ .bars = m.bars.items[r.first..][0..r.count] });
            try m.labels.append(a, r.label);
            try m.row_sel.append(a, false);
        }
    }

    fn push(m: *Model, a: Allocator, bar: tlk.Bar, src: BarSrc) !void {
        var b = bar;
        b.tag = @intCast(m.bars.items.len);
        try m.bars.append(a, b);
        try m.srcs.append(a, src);
    }

    /// The bar of `item`, or null.
    pub fn barOf(m: *const Model, item: Item) ?u32 {
        for (m.srcs.items, 0..) |s, i| if (std.meta.eql(s.item, item)) return @intCast(i);
        return null;
    }

    /// The track row of node `node` and target spelled `target`.
    pub fn trackRow(m: *const Model, node: []const u8, target: []const u8) ?RowInfo {
        for (m.rows.items) |r| if (r.kind == .track and std.mem.eql(u8, r.node, node) and std.mem.eql(u8, r.target, target)) return r;
        return null;
    }
};

// ── values ──

/// Storage for a value `lerp` makes: a colour's text, a material vector's numbers.
pub const ValueBuf = struct {
    hex: [10]u8 = undefined,
    nums: [4]f32 = undefined,
};

/// A value of a block between `from` and `to` at `u` (0 to 1, already eased). Colours must be hex; a flag steps.
pub fn lerp(from: schema.ClipValue, to: schema.ClipValue, u: f32, buf: *ValueBuf) ?schema.ClipValue {
    return switch (to) {
        .number => |b| switch (from) {
            .number => |f| .{ .number = f + (b - f) * u },
            else => null,
        },
        .pair => |b| switch (from) {
            .pair => |f| .{ .pair = .{ f[0] + (b[0] - f[0]) * u, f[1] + (b[1] - f[1]) * u } },
            else => null,
        },
        .color => |b| switch (from) {
            .color => |f| blk: {
                const cf = parseHex(f) orelse break :blk null;
                const cb = parseHex(b) orelse break :blk null;
                var c: [4]u8 = undefined;
                for (0..4) |i| c[i] = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(cf[i])) + (@as(f32, @floatFromInt(cb[i])) - @as(f32, @floatFromInt(cf[i]))) * u), 0, 255));
                break :blk .{ .color = std.fmt.bufPrint(&buf.hex, "#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ c[0], c[1], c[2], c[3] }) catch unreachable };
            },
            else => null,
        },
        .boolean => if (u >= 1) to else from,
        .numbers => |b| switch (from) {
            .numbers => |f| blk: {
                if (f.len != b.len or b.len > buf.nums.len) break :blk null;
                for (f, b, buf.nums[0..b.len]) |x, y, *o| o.* = x + (y - x) * u;
                break :blk .{ .numbers = buf.nums[0..b.len] };
            },
            else => null,
        },
    };
}

fn parseHex(text: []const u8) ?[4]u8 {
    var s = text;
    if (s.len != 0 and s[0] == '#') s = s[1..];
    if (s.len != 6 and s.len != 8) return null;
    var c: [4]u8 = .{ 0, 0, 0, 255 };
    var i: usize = 0;
    while (i * 2 < s.len) : (i += 1) c[i] = std.fmt.parseInt(u8, s[i * 2 ..][0..2], 16) catch return null;
    return c;
}

/// The value a track starts from at rest: no offset, scale 1, no turn, white. Null for a property (it starts from the
/// node's own value, which only the runtime knows).
pub fn restValue(target: []const u8) ?schema.ClipValue {
    const t = std.meta.stringToEnum(schema.ClipTarget, target) orelse return null;
    return switch (t) {
        .offset => .{ .pair = .{ 0, 0 } },
        .offset_x, .offset_y, .rotation => .{ .number = 0 },
        .scale, .scale_x, .scale_y, .squash => .{ .number = 1 },
        .tint => .{ .color = "#FFFFFFFF" },
        else => null,
    };
}

/// The `from` a tween block starts from: its own, else the `to` of the tween before it on the track, else rest.
pub fn startValue(m: *const Model, row: RowInfo, bar: u32) ?schema.ClipValue {
    const b = m.srcs.items[bar].block orelse return null;
    if (b.shape == .tween) if (b.shape.tween.from) |f| return f;
    const start = m.bars.items[bar].start;
    var best: ?schema.ClipValue = null;
    var best_t: f32 = -1;
    for (m.srcs.items[row.first..][0..row.count], m.bars.items[row.first..][0..row.count]) |s, other| {
        const ob = s.block orelse continue;
        if (ob.shape != .tween or other.tag == bar) continue;
        if (other.start <= start and other.start > best_t) {
            best_t = other.start;
            best = ob.shape.tween.to;
        }
    }
    return best orelse restValue(row.target);
}

/// A duration as written: the millisecond it is meant to be, unless it is not a whole millisecond (a hand-written
/// sub-millisecond time), when it stays exact so the halves of a cut still meet.
fn tidy(d: f32) f32 {
    const r = round(d);
    return if (@abs(r - d) < 1e-5) r else d;
}

/// Block `b` of bar `bar` cut at `t` into two halves that meet exactly: the cut is rounded once, as the second half's
/// offset from the block's mark, and both durations come from it. The halves keep every other field. Null when the cut
/// is not strictly inside the block.
fn cutAt(m: *const Model, bar: u32, b: schema.ClipBlock, t: f32) ?[2]schema.ClipBlock {
    const dur = b.dur orelse return null;
    const start = m.bars.items[bar].start;
    const offset = round(b.at.offset + (t - start));
    var first_dur = tidy(offset - b.at.offset);
    const second_dur = tidy(b.at.offset + dur - offset);
    if (first_dur < min_dur / 2 or second_dur < min_dur / 2) return null;
    // A duration kept exact (a sub-millisecond start) must not end a float step past where the second half starts. Whole
    // milliseconds are written as a person would write touching blocks, which the bake takes as they are.
    if (first_dur != round(first_dur)) {
        const second_start = m.srcs.items[bar].mark_t + offset;
        while (start + first_dur > second_start) first_dur = std.math.nextAfter(f32, first_dur, 0);
    }
    var first = b;
    var second = b;
    first.dur = first_dur;
    second.at = .{ .mark = b.at.mark, .offset = offset };
    second.dur = second_dur;
    return .{ first, second };
}

/// The two halves of tween bar `bar` cut at `t` (strictly inside it): the first ends at the cut on the value there, the
/// second goes on from it to the old end. Both keep the ease, so an eased block changes shape at the cut, not its ends.
/// Null when `t` is not inside, the block follows a named curve (`.curve`: its halves would not), or the value at `t` is
/// not known (a block that starts from the node's own value).
pub fn split(m: *const Model, bar: u32, t: f32, buf: *ValueBuf) ?[2]schema.ClipBlock {
    const b = m.srcs.items[bar].block orelse return null;
    const dur = b.dur orelse return null;
    // An oscillation cut in two would start ringing again at the cut.
    if (b.shape != .tween) return null;
    const tw = b.shape.tween;
    if (tw.curve.len != 0) return null;
    var halves = cutAt(m, bar, b, t) orelse return null;
    const row = m.rows.items[m.srcs.items[bar].row];
    const from = startValue(m, row, bar) orelse return null;
    const mid = lerp(from, tw.to, ui.motion_bind.motion_module.evaluate(tw.ease, halves[0].dur.? / dur), buf) orelse return null;
    halves[0].shape.tween.to = mid;
    halves[1].shape.tween.from = mid;
    return halves;
}

/// What a recorded value does to a track at the playhead `t` (see `planKey`).
pub const KeyPlan = struct {
    /// Null: a new track.
    track: ?u32,
    replace: ?struct { block: u32, with: schema.ClipBlock } = null,
    insert: ?schema.ClipBlock = null,
};

/// Records `value` at `t` on the track of node `node` and target `target`, like setting a key:
/// - a tween that starts at `t` takes it as its `from`, one that ends there (or a step there) as its `to`;
/// - a tween that `t` lies inside is cut there, and the first half ends on the value;
/// - else a new tween runs from the end of the tween before it (or 0) to `t`, a step when that is no time at all;
/// - a track the clip does not have yet is added with that block.
/// A flag (`visible`) does not blend, so it is always a step at `t` (see `planFlag`).
pub fn planKey(m: *const Model, node: []const u8, target: []const u8, t: f32, value: schema.ClipValue) KeyPlan {
    const eps: f32 = 0.0005;
    if (value == .boolean) return planFlag(m, node, target, t, value);
    const row = m.trackRow(node, target) orelse return .{ .track = null, .insert = newKey(0, t, value) };
    var prev_end: f32 = 0;
    var i: u32 = row.first;
    while (i < row.first + row.count) : (i += 1) {
        const bar = m.bars.items[i];
        const src = m.srcs.items[i];
        const b = src.block orelse continue;
        if (b.shape != .tween) continue;
        const block = src.item.block.block;
        if (bar.kind == .step and @abs(bar.start - t) < eps) {
            var w = b;
            w.shape.tween.to = value;
            return .{ .track = row.track, .replace = .{ .block = block, .with = w } };
        }
        if (bar.kind != .tween) {
            if (bar.start <= t + eps) prev_end = @max(prev_end, bar.start);
            continue;
        }
        if (@abs(bar.start - t) < eps) {
            var w = b;
            w.shape.tween.from = value;
            return .{ .track = row.track, .replace = .{ .block = block, .with = w } };
        }
        if (@abs(bar.end() - t) < eps) {
            var w = b;
            w.shape.tween.to = value;
            return .{ .track = row.track, .replace = .{ .block = block, .with = w } };
        }
        if (t > bar.start and t < bar.end()) {
            if (cutAt(m, i, b, t)) |halves| {
                var first = halves[0];
                first.shape.tween.to = value;
                var second = halves[1];
                second.shape.tween.from = null;
                return .{ .track = row.track, .replace = .{ .block = block, .with = first }, .insert = second };
            }
            // Too near an edge to cut: key that edge, as a new tween here would overlap this one.
            var w = b;
            if (t - bar.start < bar.end() - t) w.shape.tween.from = value else w.shape.tween.to = value;
            return .{ .track = row.track, .replace = .{ .block = block, .with = w } };
        }
        if (bar.end() <= t + eps) prev_end = @max(prev_end, bar.end());
    }
    return .{ .track = row.track, .insert = newKey(prev_end, t, value) };
}

/// A flag keyed at `t`: the runtime shows a flag as on while its blended value is not zero, so a flag never blends. A
/// block that starts at `t` (a step or a tween) becomes a step to `value`; a tween that `t` lies inside ends at `t`, and
/// the step follows it; else a step is added.
fn planFlag(m: *const Model, node: []const u8, target: []const u8, t: f32, value: schema.ClipValue) KeyPlan {
    const eps: f32 = 0.0005;
    const step: schema.ClipBlock = .{ .at = .{ .offset = round(t) }, .shape = .{ .tween = .{ .to = value } } };
    const row = m.trackRow(node, target) orelse return .{ .track = null, .insert = step };
    var i: u32 = row.first;
    while (i < row.first + row.count) : (i += 1) {
        const bar = m.bars.items[i];
        const b = m.srcs.items[i].block orelse continue;
        if (b.shape != .tween) continue;
        const block = m.srcs.items[i].item.block.block;
        const inside = bar.kind == .tween and t > bar.start and t < bar.end();
        if (inside) if (cutAt(m, i, b, t)) |halves| {
            var at = step;
            at.at = halves[1].at;
            return .{ .track = row.track, .replace = .{ .block = block, .with = halves[0] }, .insert = at };
        };
        // Inside but too near an edge to cut: the key goes on that edge, as a step here would overlap the tween.
        if (@abs(bar.start - t) < eps or (inside and t - bar.start < bar.end() - t)) {
            var w = b;
            w.dur = null;
            w.shape.tween.from = null;
            w.shape.tween.to = value;
            return .{ .track = row.track, .replace = .{ .block = block, .with = w } };
        }
        if (inside) {
            // The step starts where the tween ends, nudged up when the float sums of the two disagree.
            var at = step;
            at.at = .{ .mark = b.at.mark, .offset = round(b.at.offset + b.dur.?) };
            if (m.srcs.items[i].mark_t + at.at.offset < bar.end()) at.at.offset = b.at.offset + b.dur.?;
            while (m.srcs.items[i].mark_t + at.at.offset < bar.end()) at.at.offset = std.math.nextAfter(f32, at.at.offset, std.math.inf(f32));
            return .{ .track = row.track, .insert = at };
        }
    }
    return .{ .track = row.track, .insert = step };
}

fn newKey(from: f32, t: f32, value: schema.ClipValue) schema.ClipBlock {
    const d = round(t - from);
    if (d < min_dur) return .{ .at = .{ .offset = round(t) }, .shape = .{ .tween = .{ .to = value } } };
    return .{ .at = .{ .offset = round(from) }, .dur = d, .shape = .{ .tween = .{ .to = value } } };
}

// ── edits ──

/// A move or a trim of one item.
pub const TimeEdit = struct { item: Item, at: schema.ClipTime, dur: zon_edit.Source.ClipDur = .keep };

/// One copied block: its track (node and target) and the block, its time relative to the first copied block.
pub const Copied = struct { node: []const u8, target: []const u8, block: schema.ClipBlock };

pub const Replace = struct { track: u32, block: u32, with: schema.ClipBlock };
pub const Insert = struct { track: u32, block: schema.ClipBlock };

/// Block writes on several tracks at once (a split, a paste, recorded keys). Every replace lands before any block is added,
/// and blocks are added at the end of their track, so the places they name stay right.
pub const Edits = struct {
    replaces: []const Replace = &.{},
    inserts: []const Insert = &.{},
    /// Blocks of tracks the clip does not have yet: the first of a node and target makes the track, the rest join it.
    fresh: []const Copied = &.{},
};

/// The edit the next commit writes. Its strings live in `Dock.pend_arena`.
pub const Pending = union(enum) {
    none,
    times: []const TimeEdit,
    field: struct { track: u32, block: u32, path: []const []const u8, value: ?[]const u8 },
    edits: Edits,
    delete: []const Item,
    mark: struct { name: []const u8, at: schema.ClipTime },
    clip_field: struct { name: []const u8, value: ?[]const u8 },
};

/// Writes `p` into `src` on clip `clip`.
pub fn apply(clip: []const u8, p: Pending, src: *zon_edit.Source) !void {
    switch (p) {
        .none => {},
        .times => |list| for (list) |te| try src.setClipTime(clip, te.item, te.at, te.dur),
        .field => |f| try src.setClipBlockField(clip, f.track, f.block, f.path, f.value),
        .edits => |ed| {
            for (ed.replaces) |r| try src.replaceClipBlock(clip, r.track, r.block, r.with);
            for (ed.inserts) |in| _ = try src.insertClipBlock(clip, in.track, in.block);
            // The first block of a node and target makes its track; the later ones join the track it made.
            const made = try src.gpa.alloc(u32, ed.fresh.len);
            defer src.gpa.free(made);
            for (ed.fresh, 0..) |c, i| {
                const same: ?usize = for (ed.fresh[0..i], 0..) |prev, j| {
                    if (std.mem.eql(u8, prev.node, c.node) and std.mem.eql(u8, prev.target, c.target)) break j;
                } else null;
                if (same) |j| {
                    made[i] = made[j];
                    _ = try src.insertClipBlock(clip, made[i], c.block);
                } else made[i] = try src.addClipTrack(clip, c.node, c.target, c.block);
            }
        },
        .delete => |items| for (items) |it| try src.removeClipItem(clip, it),
        .mark => |mk| try src.setClipMark(clip, mk.name, mk.at),
        .clip_field => |f| try src.setClipField(clip, f.name, f.value),
    }
}

/// Orders items for removal so every place stays right while the others go: blocks from the last track and the last block
/// down, then uses and keys from the last.
pub fn deleteOrder(items: []Item) void {
    std.mem.sort(Item, items, {}, struct {
        fn rank(it: Item) [3]u32 {
            return switch (it) {
                .block => |b| .{ 2, b.track, b.block },
                .use => |u| .{ 1, u, 0 },
                .key => |k| .{ 0, k, 0 },
            };
        }
        fn lt(_: void, l: Item, r: Item) bool {
            const a = rank(l);
            const b = rank(r);
            return std.mem.order(u32, &b, &a) == .lt;
        }
    }.lt);
}

/// The schema value of a recorded inspector edit on a clip target, relative where the target is (an offset or a turn adds
/// to the authored value). Null when the property has no clip target.
pub fn keyTarget(prop: schema.Property) ?[]const u8 {
    return switch (prop) {
        .x => "offset_x",
        .y => "offset_y",
        .rotation => "rotation",
        .alpha => "alpha",
        .visible => "visible",
        .fill_amount => "fill_amount",
        .tile_offset => "tile_offset",
        .w => "w",
        .h => "h",
        else => null,
    };
}

/// The model's own checks, run by `ui-editor --check`: marks resolve through chains, a split keeps the ends, and a recorded
/// key lands where `planKey` says.
pub fn selfCheck(gpa: Allocator) !void {
    var m = Model.init(gpa);
    defer m.deinit();
    try m.load(
        \\.{ .name = "A", .kind = .screen, .root = .{ .name = "Root", .children = .{ .{ .name = "Box" } } },
        \\  .clips = .{ .open = .{ .length = 2, .marks = .{ .land = 0.5, .after = .{ "land", 0.25 } },
        \\    .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 0.5, .from = -40, .to = 0 }, .{ .at = "after", .dur = 0.5, .to = 10, .ease = .in_quad } } } } } },
        \\}
    , "open");
    try std.testing.expectEqual(@as(usize, 1), m.rows.items.len);
    try std.testing.expectEqual(@as(f32, 0.75), m.bars.items[1].start);
    var buf: ValueBuf = .{};
    const halves = split(&m, 0, 0.25, &buf).?;
    try std.testing.expectEqual(@as(f32, -20), halves[0].shape.tween.to.number);
    try std.testing.expectEqual(@as(f32, 0.25), halves[1].at.offset);
    try std.testing.expectEqual(@as(f32, -20), halves[1].shape.tween.from.?.number);
    // The second block starts from the first one's `to`: its value at the cut is eased.
    const late = split(&m, 1, 1, &buf).?;
    try std.testing.expectEqualStrings("after", late[1].at.mark);
    try std.testing.expectEqual(@as(f32, 0.25), late[1].at.offset);
    try std.testing.expectEqual(@as(f32, 2.5), late[0].shape.tween.to.number);
    try std.testing.expect(split(&m, 0, 0.6, &buf) == null);
    // Keys: inside a block cuts it; at an end sets it; past every block adds one from the last end.
    const inside = planKey(&m, "Box", "offset_y", 0.2, .{ .number = 5 });
    try std.testing.expectEqual(@as(f32, 0.2), inside.replace.?.with.dur.?);
    try std.testing.expectEqual(@as(f32, 0.3), inside.insert.?.dur.?);
    const at_end = planKey(&m, "Box", "offset_y", 0.5, .{ .number = 5 });
    try std.testing.expect(at_end.insert == null and at_end.replace.?.with.shape.tween.to.number == 5);
    // Within half the shortest block of an edge, a key sets that edge: a cut there would leave too short a half.
    const near_end = planKey(&m, "Box", "offset_y", 0.497, .{ .number = 5 });
    try std.testing.expect(near_end.insert == null and near_end.replace.?.block == 0 and near_end.replace.?.with.dur.? == 0.5);
    try std.testing.expect(near_end.replace.?.with.shape.tween.to.number == 5 and near_end.replace.?.with.shape.tween.from.?.number == -40);
    const near_start = planKey(&m, "Box", "offset_y", 0.753, .{ .number = 5 });
    try std.testing.expect(near_start.insert == null and near_start.replace.?.block == 1 and near_start.replace.?.with.shape.tween.from.?.number == 5);
    try std.testing.expect(near_start.replace.?.with.shape.tween.to.number == 10);
    const after = planKey(&m, "Box", "offset_y", 1.5, .{ .number = 5 });
    try std.testing.expectEqual(@as(f32, 1.25), after.insert.?.at.offset);
    try std.testing.expectEqual(@as(f32, 0.25), after.insert.?.dur.?);
    const fresh = planKey(&m, "Box", "alpha", 0, .{ .number = 5 });
    try std.testing.expect(fresh.track == null and fresh.insert.?.dur == null);
    try std.testing.expect(!std.math.signbit(round(-0.0001)));
    try std.testing.expectEqual(@as(f32, 5), clampTo(5, 2, 1));

    try m.load(more_check, "b");
    // A material parameter is a row of its own, spelled as the reader takes it.
    try std.testing.expectEqual(@as(usize, 5), m.rows.items.len);
    try std.testing.expectEqualStrings("Box material.amount", m.rows.items[3].label);
    try std.testing.expect(m.trackRow("Box", "material.amount").?.track == 3 and m.trackRow("Box", "material.color").?.track == 4);
    // A cut is rounded once: a block at a sub-millisecond time splits into halves that meet and do not overlap.
    const sub = split(&m, 0, 0.25, &buf).?;
    try std.testing.expectEqual(@as(f32, 0.25), sub[1].at.offset);
    try std.testing.expect(sub[0].at.offset + sub[0].dur.? <= sub[1].at.offset);
    try std.testing.expect(@abs(sub[0].dur.? + sub[1].dur.? - 0.5) < 1e-5);
    const sub_key = planKey(&m, "Box", "alpha", 0.25, .{ .number = 50 });
    try std.testing.expect(sub_key.replace.?.with.at.offset + sub_key.replace.?.with.dur.? <= sub_key.insert.?.at.offset);
    // A block on a named curve is not cut; a material vector is.
    try std.testing.expect(split(&m, 1, 0.5, &buf) == null);
    const vec = split(&m, m.trackRow("Box", "material.color").?.first, 0.5, &buf).?;
    try std.testing.expectEqual(@as(f32, 0.5), vec[0].shape.tween.to.numbers[1]);
    // A flag is always a step: on a step it sets it, inside a tween it ends the tween there, else it adds one.
    const on_step = planKey(&m, "Box", "visible", 0.5, .{ .boolean = true });
    try std.testing.expect(on_step.insert == null and on_step.replace.?.block == 0 and on_step.replace.?.with.dur == null and on_step.replace.?.with.shape.tween.to.boolean);
    const in_tween = planKey(&m, "Box", "visible", 1.25, .{ .boolean = false });
    try std.testing.expect(in_tween.replace.?.block == 1 and in_tween.replace.?.with.dur.? == 0.25);
    try std.testing.expect(in_tween.insert.?.dur == null and in_tween.insert.?.at.offset == 1.25 and !in_tween.insert.?.shape.tween.to.boolean);
    const flag_near_start = planKey(&m, "Box", "visible", 1.003, .{ .boolean = false });
    try std.testing.expect(flag_near_start.insert == null and flag_near_start.replace.?.block == 1 and flag_near_start.replace.?.with.dur == null);
    const flag_near_end = planKey(&m, "Box", "visible", 1.497, .{ .boolean = false });
    try std.testing.expect(flag_near_end.replace == null and flag_near_end.insert.?.dur == null and flag_near_end.insert.?.at.offset == 1.5);
    const between = planKey(&m, "Box", "visible", 0.75, .{ .boolean = false });
    try std.testing.expect(between.replace == null and between.insert.?.dur == null and between.insert.?.at.offset == 0.75);
    const new_flag = planKey(&m, "", "visible", 0.3, .{ .boolean = false });
    try std.testing.expect(new_flag.track == null and new_flag.insert.?.dur == null and new_flag.insert.?.at.offset == 0.3);
    // Fresh tracks: the first block of a material parameter makes its track, the second joins it.
    var src = try zon_edit.Source.init(gpa, more_check);
    defer src.deinit();
    const step: schema.ClipBlock = .{ .at = .{ .offset = 0.5 }, .shape = .{ .tween = .{ .to = .{ .number = 1 } } } };
    var later = step;
    later.at.offset = 1;
    try apply("b", .{ .edits = .{ .fresh = &.{ .{ .node = "Box", .target = "material.soft", .block = step }, .{ .node = "Box", .target = "material.soft", .block = later } } } }, &src);
    try m.load(src.text(), "b");
    try std.testing.expectEqual(@as(u32, 2), m.trackRow("Box", "material.soft").?.count);
}

const more_check =
    \\.{ .name = "A", .kind = .screen, .root = .{ .name = "Root", .children = .{ .{ .name = "Box", .sprite = .{ .tex = "w.png" }, .material = "shine" } } },
    \\  .materials = .{ .shine = .{ .shader = "glow" } },
    \\  .curves = .{ .bump = .{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } },
    \\  .clips = .{ .b = .{ .length = 2, .tracks = .{
    \\    .{ "Box", .alpha, .{.{ .at = 0.0004, .dur = 0.5, .from = 0, .to = 100 }} },
    \\    .{ "Box", .fill_amount, .{.{ .dur = 1, .from = 0, .to = 1, .curve = "bump" }} },
    \\    .{ "Box", .visible, .{ .{ .at = 0.5, .to = false }, .{ .at = 1, .dur = 0.5, .to = true } } },
    \\    .{ "Box", .@"material.amount", .{.{ .dur = 1, .to = 1 }} },
    \\    .{ "Box", .@"material.color", .{.{ .dur = 1, .from = .{ 0, 0, 0, 0 }, .to = .{ 1, 1, 1, 1 } }} },
    \\  } } },
    \\}
;

// ── the dock's state ──

/// What a press on the dock started.
pub const DragKind = enum { scrub, bars, mark, box };

/// One dragged item, as it was when the press came.
pub const Orig = struct { item: Item, bar: u32, start: f32, dur: f32 };

pub const max_drag = 128;

pub const Drag = struct {
    kind: DragKind,
    part: tlk.Part = .body,
    /// Where the press was, in the lanes' or the ruler's local pixels.
    x0: f32,
    y0: f32,
    x: f32 = 0,
    y: f32 = 0,
    moved: bool = false,
    origs: [max_drag]Orig = undefined,
    len: usize = 0,
    /// The snapped move in seconds, and the time it snapped to.
    delta: f32 = 0,
    snap: ?f32 = null,
    mark: usize = 0,
    /// A press with Shift adds to the selection and a click with it toggles.
    shift: bool = false,
    /// The bar pressed, when the press was on one.
    hit: ?u32 = null,
    /// A Shift press on a selected bar: a click (no move) takes it out of the selection.
    toggle_off: bool = false,
    /// A mark drag: the mark's time when pressed.
    mark_t0: f32 = 0,
};

/// The nodes of the dock.
pub const Ids = struct {
    root: Id,
    tabs: Id,
    clip_dd: Id,
    clip_pop: Id,
    speed_dd: Id,
    speed_pop: Id,
    play: Id,
    start: Id,
    loop: Id,
    rec: Id,
    split: Id,
    copy: Id,
    paste: Id,
    del: Id,
    time: Id,
    ruler: Id,
    lanes: Id,
    names: Id,
    grid: Id,
    curve: Id,
    ease_pop: Id,
    ease_list: Id,
};

/// What a row of the block grid edits.
pub const Field = enum { none, at, dur, from, to, ease, amount, hz, decay, fade, length, loop, open };

pub const Dock = struct {
    gpa: Allocator,
    ids: Ids = undefined,
    ruler: tlk.TimeRuler = undefined,
    names: tlk.TrackList = undefined,
    rows: tlk.KeyRows = undefined,
    model: Model,
    /// The shown clip's name, kept over reloads.
    clip_name: std.ArrayList(u8) = .empty,
    sel: std.ArrayList(Item) = .empty,
    playhead: f32 = 0,
    playing: bool = false,
    loop: bool = true,
    speed: u32 = 3,
    /// Record: an inspector or canvas edit keys the shown clip at the playhead.
    rec: bool = false,
    handle: ?ui.clip.Handle = null,
    drag: ?Drag = null,
    /// The last press was in the dock: Delete, Space, Ctrl+C, Ctrl+V and Ctrl+K go to it.
    focused: bool = false,
    clipboard: std.ArrayList(Copied) = .empty,
    clip_arena: std.heap.ArenaAllocator,
    pending: Pending = .none,
    pend_arena: std.heap.ArenaAllocator,
    props: std.ArrayList(kit.props.Prop) = .empty,
    fields: std.ArrayList(Field) = .empty,
    prop_arena: std.heap.ArenaAllocator,
    /// The ease curves of the picker rows and of the selected block, drawn once.
    ease_rects: [eases.len][64]ui.draw.RectFill = undefined,
    ease_len: [eases.len]usize = undefined,
    curve_rects: [64]ui.draw.RectFill = undefined,
    /// The ruler is fitted to the clip at the next draw (a new clip, a first show).
    fit: bool = true,

    pub fn init(gpa: Allocator) Dock {
        return .{ .gpa = gpa, .model = .init(gpa), .clip_arena = .init(gpa), .pend_arena = .init(gpa), .prop_arena = .init(gpa) };
    }

    pub fn deinit(d: *Dock) void {
        d.model.deinit();
        d.clip_name.deinit(d.gpa);
        d.sel.deinit(d.gpa);
        d.clipboard.deinit(d.gpa);
        d.clip_arena.deinit();
        d.pend_arena.deinit();
        d.props.deinit(d.gpa);
        d.fields.deinit(d.gpa);
        d.prop_arena.deinit();
    }

    pub fn drawEases(d: *Dock, box: ui.draw.Rect) void {
        for (eases, 0..) |ease, i| d.ease_len[i] = tlk.easeCurve(ease, box, .{ .r = 230, .g = 238, .b = 255, .a = 230 }, &d.ease_rects[i]);
    }

    pub fn easeIndex(ease: Ease) u32 {
        for (eases, 0..) |v, i| if (v == ease) return @intCast(i);
        return 0;
    }

    pub fn isSelected(d: *const Dock, item: Item) bool {
        for (d.sel.items) |s| if (std.meta.eql(s, item)) return true;
        return false;
    }

    pub fn select(d: *Dock, item: Item, on: bool) !void {
        const at = for (d.sel.items, 0..) |s, i| {
            if (std.meta.eql(s, item)) break i;
        } else null;
        if (on and at == null) try d.sel.append(d.gpa, item);
        if (!on) if (at) |i| {
            _ = d.sel.swapRemove(i);
        };
    }

    /// Marks the selected bars and rows in the model, and drops selected items the model no longer has.
    pub fn markSelection(d: *Dock) void {
        var i: usize = 0;
        while (i < d.sel.items.len) {
            if (d.model.barOf(d.sel.items[i]) == null) _ = d.sel.swapRemove(i) else i += 1;
        }
        for (d.model.row_sel.items) |*r| r.* = false;
        for (d.model.bars.items, d.model.srcs.items) |*b, s| {
            b.selected = d.isSelected(s.item);
            if (b.selected) d.model.row_sel.items[s.row] = true;
        }
        for (d.model.views.items, d.model.row_sel.items) |*v, on| v.selected = on;
    }

    pub fn speedValue(d: *const Dock) f32 {
        return speeds[@min(d.speed, speeds.len - 1)];
    }

    /// Starts a pending edit, with a fresh arena for its strings.
    pub fn begin(d: *Dock) Allocator {
        _ = d.pend_arena.reset(.retain_capacity);
        d.pending = .none;
        return d.pend_arena.allocator();
    }

    /// `Change.custom` calls this with the file's source.
    pub fn applyPending(ctx: *anyopaque, src: *zon_edit.Source) anyerror!void {
        const d: *Dock = @ptrCast(@alignCast(ctx));
        try apply(d.clip_name.items, d.pending, src);
    }

    /// The snap candidates of a move: marks, the playhead, the clip's ends and the bars not being moved.
    pub fn candidates(d: *const Dock, out: []f32) []f32 {
        var n: usize = 0;
        const put = struct {
            fn f(o: []f32, k: *usize, v: f32) void {
                if (k.* < o.len) {
                    o[k.*] = v;
                    k.* += 1;
                }
            }
        }.f;
        put(out, &n, 0);
        put(out, &n, d.model.length);
        put(out, &n, d.playhead);
        for (d.model.mark_times.items) |t| put(out, &n, t);
        for (d.model.bars.items) |b| {
            if (b.selected) continue;
            put(out, &n, b.start);
            if (b.dur > 0) put(out, &n, b.end());
        }
        return out[0..n];
    }
};
