const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const controls = @import("gk_ui_controls");
const TextInput = controls.TextInput;
const t = std.testing;

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    project: ui.Project,
    engine: shaped.Engine,
    screen: ui.Screen,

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
        rig.screen = try rig.project.create(a, "Input", .{ .pixels = .{ 240, 120 }, .engine = rig.engine.apiEngine() });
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

    fn config(rig: *Rig) controls.text_input.Config {
        return rig.configFor("Field/Value");
    }

    fn configFor(rig: *Rig, value: []const u8) controls.text_input.Config {
        return .{
            .screen = &rig.screen,
            .value = rig.id(value),
            .field = rig.id("Field"),
            .caret = rig.id("Field/Caret"),
            .selection = rig.id("Field/Selection"),
            .preedit = rig.id("Field/Underline"),
            .placeholder = rig.id("Field/Placeholder"),
            .capacity = 24,
            .preedit_capacity = 24,
        };
    }

    fn visible(rig: *Rig, path: []const u8) bool {
        return rig.screen.runtime.readNode(rig.id(path)).?.p.visible;
    }

    fn lit(rig: *Rig, path: []const u8) bool {
        const p = rig.screen.runtime.readNode(rig.id(path)).?.p;
        return p.visible and p.alpha != 0;
    }

    fn shown(rig: *Rig) []const u8 {
        return rig.screen.runtime.readNode(rig.id("Field/Value")).?.p.text.?.str.literal;
    }

    fn canvasRect(rig: *Rig, path: []const u8) !ui.draw.Rect {
        return (try rig.screen.read(rig.id(path))).rect;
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

test "typing, erasing, submitting and canceling are polled as events" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();

    input.insertText("ignored");
    try t.expectEqualStrings("", input.value());
    try t.expect(!input.key(.backspace, .{}));
    input.setFocus(true);
    try t.expect(input.wantsText());
    input.insertText("Tiếng");
    try t.expectEqual(@as(?controls.text_input.Event, .changed), input.poll());
    try t.expectEqual(@as(?controls.text_input.Event, null), input.poll());
    try input.step(0);
    try t.expectEqualStrings("Tiếng", rig.shown());
    try t.expect(input.key(.backspace, .{}));
    try t.expectEqualStrings("Tiến", input.value());
    try t.expectEqual(@as(?controls.text_input.Event, .changed), input.poll());
    try t.expect(input.key(.left, .{}));
    try t.expectEqual(@as(?controls.text_input.Event, null), input.poll());
    try t.expect(input.key(.delete, .{}));
    try t.expectEqualStrings("Tiế", input.value());
    _ = input.poll();
    try t.expect(input.key(.enter, .{}));
    try t.expectEqual(@as(?controls.text_input.Event, .submitted), input.poll());
    try t.expect(input.key(.escape, .{}));
    try t.expectEqual(@as(?controls.text_input.Event, .canceled), input.poll());
    try t.expectEqualStrings("Tiế", input.value());
    input.setFocus(false);
    try t.expect(!input.key(.select_all, .{}));
    input.setValue("Gab");
    try t.expectEqual(@as(?controls.text_input.Event, null), input.poll());
    try input.step(0);
    try t.expectEqualStrings("Gab", rig.shown());
}

test "the caret rectangle follows text, including trailing spaces, in device pixels" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    const empty = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 10), empty.x, 0.001);
    try t.expectApproxEqAbs(@as(f32, 10), empty.y, 0.001);
    try t.expect(empty.h > 10);
    input.insertText("ab");
    const ab = try input.caretRect();
    try t.expectApproxEqAbs(10 + try rig.width("ab"), ab.x, 0.01);
    input.insertText("  ");
    const spaced = try input.caretRect();
    try t.expect(spaced.x > ab.x + 4);
    const space = try rig.width("a b") - try rig.width("ab");
    try t.expectApproxEqAbs(10 + try rig.width("ab") + 2 * space, spaced.x, 0.5);
    // The authored caret node moves with it, rounded to a canvas pixel.
    try input.step(0);
    const offset = rig.screen.runtime.readNode(rig.id("Field/Caret")).?.position_offset;
    try t.expectEqual(@round(spaced.x - 10), offset[0]);
}

test "the caret blinks on a fixed clock and every edit restarts it" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    try input.step(0);
    try t.expect(!rig.lit("Field/Caret"));
    input.setFocus(true);
    try input.step(0);
    try t.expect(rig.lit("Field/Caret"));
    try input.step(0.4);
    try t.expect(rig.lit("Field/Caret"));
    try input.step(0.2);
    try t.expect(!rig.lit("Field/Caret"));
    try input.step(0.3);
    try t.expect(!rig.lit("Field/Caret"));
    try input.step(0.2);
    try t.expect(rig.lit("Field/Caret"));
    try input.step(0.55);
    try t.expect(!rig.lit("Field/Caret"));
    input.insertText("x");
    try input.step(0);
    try t.expect(rig.lit("Field/Caret"));
    input.setFocus(false);
    try input.step(0);
    try t.expect(!rig.lit("Field/Caret"));
}

test "the placeholder shows only while empty and unfocused" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    try input.step(0);
    try t.expect(rig.visible("Field/Placeholder"));
    input.setFocus(true);
    try input.step(0);
    try t.expect(!rig.visible("Field/Placeholder"));
    input.setFocus(false);
    try input.step(0);
    try t.expect(rig.visible("Field/Placeholder"));
    input.setFocus(true);
    input.insertText("a");
    input.setFocus(false);
    try input.step(0);
    try t.expect(!rig.visible("Field/Placeholder"));
}

test "a password field draws bullets and keeps the real text" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var cfg = rig.config();
    cfg.mask = 0x2022;
    var input = try TextInput.init(t.allocator, cfg);
    defer input.deinit();
    input.setFocus(true);
    input.insertText("abc");
    try input.step(0);
    try t.expectEqualStrings("abc", input.value());
    try t.expectEqualStrings("•••", rig.shown());
    const masked = try input.caretRect();
    try t.expectApproxEqAbs(10 + try rig.width("•••"), masked.x, 0.01);
    input.setMasked(false);
    try input.step(0);
    try t.expectEqualStrings("abc", rig.shown());
}

test "selection and preedit highlights follow the text and the IME composes inline" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    input.insertText("hello");
    try t.expect(input.key(.home, .{}));
    try t.expect(input.key(.right, .{ .shift = true }));
    try t.expect(input.key(.right, .{ .shift = true }));
    try input.step(0);
    try t.expect(rig.visible("Field/Selection"));
    const selection = rig.screen.runtime.readNode(rig.id("Field/Selection")).?;
    try t.expectApproxEqAbs(try rig.width("he"), selection.p.size.w.px, 0.01);
    try t.expect(input.key(.select_all, .{}));
    _ = input.poll();
    try t.expect(input.key(.end, .{}));
    try input.step(0);
    try t.expect(!rig.visible("Field/Selection"));

    input.editing("にほ", 1);
    try t.expect(!input.key(.backspace, .{}));
    try input.step(0);
    try t.expectEqualStrings("helloにほ", rig.shown());
    try t.expectEqual(@as(usize, 8), input.view.caret);
    try t.expectEqualStrings("hello", input.value());
    try t.expect(rig.visible("Field/Underline"));
    try t.expect(input.wantsText());
    input.insertText("日本");
    try input.step(0);
    try t.expectEqualStrings("hello日本", input.value());
    try t.expect(!rig.visible("Field/Underline"));
    input.editing("x", 0);
    try t.expect(input.key(.escape, .{}));
    try t.expectEqual(@as(?controls.text_input.Event, .changed), input.poll());
    try t.expectEqual(@as(?controls.text_input.Event, null), input.poll());
    try input.step(0);
    try t.expectEqualStrings("hello日本", rig.shown());
}

test "tapping inside the field focuses it and puts the caret under the tap" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    try t.expect(!try input.tap(5, 5));
    try t.expect(!input.isFocused());
    input.setFocus(true);
    input.insertText("hello");
    input.setFocus(false);
    try t.expect(!try input.tap(300, 20));
    try t.expect(try input.tap(10 + try rig.width("he") + 0.5, 20));
    try t.expect(input.isFocused());
    try t.expect(input.key(.backspace, .{}));
    try t.expectEqualStrings("hllo", input.value());
}

test "warm frames of typing allocate nothing" {
    var counting = t.FailingAllocator.init(t.allocator, .{});
    const a = counting.allocator();
    var rig: Rig = undefined;
    try rig.init(a);
    defer rig.deinit();
    var cfg = rig.config();
    cfg.capacity = 16;
    cfg.preedit_capacity = 16;
    var input = try TextInput.init(a, cfg);
    defer input.deinit();
    input.setFocus(true);
    const word = "Việt 日本語 ab  ";
    var before: usize = 0;
    for (0..12) |frame| {
        if (frame == 4) before = counting.allocated_bytes;
        input.setValue("");
        input.insertText(word);
        input.editing("にほ", 2);
        _ = input.key(.escape, .{});
        _ = input.key(.home, .{ .shift = true });
        _ = input.key(.end, .{});
        try input.step(0.016);
        _ = try input.caretRect();
        _ = try input.tap(40, 20);
        _ = try rig.screen.frame();
    }
    try t.expectEqual(before, counting.allocated_bytes);
}

test "init rejects value nodes that wrap, shrink or limit lines and a bad blink period" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    try t.expectError(error.ValueNodeWraps, TextInput.init(t.allocator, rig.configFor("Wrapped")));
    try t.expectError(error.ValueNodeShrinks, TextInput.init(t.allocator, rig.configFor("Shrunk")));
    try t.expectError(error.ValueNodeLimitsLines, TextInput.init(t.allocator, rig.configFor("Limited")));
    var cfg = rig.config();
    cfg.blink_half_period = 0;
    try t.expectError(error.InvalidBlinkPeriod, TextInput.init(t.allocator, cfg));
    cfg.blink_half_period = std.math.nan(f32);
    try t.expectError(error.InvalidBlinkPeriod, TextInput.init(t.allocator, cfg));
}

test "right-to-left layouts mirror the nodes and the caret and bars still land on the text" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    rig.screen.setLocale("ar", true, null);
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    // Empty: the start edge of an RTL field is its right edge.
    try input.step(0);
    const empty = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 230), empty.x, 0.01);
    try t.expectApproxEqAbs(empty.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    input.insertText("42");
    try input.step(0);
    _ = input.key(.home, .{});
    try input.step(0);
    const home = try input.caretRect();
    try t.expectApproxEqAbs(home.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    const frame = try rig.screen.frame();
    const quad = frame.list.commands[rig.screen.commands(rig.id("Field/Value")).?.begin].glyph;
    try t.expect(@abs(quad.dst.x - home.x) < 4);
    try t.expect(home.x > 100);
    _ = input.key(.end, .{});
    try input.step(0);
    const end = try input.caretRect();
    try t.expectApproxEqAbs(try rig.width("42"), end.x - home.x, 0.01);
    try t.expectApproxEqAbs(end.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    _ = input.key(.select_all, .{});
    try input.step(0);
    const bar = try rig.canvasRect("Field/Selection");
    try t.expectApproxEqAbs(home.x, bar.x, 0.5);
    try t.expectApproxEqAbs(end.x - home.x, bar.w, 0.01);
    input.editing("に", 0);
    try input.step(0);
    const underline = try rig.canvasRect("Field/Underline");
    try t.expect(underline.w > 5);
    try t.expectApproxEqAbs(try rig.lineHeight(), underline.y + underline.h - 10, 0.01);
}

test "empty centered and mirrored fields place the caret where the text will start" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.configFor("Centered"));
    defer input.deinit();
    input.setFocus(true);
    const line = try rig.lineHeight();
    const empty = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 10 + 6 + 94), empty.x, 0.01);
    try t.expectApproxEqAbs(80 + 2 + (26 - line) / 2, empty.y, 0.01);
    try t.expectApproxEqAbs(line, empty.h, 0.01);
    try input.step(0);
    try t.expectApproxEqAbs(empty.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    input.insertText("ab");
    const w = try rig.width("ab");
    const typed = try input.caretRect();
    try t.expectApproxEqAbs(16 + (188 + w) / 2, typed.x, 0.01);
    try t.expectApproxEqAbs(empty.y, typed.y, 0.01);
}

test "a drawable-pixel rectangle includes the letterbox and tap takes drawable pixels" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    // 240x120 canvas on 480x360 pixels: scale 2, vertical margin 60.
    rig.screen.setCanvas(.{ 480, 360 }, null);
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    const line = try rig.lineHeight();
    const empty = try input.caretRect();
    try t.expectApproxEqAbs(@as(f32, 20), empty.x, 0.01);
    try t.expectApproxEqAbs(@as(f32, 80), empty.y, 0.01);
    try t.expectApproxEqAbs(line * 2, empty.h, 0.01);
    try t.expectApproxEqAbs(@as(f32, 2), empty.w, 0.01);
    input.insertText("hello");
    const typed = try input.caretRect();
    try t.expectApproxEqAbs((10 + try rig.width("hello")) * 2, typed.x, 0.01);
    input.setFocus(false);
    try t.expect(!try input.tap(5, 5));
    // Inside the canvas rectangle but not the field, and the letterbox margin.
    try t.expect(!try input.tap(20, 300));
    try t.expect(!try input.tap(100, 20));
    try t.expect(try input.tap((10 + try rig.width("he") + 0.5) * 2, 100));
    try t.expect(input.key(.backspace, .{}));
    try t.expectEqualStrings("hllo", input.value());
}

test "tap inverts the paint transform of mirrored and rotated fields" {
    const transforms = [_]ui.tree.PaintTransform{ .{ .sx = -1 }, .{ .rotation = 90 }, .{ .sx = 1.5, .sy = 1.5, .dx = 7 } };
    for (transforms) |transform| {
        var rig: Rig = undefined;
        try rig.init(t.allocator);
        defer rig.deinit();
        var input = try TextInput.init(t.allocator, rig.config());
        defer input.deinit();
        input.setFocus(true);
        input.insertText("hello");
        try rig.screen.node(rig.id("Field")).setPaintTransform(transform);
        _ = input.key(.home, .{});
        _ = input.key(.right, .{});
        _ = input.key(.right, .{});
        const caret_rect = try input.caretRect();
        input.setFocus(false);
        try t.expect(try input.tap(caret_rect.x + caret_rect.w / 2, caret_rect.y + caret_rect.h / 2));
        try t.expect(input.isFocused());
        try t.expect(input.key(.backspace, .{}));
        try t.expectEqualStrings("hllo", input.value());
    }
}

test "changes made outside the input are noticed on the next step" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    input.insertText("ab");
    try input.step(0);
    const caret_id = rig.id("Field/Caret");
    const placed = rig.screen.runtime.readNode(caret_id).?.position_offset;
    try rig.screen.node(caret_id).setPositionOffset(.{ 99, 99 });
    try input.step(0);
    try t.expectEqual(placed, rig.screen.runtime.readNode(caret_id).?.position_offset);
    // A resize changes the view, not the tree revision.
    rig.screen.setCanvas(.{ 480, 360 }, null);
    const rect = try input.caretRect();
    try t.expectApproxEqAbs((10 + try rig.width("ab")) * 2, rect.x, 0.01);
}

test "a caret that is hidden or dimmed when layout runs is still placed correctly" {
    // Authored hidden.
    {
        var rig: Rig = undefined;
        try rig.init(t.allocator);
        defer rig.deinit();
        var cfg = rig.config();
        cfg.caret = rig.id("Field/HiddenCaret");
        var input = try TextInput.init(t.allocator, cfg);
        defer input.deinit();
        input.setFocus(true);
        input.insertText("ab");
        try input.step(0);
        try t.expect(rig.lit("Field/HiddenCaret"));
        try t.expectApproxEqAbs((try input.caretRect()).x, (try rig.canvasRect("Field/HiddenCaret")).x, 0.5);
    }
    // A locale switch to RTL while unfocused, then focus.
    {
        var rig: Rig = undefined;
        try rig.init(t.allocator);
        defer rig.deinit();
        var input = try TextInput.init(t.allocator, rig.config());
        defer input.deinit();
        try input.step(0);
        try t.expect(!rig.lit("Field/Caret"));
        rig.screen.setLocale("ar", true, null);
        try input.step(0);
        input.setFocus(true);
        try input.step(0);
        const rect = try input.caretRect();
        try t.expectApproxEqAbs(@as(f32, 230), rect.x, 0.01);
        try t.expectApproxEqAbs(rect.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    }
    // A safe-area change while the blink is off.
    {
        var rig: Rig = undefined;
        try rig.init(t.allocator);
        defer rig.deinit();
        var input = try TextInput.init(t.allocator, rig.config());
        defer input.deinit();
        input.setFocus(true);
        input.insertText("ab");
        try input.step(0);
        try input.step(0.6);
        try t.expect(!rig.lit("Field/Caret"));
        const before = (try input.caretRect()).x;
        rig.screen.setSafeArea(.{ 40, 0, 0, 0 });
        try input.step(0);
        try t.expect(!rig.lit("Field/Caret"));
        const rect = try input.caretRect();
        try t.expect(rect.x > before + 20);
        try t.expectApproxEqAbs(rect.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
        try input.step(0.5);
        try t.expect(rig.lit("Field/Caret"));
        try t.expectApproxEqAbs(rect.x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    }
}

test "an unrelated node animating every frame does not shape the text again" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    input.setFocus(true);
    input.insertText("ab");
    try input.step(0);
    const computed = input.stops_computed;
    const other = rig.id("Centered");
    for (0..6) |frame| {
        const revision = rig.screen.runtime.revision;
        try rig.screen.node(other).setPositionOffset(.{ @floatFromInt(frame + 1), 0 });
        try t.expect(rig.screen.runtime.revision != revision);
        try input.step(0.016);
        _ = try rig.screen.frame();
    }
    // Moving the caret does not change the text either.
    _ = input.key(.left, .{});
    try input.step(0);
    try t.expectEqual(computed, input.stops_computed);
    input.insertText("c");
    try input.step(0);
    try t.expectEqual(computed + 1, input.stops_computed);
}

test "a tint-only transform on the value node is allowed and an unfocused caret never wins a hit test" {
    var rig: Rig = undefined;
    try rig.init(t.allocator);
    defer rig.deinit();
    try rig.screen.node(rig.id("Field/Value")).setPaintTransform(.{ .tint = .{ .r = 255, .g = 0, .b = 0, .a = 255 } });
    var input = try TextInput.init(t.allocator, rig.config());
    defer input.deinit();
    try input.step(0);
    try t.expectEqual(@as(?ui.host.Id, rig.id("Field/Value")), try rig.screen.hitTest(11, 20, null));
    input.setFocus(true);
    input.insertText("ab");
    try input.step(0);
    try t.expectApproxEqAbs((try input.caretRect()).x, (try rig.canvasRect("Field/Caret")).x, 0.5);
    const caret_x = (try rig.canvasRect("Field/Caret")).x;
    try t.expectEqual(@as(?ui.host.Id, rig.id("Field/Caret")), try rig.screen.hitTest(caret_x + 1, 20, null));
    input.setFocus(false);
    try input.step(0);
    try t.expectEqual(@as(?ui.host.Id, rig.id("Field/Value")), try rig.screen.hitTest(caret_x + 1, 20, null));
}

test {
    _ = @import("controls_test.zig");
    _ = @import("nav_test.zig");
    _ = @import("text_input_scroll_test.zig");
}
