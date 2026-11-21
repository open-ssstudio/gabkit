//! Scroll-to-caret and multi-line text input, on the `Edit` screen of testdata/Edit.ui.zon (canvas 240 x 200, one pixel
//! per canvas pixel). Positions come from `caretRect` and from the input's own stops, never from hard-coded font metrics.
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const controls = @import("gk_ui_controls");
const TextInput = controls.TextInput;
const caret = ui.text_api.caret;
const t = std.testing;

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    project: ui.Project,
    engine: shaped.Engine,
    screen: ui.Screen,
    bars: [3]ui.host.Id = undefined,

    fn init(rig: *Rig, a: std.mem.Allocator) !void {
        rig.arena = .init(a);
        errdefer rig.arena.deinit();
        var diag: std.zon.parse.Diagnostics = undefined;
        const catalog = try ui.fonts.Catalog.parse(.{
            .gpa = a,
            .arena = rig.arena.allocator(),
            .source = @embedFile("input.fonts.zon"),
            .diagnostics = &diag,
        });
        rig.project = try ui.Project.loadWithCatalog(a, @embedFile("input.uib"), catalog);
        errdefer rig.project.deinit();
        rig.engine = try catalog.createEngine(shaped, a, rig.project, shaped.bundled_assets, .{});
        errdefer rig.engine.deinit();
        rig.screen = try rig.project.create(a, "Edit", .{ .pixels = .{ 240, 200 }, .engine = rig.engine.apiEngine() });
        rig.bars = .{ rig.id("Notes/Sel1"), rig.id("Notes/Sel2"), rig.id("Notes/Sel3") };
    }

    fn deinit(rig: *Rig) void {
        rig.screen.deinit();
        rig.engine.deinit();
        rig.project.deinit();
        rig.arena.deinit();
    }

    fn id(rig: *Rig, path: []const u8) ui.host.Id {
        return rig.screen.runtime.find(path).?;
    }

    fn line(rig: *Rig) controls.text_input.Config {
        return .{
            .screen = &rig.screen,
            .value = rig.id("Line/Value"),
            .field = rig.id("Line"),
            .caret = rig.id("Line/Caret"),
            .selection = rig.id("Line/Selection"),
            .preedit = rig.id("Line/Underline"),
            .capacity = 96,
            .preedit_capacity = 24,
        };
    }

    fn notes(rig: *Rig) controls.text_input.Config {
        return .{
            .screen = &rig.screen,
            .value = rig.id("Notes/Value"),
            .field = rig.id("Notes"),
            .caret = rig.id("Notes/Caret"),
            .selection = rig.id("Notes/Sel0"),
            .selection_more = &rig.bars,
            .preedit = rig.id("Notes/Underline"),
            .capacity = 160,
            .preedit_capacity = 24,
            .multiline = true,
        };
    }

    fn canvasRect(rig: *Rig, path: []const u8) !ui.draw.Rect {
        return (try rig.screen.read(rig.id(path))).rect;
    }

    fn visible(rig: *Rig, path: []const u8) bool {
        return rig.screen.runtime.readNode(rig.id(path)).?.p.visible;
    }

    fn offset(rig: *Rig, path: []const u8) [2]f32 {
        return rig.screen.runtime.readNode(rig.id(path)).?.position_offset;
    }

    fn lineHeight(rig: *Rig) !f32 {
        const api = rig.engine.apiEngine();
        const layout = try api.layout(&.{ .style = try api.style("body"), .text = "x", .max_width = null });
        defer api.release(layout.id);
        return layout.metrics.h;
    }

    fn width(rig: *Rig, bytes: []const u8) !f32 {
        const api = rig.engine.apiEngine();
        const layout = try api.layout(&.{ .style = try api.style("body"), .text = bytes, .max_width = null });
        defer api.release(layout.id);
        return layout.metrics.w;
    }
};

fn type_(input: *TextInput, bytes: []const u8) !void {
    input.insertText(bytes);
    try input.step(0);
}

fn press(input: *TextInput, k: controls.Key, mods: controls.Mods) !void {
    try t.expect(input.key(k, mods));
    try input.step(0);
}

fn stopsOf(input: *const TextInput) []const caret.Stop {
    return input.stops[0..input.stop_count];
}

fn lineOfCaret(input: *const TextInput) u32 {
    const stops = stopsOf(input);
    return stops[caret.indexOfByte(stops, input.view.caret)].line;
}

fn lineCount(input: *const TextInput) u32 {
    const stops = stopsOf(input);
    return stops[stops.len - 1].line + 1;
}

const ctrl: controls.Mods = .{ .ctrl = true };

// ── single-line scrolling ───────────────────────────────────────────────────────────────────

test "typing past the edge scrolls the text so the caret stays inside the field" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "short");
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectEqual([2]f32{ 0, 0 }, rig.offset("Line/Value"));

    var last_scroll: f32 = 0;
    for ("and a much longer line of text") |ch| {
        try type_(&input, &.{ch});
        const pos = try input.caretRect();
        try t.expect(pos.x >= 10 and pos.x + pos.w <= 110);
        try t.expect(input.scroll[0] >= last_scroll);
        last_scroll = input.scroll[0];
    }
    try t.expect(input.scroll[0] > 50);
    // Paint only: the value node's layout rect is where it was and its offset is the scroll.
    try t.expectEqual([2]f32{ -input.scroll[0], 0 }, rig.offset("Line/Value"));
    try t.expectEqual(10 - input.scroll[0], (try rig.canvasRect("Line/Value")).x);
    // The caret node sits on the caret rectangle.
    const at = try input.caretRect();
    try t.expectApproxEqAbs(at.x, (try rig.canvasRect("Line/Caret")).x, 1.5);
    // The caret node (2 px) ends flush with the field's edge.
    try t.expectApproxEqAbs(@as(f32, 110 - 2), at.x, 1.2);
}

test "Home and End scroll to the ends and deleting back removes the gap" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    const long = "and a much longer line of text";
    try type_(&input, long);
    const end_scroll = input.scroll[0];
    try t.expect(end_scroll > 0);

    try press(&input, .home, .{});
    var at = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 10), at.x, 0.01);
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try press(&input, .end, .{});
    try t.expectEqual(end_scroll, input.scroll[0]);

    // Delete from the end: the text stays flush with the right edge until it fits, then there is no scroll.
    var steps: usize = 0;
    while (try rig.width(input.value()) > 100) : (steps += 1) {
        try press(&input, .backspace, .{});
        at = try input.caretRect();
        if (try rig.width(input.value()) > 100) try t.expectApproxEqAbs(@as(f32, 110 - 2), at.x, 1.2);
    }
    try t.expect(steps > 3);
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectEqual([2]f32{ 0, 0 }, rig.offset("Line/Value"));
    at = try input.caretRect();
    try t.expectApproxEqAbs(10 + try rig.width(input.value()), at.x, 0.01);
}

test "moving within the visible text does not scroll and moving past it does" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "and a much longer line of text");
    const end_scroll = input.scroll[0];
    for (0..4) |_| try press(&input, .left, .{});
    try t.expectEqual(end_scroll, input.scroll[0]);
    for (0..20) |_| {
        try press(&input, .left, .{});
        const at = try input.caretRect();
        try t.expect(at.x >= 10 and at.x <= 110);
    }
    try t.expect(input.scroll[0] < end_scroll);
    // Ctrl+Home style jump back: the scroll follows the caret to the start.
    try press(&input, .home, .{ .shift = true });
    try t.expect(input.scroll[0] <= 0);
}

test "selection, composition and taps follow the scrolled text" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    const long = "and a much longer line of text";
    try type_(&input, long);
    const scroll = input.scroll[0];
    try t.expect(scroll > 0);

    // Selecting the last word: the bar lies under it, in the scrolled place.
    for (0..4) |_| try press(&input, .left, .{ .shift = true });
    const bar = try rig.canvasRect("Line/Selection");
    try t.expect(rig.visible("Line/Selection"));
    const tail = long[long.len - 4 ..];
    try t.expectApproxEqAbs(try rig.width(tail), bar.w, 1);
    try t.expectApproxEqAbs(10 + try rig.width(long) - try rig.width(tail) - scroll, bar.x, 1);

    // The preedit underline sits under the composition at the caret.
    try press(&input, .end, .{});
    input.editing("にほ", 2);
    try input.step(0);
    const under = try rig.canvasRect("Line/Underline");
    const caret_at = try input.caretRect();
    try t.expect(rig.visible("Line/Underline"));
    try t.expect(under.x + under.w <= 110 + 0.5 and under.x >= 10 - 0.5);
    try t.expectApproxEqAbs(caret_at.x, under.x + under.w, 1);
    input.editing("", 0);
    try input.step(0);

    // A tap puts the caret under the point, through the scroll.
    input.setFocus(false);
    const target: f32 = 60;
    try t.expect(try input.tap(target, 20));
    try t.expect(input.isFocused());
    const placed = try input.caretRect();
    try t.expect(@abs(placed.x - target) < 12);
    try t.expect(input.editor.caret < long.len);
    // A tap outside the field misses even though the scrolled text extends past it.
    try t.expect(!try input.tap(115, 20));
    try t.expect(!try input.tap(5, 20));
}

test "a field that is the value node is hit in its parent's space while scrolled" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, .{ .screen = &rig.screen, .value = rig.id("Bare/Value"), .capacity = 96 });
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "and a much longer line of text");
    try t.expect(input.scroll[0] > 0);
    input.setFocus(false);
    try t.expect(!try input.tap(120, 20));
    try t.expect(!try input.tap(235, 20));
    try t.expect(try input.tap(132, 20));
    try t.expect(input.isFocused());
    try t.expect(input.editor.caret < input.value().len);
}

test "text without a clipping parent never scrolls" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, .{
        .screen = &rig.screen,
        .value = rig.id("Loose/Value"),
        .caret = rig.id("Loose/Caret"),
        .capacity = 96,
    });
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "and a much longer line of text");
    try t.expectEqual([2]f32{ 0, 0 }, input.scroll);
    try t.expectEqual([2]f32{ 0, 0 }, rig.offset("Loose/Value"));
}

test "right-to-left text scrolls to keep the caret inside the field" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    rig.screen.setLocale("ar", true, null);
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    try input.step(0);
    const empty = try input.caretRect();
    // The layout is mirrored: the field spans 130..230 and its right edge is the start edge.
    const area = try rig.canvasRect("Line");
    const left = area.x - 0.5;
    const right = area.x + area.w + 0.5;
    try t.expect(empty.x > area.x + area.w - 8);
    for ("1234567890 1234567890 1234567890") |ch| {
        try type_(&input, &.{ch});
        const pos = try input.caretRect();
        try t.expect(pos.x >= left and pos.x <= right);
    }
    try t.expect(input.scroll[0] != 0);
    try press(&input, .home, .{});
    var at = try input.caretRect();
    try t.expect(at.x >= left and at.x <= right);
    const home_scroll = input.scroll[0];
    try press(&input, .end, .{});
    at = try input.caretRect();
    try t.expect(at.x >= left and at.x <= right);
    try t.expect(input.scroll[0] != home_scroll);
    // The caret node follows the caret rectangle in the mirrored, scrolled layout.
    try t.expectApproxEqAbs(at.x, (try rig.canvasRect("Line/Caret")).x, 1.5);
    // Deleting down to a short text restores the plain placement.
    while (input.value().len > 3) try press(&input, .backspace, .{});
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectEqual([2]f32{ 0, 0 }, rig.offset("Line/Value"));
}

// ── multi-line ──────────────────────────────────────────────────────────────────────────────

test "init allows wrapping nodes only in multi-line mode and checks the bars and the mask" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var single = rig.notes();
    single.multiline = false;
    try t.expectError(error.ValueNodeWraps, TextInput.init(t.allocator, single));
    var masked = rig.notes();
    masked.mask = 0x2022;
    try t.expectError(error.MaskedMultiline, TextInput.init(t.allocator, masked));
    var many = rig.notes();
    var pool: [controls.text_input.max_selection_bars + 1]ui.host.Id = undefined;
    @memset(&pool, rig.id("Notes/Sel1"));
    many.selection_more = &pool;
    try t.expectError(error.TooManySelectionBars, TextInput.init(t.allocator, many));
    var input = try TextInput.init(t.allocator, rig.notes());
    input.deinit();
}

test "Enter inserts a line break and Ctrl+Enter submits, or the other way round" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "ab");
    try press(&input, .enter, .{});
    try type_(&input, "cd");
    try t.expectEqualStrings("ab\ncd", input.value());
    try t.expectEqual(@as(?controls.text_input.Event, .changed), input.poll());
    try t.expectEqual(@as(?controls.text_input.Event, null), input.poll());
    try press(&input, .enter, ctrl);
    try t.expectEqual(@as(?controls.text_input.Event, .submitted), input.poll());
    try t.expectEqualStrings("ab\ncd", input.value());
    try t.expectEqual(@as(u32, 2), lineCount(&input));

    var cfg = rig.notes();
    cfg.submit_on_enter = true;
    var other = try TextInput.init(t.allocator, cfg);
    defer other.deinit();
    other.setFocus(true);
    try type_(&other, "x");
    try press(&other, .enter, .{});
    try t.expectEqual(@as(?controls.text_input.Event, .changed), other.poll());
    try t.expectEqual(@as(?controls.text_input.Event, .submitted), other.poll());
    try press(&other, .enter, .{ .shift = true });
    try t.expectEqualStrings("x\n", other.value());
    try t.expectEqual(@as(u32, 2), lineCount(&other));
}

test "Up and Down move by visual line and keep the preferred x across short lines" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("aaaa aaaa\nb\naaaa aaaa");
    try input.step(0);
    try t.expectEqual(@as(u32, 3), lineCount(&input));
    try press(&input, .home, ctrl);
    try t.expectEqual(@as(usize, 0), input.view.caret);
    for (0..6) |_| try press(&input, .right, .{});
    const x0 = (try input.caretRect()).x;
    try t.expectEqual(@as(u32, 0), lineOfCaret(&input));

    try press(&input, .down, .{});
    try t.expectEqual(@as(u32, 1), lineOfCaret(&input));
    // The short line: the caret lands at its end (after "b", before the break).
    try t.expectEqual(@as(usize, 11), input.view.caret);
    try press(&input, .down, .{});
    try t.expectEqual(@as(u32, 2), lineOfCaret(&input));
    try t.expect(@abs((try input.caretRect()).x - x0) < 12);
    try press(&input, .up, .{});
    try press(&input, .up, .{});
    try t.expectEqual(@as(u32, 0), lineOfCaret(&input));
    try t.expect(@abs((try input.caretRect()).x - x0) < 12);

    // Any other key forgets the preferred x.
    try press(&input, .down, .{});
    try press(&input, .left, .{});
    try press(&input, .down, .{});
    try t.expectEqual(@as(u32, 2), lineOfCaret(&input));
    try t.expect(@abs((try input.caretRect()).x - x0) > 20);

    // Past the last line goes to the end, before the first to the start.
    try press(&input, .down, .{});
    try t.expectEqual(input.value().len, input.view.caret);
    try press(&input, .up, .{});
    try press(&input, .up, .{});
    try press(&input, .up, .{});
    try t.expectEqual(@as(usize, 0), input.view.caret);

    // Shift extends the selection across the lines.
    try press(&input, .down, .{ .shift = true });
    try press(&input, .down, .{ .shift = true });
    try t.expectEqual(@as(usize, 0), input.editor.selection().start);
    try t.expect(input.editor.selection().end > 11);
}

test "Up and Down cross wrapped lines like hard ones" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("aaaa aaaa aaaa aaaa aaaa aaaa");
    try input.step(0);
    const lines = lineCount(&input);
    try t.expect(lines >= 3);
    try press(&input, .home, ctrl);
    for (1..lines) |k| {
        try press(&input, .down, .{});
        try t.expectEqual(@as(u32, @intCast(k)), lineOfCaret(&input));
    }
    for (1..lines) |_| try press(&input, .up, .{});
    try t.expectEqual(@as(u32, 0), lineOfCaret(&input));
}

test "Home and End go to the visual line's edges and Ctrl moves to the text's" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("aaaa aaaa\nb\naaaa aaaa");
    try input.step(0);
    try press(&input, .home, ctrl);
    try press(&input, .down, .{});
    try press(&input, .down, .{});
    try press(&input, .right, .{});
    try press(&input, .home, .{});
    try t.expectEqual(@as(usize, 12), input.view.caret);
    try press(&input, .end, .{});
    try t.expectEqual(input.value().len, input.view.caret);
    try press(&input, .up, .{});
    try press(&input, .home, .{});
    try t.expectEqual(@as(usize, 10), input.view.caret);
    try press(&input, .end, .{});
    try t.expectEqual(@as(usize, 11), input.view.caret);
    try press(&input, .up, .{});
    try press(&input, .end, .{});
    try t.expectEqual(@as(usize, 9), input.view.caret);
    try press(&input, .end, ctrl);
    try t.expectEqual(input.value().len, input.view.caret);
    try press(&input, .home, .{ .ctrl = true, .shift = true });
    try t.expectEqual(@as(usize, 0), input.editor.selection().start);
    try t.expectEqual(input.value().len, input.editor.selection().end);

    // A wrapped line ends before its hanging space; the next one starts at its first letter.
    input.setValue("aaaa aaaa aaaa");
    try input.step(0);
    try t.expectEqual(@as(u32, 2), lineCount(&input));
    try press(&input, .home, ctrl);
    try press(&input, .end, .{});
    try t.expectEqual(@as(usize, 9), input.view.caret);
    try t.expectEqual(@as(u32, 0), lineOfCaret(&input));
    try press(&input, .right, .{});
    try press(&input, .right, .{});
    try t.expectEqual(@as(u32, 1), lineOfCaret(&input));
    try press(&input, .home, .{});
    try t.expectEqual(@as(usize, 10), input.view.caret);
    try press(&input, .end, .{});
    try t.expectEqual(@as(usize, 14), input.view.caret);
}

test "PageDown and PageUp move by the lines that fit and the view scrolls with the caret" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("1\n2\n3\n4\n5\n6\n7\n8");
    try input.step(0);
    try t.expectEqual(@as(u32, 8), lineCount(&input));
    // Setting the value puts the caret at the end: the last line is in view.
    var at = try input.caretRect();
    try t.expect(at.y >= 60 and at.y + at.h <= 120.5);
    try t.expect(input.scroll[1] > 0);
    try t.expectEqual([2]f32{ 0, -input.scroll[1] }, rig.offset("Notes/Value"));
    try press(&input, .home, ctrl);
    try t.expectEqual(@as(f32, 0), input.scroll[1]);
    const page: u32 = @intFromFloat(@floor(60 / try rig.lineHeight()));
    try t.expect(page >= 2);
    try press(&input, .page_down, .{});
    try t.expectEqual(page, lineOfCaret(&input));
    try press(&input, .page_down, .{});
    try t.expectEqual(@min(2 * page, 7), lineOfCaret(&input));
    at = try input.caretRect();
    try t.expect(at.y >= 60 - 0.5 and at.y + at.h <= 120.5);
    for (0..4) |_| try press(&input, .page_down, .{});
    try t.expectEqual(@as(u32, 7), lineOfCaret(&input));
    try press(&input, .page_down, .{});
    try t.expectEqual(input.value().len, input.view.caret);
    try press(&input, .page_up, .{});
    try t.expectEqual(@as(u32, 7 - page), lineOfCaret(&input));
    for (0..5) |_| try press(&input, .page_up, .{});
    try t.expectEqual(@as(u32, 0), lineOfCaret(&input));
    try t.expectEqual(@as(f32, 0), input.scroll[1]);
    try press(&input, .page_up, .{});
    try t.expectEqual(@as(usize, 0), input.view.caret);
}

test "a selection across lines has one bar per visible line and follows the scroll" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("aaaa aaaa\nb\naaaa aaaa");
    try press(&input, .select_all, .{});
    const lh = try rig.lineHeight();
    // The caret is on the last line, so the view has scrolled to show it; all three lines still overlap the view.
    try t.expect(input.scroll[1] > 0);
    const sel = [_][]const u8{ "Notes/Sel0", "Notes/Sel1", "Notes/Sel2" };
    const text_lines = [_][]const u8{ "aaaa aaaa", "b", "aaaa aaaa" };
    for (sel, text_lines, 0..) |path, line_text, k| {
        try t.expect(rig.visible(path));
        const bar = try rig.canvasRect(path);
        try t.expectApproxEqAbs(try rig.width(line_text), bar.w, 0.5);
        try t.expectApproxEqAbs(60 + lh * @as(f32, @floatFromInt(k)) - input.scroll[1], bar.y, 0.6);
        try t.expectApproxEqAbs(@as(f32, 10), bar.x, 0.6);
    }
    try t.expect(!rig.visible("Notes/Sel3"));

    // Narrowing the selection to the middle line hides the others.
    try press(&input, .home, ctrl);
    try press(&input, .down, .{});
    try press(&input, .home, .{});
    try press(&input, .end, .{ .shift = true });
    var shown: usize = 0;
    for ([_][]const u8{ "Notes/Sel0", "Notes/Sel1", "Notes/Sel2", "Notes/Sel3" }) |path| shown += @intFromBool(rig.visible(path));
    try t.expectEqual(@as(usize, 1), shown);
    try t.expectApproxEqAbs(try rig.width("b"), (try rig.canvasRect("Notes/Sel0")).w, 0.01);
}

test "taps land on the right line and column, and caretRect matches the stops" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setValue("aaaa aaaa\nb\naaaa aaaa");
    input.setFocus(true);
    try input.step(0);
    const lh = try rig.lineHeight();
    for ([_]bool{ true, false }) |scrolled| {
        if (scrolled) try press(&input, .end, ctrl) else try press(&input, .home, ctrl);
        const stops = stopsOf(&input);
        for (stops) |stop| {
            // The stop's own place, in drawable pixels, under the scroll.
            const x = 10 + stop.x - input.scroll[0];
            const y = 60 + stop.top - input.scroll[1];
            if (y < 60 or y + lh > 120.5) continue;
            try t.expect(try input.tap(x + 0.5, y + lh / 2));
            try t.expectEqual(@as(usize, stop.byte), input.editor.caret);
            const at = try input.caretRect();
            try t.expectApproxEqAbs(x, at.x, 0.01);
            try t.expectApproxEqAbs(y, at.y, 0.01);
            try t.expectApproxEqAbs(lh, at.h, 0.01);
        }
        // Below the last line the nearest stop of the last line wins.
        try t.expect(try input.tap(15, 119));
        try input.step(0);
        try t.expectEqual(@as(u32, 2), lineOfCaret(&input));
    }
}

test "a long line without wrapping scrolls both ways" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, .{
        .screen = &rig.screen,
        .value = rig.id("Code/Value"),
        .field = rig.id("Code"),
        .caret = rig.id("Code/Caret"),
        .capacity = 120,
        .multiline = true,
    });
    defer input.deinit();
    input.setFocus(true);
    input.setValue("short\nthis line is far too long for the box\na\nb\nc\nd");
    try input.step(0);
    try t.expect(input.scroll[1] > 0 and input.scroll[0] == 0);
    try press(&input, .home, ctrl);
    try press(&input, .down, .{});
    try press(&input, .end, .{});
    try t.expect(input.scroll[0] > 0);
    var at = try input.caretRect();
    try t.expect(at.x >= 130 and at.x <= 250 and at.y >= 130 and at.y + at.h <= 190.5);
    try press(&input, .down, .{});
    try press(&input, .home, .{});
    try t.expect(input.scroll[0] <= 0);
    at = try input.caretRect();
    try t.expect(at.x >= 130 and at.x <= 250);
}

test "limits and filters keep working with line breaks" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    const Drop = struct {
        fn digits(_: ?*anyopaque, cp: u21) ?u21 {
            return if (cp >= '0' and cp <= '9') null else cp;
        }
        fn upper(_: ?*anyopaque, cp: u21) ?u21 {
            return if (cp == '\n') null else if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
        }
    };
    var cfg = rig.notes();
    cfg.max_codepoints = 5;
    cfg.filter = .{ .map = Drop.digits };
    var input = try TextInput.init(t.allocator, cfg);
    defer input.deinit();
    input.setFocus(true);
    // Line breaks bypass the filter: digits go, `\n` stays, CR LF counts once, and the limit is in codepoints.
    input.insertText("a1\r\nb2\ncd\nef");
    try t.expectEqualStrings("a\nb\nc", input.value());
    try t.expectEqual(@as(usize, 5), input.editor.codepoints());
    input.insertText("x");
    try t.expectEqualStrings("a\nb\nc", input.value());
    input.setValue("p\r\nq\rr\u{85}s\u{2028}t");
    try t.expectEqualStrings("p\nq\nr", input.value()); // cut at five codepoints
    try t.expectEqual(@as(u32, 3), blk: {
        try input.step(0);
        break :blk lineCount(&input);
    });

    // `filter_newlines` shows `\n` to the filter, which may drop it.
    var cfg2 = rig.notes();
    cfg2.filter = .{ .map = Drop.upper };
    cfg2.filter_newlines = true;
    var strict = try TextInput.init(t.allocator, cfg2);
    defer strict.deinit();
    strict.setFocus(true);
    strict.insertText("ab\ncd");
    try t.expectEqualStrings("ABCD", strict.value());
    try press(&strict, .enter, .{});
    try t.expectEqualStrings("ABCD", strict.value());
    // Without it the same filter leaves `\n` alone.
    var cfg3 = rig.notes();
    cfg3.filter = .{ .map = Drop.upper };
    var loose = try TextInput.init(t.allocator, cfg3);
    defer loose.deinit();
    loose.setFocus(true);
    loose.insertText("ab\ncd");
    try t.expectEqualStrings("AB\nCD", loose.value());

    // The byte capacity still holds: 8 bytes, the 9th is refused.
    var cfg4 = rig.notes();
    cfg4.capacity = 8;
    var small = try TextInput.init(t.allocator, cfg4);
    defer small.deinit();
    small.setFocus(true);
    small.insertText("abcd\nefgh");
    try t.expectEqualStrings("abcd\nefg", small.value());

    // A single-line input still drops them.
    var one = try TextInput.init(t.allocator, rig.line());
    defer one.deinit();
    one.setFocus(true);
    one.insertText("a\nb\r\nc");
    try t.expectEqualStrings("abc", one.value());
    try press(&one, .enter, .{});
    try t.expectEqual(@as(?controls.text_input.Event, .changed), one.poll());
    try t.expectEqual(@as(?controls.text_input.Event, .submitted), one.poll());
    try t.expect(!one.key(.up, .{}) and !one.key(.page_down, .{}));
}

test "backspace and delete join lines and a trailing break makes an empty last line" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "ab");
    try press(&input, .enter, .{});
    try t.expectEqual(@as(u32, 2), lineCount(&input));
    try t.expectEqual(@as(u32, 1), lineOfCaret(&input));
    const at = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 10), at.x, 0.01);
    try t.expectApproxEqAbs(@as(f32, 60) + try rig.lineHeight(), at.y, 0.01);
    try press(&input, .backspace, .{});
    try t.expectEqualStrings("ab", input.value());
    try t.expectEqual(@as(u32, 1), lineCount(&input));
    try press(&input, .home, .{});
    try press(&input, .enter, .{});
    try press(&input, .left, .{});
    try press(&input, .delete, .{});
    try t.expectEqualStrings("ab", input.value());
}

test "warm frames of multi-line and scrolling edits allocate nothing" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    const a = counting.allocator();
    var rig: Rig = undefined;
    try rig.init(a);
    defer rig.deinit();
    var input = try TextInput.init(a, rig.notes());
    defer input.deinit();
    var line = try TextInput.init(a, rig.line());
    defer line.deinit();
    input.setFocus(true);
    line.setFocus(true);
    var before: usize = 0;
    for (0..12) |frame| {
        if (frame == 4) before = counting.allocated_bytes;
        input.setValue("aaaa aaaa\nb\naaaa aaaa\n1\n2\n3");
        _ = input.key(.home, ctrl);
        for ([_]controls.Key{ .down, .down, .end, .page_down, .up, .home, .page_up, .enter, .backspace, .right }) |k| {
            _ = input.key(k, .{ .shift = k == .down });
            try input.step(0.016);
        }
        _ = input.key(.select_all, .{});
        input.editing("にほ", 2);
        try input.step(0.016);
        _ = input.key(.escape, .{});
        input.insertText("xy");
        _ = try input.caretRect();
        _ = try input.tap(40, 90);
        line.setValue("");
        line.insertText("and a much longer line of text and more");
        _ = line.key(.home, .{ .shift = true });
        _ = line.key(.end, .{});
        try line.step(0.016);
        _ = try line.caretRect();
        _ = try line.tap(40, 20);
        _ = try rig.screen.frame();
    }
    try t.expectEqual(before, counting.allocated_bytes);
}

test "taps and the caret rectangle work through the paint transform of a scrolled field" {
    const transforms = [_]ui.tree.PaintTransform{ .{ .sx = -1 }, .{ .rotation = 90 }, .{ .sx = 1.5, .sy = 1.5, .dx = 7 } };
    for (transforms) |transform| {
        var rig: Rig = undefined;
        try rig.init(t.allocator);
        defer rig.deinit();
        var input = try TextInput.init(t.allocator, rig.line());
        defer input.deinit();
        input.setFocus(true);
        try type_(&input, "and a much longer line of text");
        try rig.screen.node(rig.id("Line")).setPaintTransform(transform);
        for (0..12) |_| try press(&input, .left, .{});
        const byte = input.editor.caret;
        const at = try input.caretRect();
        input.setFocus(false);
        try t.expect(try input.tap(at.x + at.w / 2, at.y + at.h / 2));
        try t.expectEqual(byte, input.editor.caret);
        try input.step(0);
        const again = try input.caretRect();
        try t.expectApproxEqAbs(at.x, again.x, 0.01);
        try t.expectApproxEqAbs(at.y, again.y, 0.01);
    }
}

// ── review fixes ────────────────────────────────────────────────────────────────────────────

test "hanging spaces of a wrapped line do not scroll the text sideways" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "aaaa bbbb");
    try type_(&input, &@as([30]u8, @splat(' ')));
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectEqual(@as(f32, 120), input.wrap_width);
    // Typing on: the new letter starts the next line, nothing is clipped on the left.
    try type_(&input, "c");
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectEqual([2]f32{ 0, -input.scroll[1] }, rig.offset("Notes/Value"));
    // Back on the first line, at its end: still no sideways scroll.
    try press(&input, .home, ctrl);
    try press(&input, .end, .{});
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    const at = try input.caretRect();
    try t.expect(at.x >= 10 and at.x <= 130);

    // Right-to-left: the hanging blanks lie on the other side.
    var rtl: Rig = undefined;
    try rtl.init(t.allocator);
    defer rtl.deinit();
    rtl.screen.setLocale("ar", true, null);
    var other = try TextInput.init(t.allocator, rtl.notes());
    defer other.deinit();
    other.setFocus(true);
    try type_(&other, "1111 2222");
    try type_(&other, &@as([30]u8, @splat(' ')));
    try t.expectEqual(@as(f32, 0), other.scroll[0]);
}

test "the scroll stops at the text's ends: Home leaves no margin gap and a fitting text has none" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.line());
    defer input.deinit();
    input.setFocus(true);
    try type_(&input, "and a much longer line of text");
    try press(&input, .home, .{});
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
    try t.expectApproxEqAbs(@as(f32, 10), (try input.caretRect()).x, 0.01);
    // At the end the caret node (2 px) fits inside the field.
    try press(&input, .end, .{});
    const at = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 110 - 2), at.x, 1);
    // One char short of fitting: still scrolled, but never by more than the text needs.
    while (try rig.width(input.value()) > 100) try press(&input, .backspace, .{});
    try press(&input, .home, .{});
    try t.expectEqual(@as(f32, 0), input.scroll[0]);
}

test "blank lines in a selection are highlighted" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("aa\n\n\nbb");
    try press(&input, .home, .{ .ctrl = true, .shift = true });
    try t.expectEqual(@as(f32, 0), input.scroll[1]);
    const space = (try rig.width("a a")) - (try rig.width("aa"));
    try t.expect(rig.visible("Notes/Sel0") and rig.visible("Notes/Sel1") and rig.visible("Notes/Sel2"));
    const lh = try rig.lineHeight();
    try t.expectApproxEqAbs(try rig.width("aa"), (try rig.canvasRect("Notes/Sel0")).w, 0.5);
    for ([_][]const u8{ "Notes/Sel1", "Notes/Sel2" }, 1..) |path, line| {
        const bar = try rig.canvasRect(path);
        try t.expectApproxEqAbs(space, bar.w, 0.5);
        try t.expectApproxEqAbs(60 + lh * @as(f32, @floatFromInt(line)), bar.y, 0.6);
    }
}

test "Ctrl+Backspace and Ctrl+Delete at a line break remove only the break" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.notes());
    defer input.deinit();
    input.setFocus(true);
    input.setValue("ab cd\nef gh");
    try press(&input, .home, ctrl);
    for (0..6) |_| try press(&input, .right, .{});
    try t.expectEqual(@as(usize, 6), input.editor.caret);
    try press(&input, .backspace, ctrl);
    try t.expectEqualStrings("ab cdef gh", input.value());
    input.setValue("ab cd\nef gh");
    try press(&input, .home, ctrl);
    for (0..5) |_| try press(&input, .right, .{});
    try press(&input, .delete, ctrl);
    try t.expectEqualStrings("ab cdef gh", input.value());
    // Elsewhere they still delete a word.
    try press(&input, .end, ctrl);
    try press(&input, .backspace, ctrl);
    try t.expectEqualStrings("ab cdef ", input.value());
    try press(&input, .home, ctrl);
    try press(&input, .delete, ctrl);
    try t.expectEqualStrings(" cdef ", input.value());
}
