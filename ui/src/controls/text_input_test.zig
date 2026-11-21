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
        return .{
            .screen = &rig.screen,
            .value = rig.id("Field/Value"),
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

    fn shown(rig: *Rig) []const u8 {
        return rig.screen.runtime.readNode(rig.id("Field/Value")).?.p.text.?.str.literal;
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
    try t.expect(!rig.visible("Field/Caret"));
    input.setFocus(true);
    try input.step(0);
    try t.expect(rig.visible("Field/Caret"));
    try input.step(0.4);
    try t.expect(rig.visible("Field/Caret"));
    try input.step(0.2);
    try t.expect(!rig.visible("Field/Caret"));
    try input.step(0.3);
    try t.expect(!rig.visible("Field/Caret"));
    try input.step(0.2);
    try t.expect(rig.visible("Field/Caret"));
    try input.step(0.55);
    try t.expect(!rig.visible("Field/Caret"));
    input.insertText("x");
    try input.step(0);
    try t.expect(rig.visible("Field/Caret"));
    input.setFocus(false);
    try input.step(0);
    try t.expect(!rig.visible("Field/Caret"));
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
