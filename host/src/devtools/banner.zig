//! The failed-build banner (docs/dev-loop.md "What the game shows"): a red bar along the bottom of the window with the
//! failed build's number and its first error, drawn from the watcher's status file while the last build failed. It is
//! plain overlay quads like the profiler's, so it needs no dev panel, takes no input and allocates nothing: the quads
//! live in a fixed buffer and are rebuilt only when the status or the window size changes.
//!
//! The text is the profiler overlay's 3 x 5 bitmap font: letters (one case), digits and the ASCII punctuation a compiler
//! error uses (`_ ' " ( ) [ ] { } < > = , . : ; / \ + - ~ % ? ! @ * & # | ^`). It needs a build with the profiler (the
//! default in the dev profile).
const std = @import("std");
const host = @import("../../root.zig");
const gpu = host.gpu;
const draw = host.ui.draw;

/// Lines of error text the bar shows below its title; longer text ends in `...`.
const max_error_lines = 3;

const white: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const title_color: draw.Color = .{ .r = 255, .g = 214, .b = 120, .a = 255 };

/// The red bar that shows a failed dev build along the bottom of the window.
pub const Banner = struct {
    overlay: host.profiler.Overlay = .{},
    /// The two rectangles under the text: a bright edge and the red body.
    bars: [2]gpu.World = undefined,
    /// What the quads were built for; null until the first build.
    built: ?Key = null,

    const Key = struct { revision: u32, width: u32, height: u32 };

    /// The quads of the bar: the rectangles first, then the text over them. Draw both over the game.
    pub const Draw = struct {
        bars: []const gpu.World,
        text: []const gpu.World,
    };

    /// The banner for failed build `number` with `detail` (`file:line: message`), in a window of `size` pixels.
    /// `rebuilding` says the watcher is already building again. `revision` changes with the status, so an unchanged
    /// status and size reuse the quads of the last call. The result is valid until the next call.
    pub fn build(b: *Banner, number: u32, detail: []const u8, rebuilding: bool, revision: u32, size: [2]f32) ?Draw {
        if (!host.profiler.enabled or size[0] < 64 or size[1] < 64) return null;
        const key: Key = .{ .revision = revision, .width = @intFromFloat(size[0]), .height = @intFromFloat(size[1]) };
        if (b.built == null or !std.meta.eql(b.built.?, key)) {
            b.layout(number, detail, rebuilding, size);
            b.built = key;
        }
        return .{ .bars = &b.bars, .text = b.overlay.quads[0..b.overlay.len] };
    }

    fn layout(b: *Banner, number: u32, detail: []const u8, rebuilding: bool, size: [2]f32) void {
        const scale: f32 = std.math.clamp(@floor(size[0] / 540), 2, 4);
        const glyph_w = 4 * scale;
        const line_h = 6 * scale + 2 * scale;
        const pad = 2 * scale;
        const fit: usize = @intFromFloat(@max(1, @floor((size[0] - 2 * pad) / glyph_w)));

        var title_buf: [64]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, "BUILD {d} FAILED{s}", .{ number, if (rebuilding) " - REBUILDING" else " - FIX AND SAVE" }) catch "BUILD FAILED";
        const text = if (detail.len == 0) "NO ERROR DETAIL; SEE THE WATCHER" else detail;

        var lines: [max_error_lines][]const u8 = undefined;
        const wrapped = wrap(text, fit, &lines);
        const count = wrapped.count;
        const height = pad * 2 + line_h * @as(f32, @floatFromInt(1 + count));
        const y = size[1] - height;

        b.bars = .{
            .{ .solid = .{ .dst = .{ .x = 0, .y = y - scale, .w = size[0], .h = scale }, .tint = .{ .r = 255, .g = 90, .b = 70, .a = 245 } } },
            .{ .solid = .{ .dst = .{ .x = 0, .y = y, .w = size[0], .h = height }, .tint = .{ .r = 120, .g = 24, .b = 24, .a = 242 } } },
        };
        b.overlay.len = 0;
        _ = b.overlay.text(pad, y + pad, scale, title, title_color);
        for (lines[0..count], 0..) |line, i| {
            const ly = y + pad + line_h * @as(f32, @floatFromInt(i + 1));
            const w = b.overlay.text(pad, ly, scale, line, white);
            if (wrapped.cut and i + 1 == count) _ = b.overlay.text(pad + w, ly, scale, "...", white);
        }
    }

    const Lines = struct { count: usize, cut: bool };

    /// Splits `text` into at most `out.len` lines of `fit` bytes, breaking at the last space when one is near the end of
    /// the line. When text is left over, `cut` is set and the last line leaves room for `...`.
    fn wrap(text: []const u8, fit: usize, out: [][]const u8) Lines {
        var rest = text;
        var n: usize = 0;
        while (rest.len != 0 and n < out.len) : (n += 1) {
            if (rest.len <= fit) {
                out[n] = rest;
                return .{ .count = n + 1, .cut = false };
            }
            var cut = fit;
            if (std.mem.lastIndexOfScalar(u8, rest[0..fit], ' ')) |space| {
                if (space > fit * 2 / 3) cut = space;
            }
            out[n] = rest[0..cut];
            rest = std.mem.trimStart(u8, rest[cut..], " ");
        }
        if (rest.len == 0) return .{ .count = n, .cut = false };
        out[n - 1] = out[n - 1][0..@min(out[n - 1].len, fit -| 3)];
        return .{ .count = n, .cut = true };
    }
};

test "devtools app banner wraps at spaces and cuts a long error" {
    var lines: [3][]const u8 = undefined;
    var r = Banner.wrap("short", 20, &lines);
    try std.testing.expectEqual(@as(usize, 1), r.count);
    try std.testing.expectEqualStrings("short", lines[0]);
    r = Banner.wrap("aaaa bbbb cccc", 9, &lines);
    try std.testing.expectEqual(@as(usize, 2), r.count);
    try std.testing.expectEqualStrings("aaaa bbbb", lines[0]);
    try std.testing.expectEqualStrings("cccc", lines[1]);
    try std.testing.expect(!r.cut);
    const long: [100]u8 = @splat('x');
    r = Banner.wrap(&long, 10, &lines);
    try std.testing.expectEqual(@as(usize, 3), r.count);
    try std.testing.expect(r.cut);
    try std.testing.expectEqual(@as(usize, 7), lines[2].len);
}

test "devtools app banner rebuilds its quads only when the status or the size changes" {
    if (!host.profiler.enabled) return error.SkipZigTest;
    var b: Banner = .{};
    const first = b.build(12, "src/game.zig:41: use of undeclared identifier", false, 1, .{ 1080, 1920 }).?;
    try std.testing.expect(first.text.len != 0);
    const len = first.text.len;
    // Same key: the quads are not rebuilt, so a poked buffer survives.
    b.overlay.quads[0] = .{ .solid = .{ .dst = .{ .x = 7, .y = 7, .w = 1, .h = 1 }, .tint = white } };
    try std.testing.expectEqual(len, b.build(12, "ignored", false, 1, .{ 1080, 1920 }).?.text.len);
    try std.testing.expectEqual(@as(f32, 7), b.overlay.quads[0].solid.dst.x);
    // A new revision or size lays out again.
    _ = b.build(12, "src/game.zig:41: use of undeclared identifier", true, 2, .{ 1080, 1920 });
    try std.testing.expect(b.overlay.quads[0].solid.dst.x != 7);
    try std.testing.expect(b.build(12, "x", false, 3, .{ 8, 8 }) == null);
}
