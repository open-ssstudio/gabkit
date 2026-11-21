//! Single-line text input bound to authored nodes of a `Screen`.
//!
//! The value node shows the text (one line, `wrap = .none`, `halign` and `valign` as authored, no `shrink`, a style the
//! engine knows). Optional nodes that share the value node's parent, authored at the text origin, follow it: the caret,
//! a selection highlight and a preedit underline are positioned with `setPositionOffset` and sized with `w`; a
//! placeholder node is shown while the field is empty and unfocused. The host maps its events onto `key`, `text`,
//! `editing` and `setFocus`, calls `step` every frame, and reads `caretRect` to place the IME window.

const std = @import("std");
const ui = @import("gk_ui");
const edit = @import("edit.zig");
const uni = @import("unicode.zig");
const text = ui.text_api;
const caret = text.caret;
const Allocator = std.mem.Allocator;
const Id = ui.host.Id;

pub const Error = ui.tree.Error || ui.layout.Error || error{ NoEngine, NotText };

pub const Key = enum { left, right, home, end, backspace, delete, enter, escape, select_all };
/// `ctrl` stands for the platform's word-motion modifier (Command on macOS).
pub const Mods = packed struct { shift: bool = false, ctrl: bool = false };
pub const Event = enum { changed, submitted, canceled };

pub const Config = struct {
    screen: *ui.Screen,
    value: Id,
    /// Tapping inside this node focuses the input; defaults to the value node.
    field: ?Id = null,
    caret: ?Id = null,
    selection: ?Id = null,
    /// Underline under the IME composition.
    preedit: ?Id = null,
    placeholder: ?Id = null,
    /// Byte capacity of the value and of the IME composition.
    capacity: usize = 64,
    preedit_capacity: usize = 64,
    max_codepoints: usize = std.math.maxInt(usize),
    filter: ?edit.Filter = null,
    /// Masks each grapheme with this codepoint (a password field); `setMasked` toggles it.
    mask: ?u21 = null,
    /// Added to the caret and bar positions, in canvas pixels.
    caret_offset: [2]f32 = .{ 0, 0 },
    /// Seconds the caret stays on, and off.
    blink_half_period: f32 = 0.5,
};

pub const TextInput = struct {
    a: Allocator,
    cfg: Config,
    editor: edit.Editor,
    engine: text.Engine,
    style: text.StyleId,
    storage: []u8,
    view_buf: []u8,
    stops: []caret.Stop,
    stop_count: usize = 0,
    view: edit.View = .{ .text = "", .caret = 0, .selection = .{ .start = 0, .end = 0 }, .preedit = .{ .start = 0, .end = 0 } },
    bullet: u21,
    masked: bool,
    focused: bool = false,
    dirty: bool = true,
    blink: f32 = 0,
    caret_visible: ?bool = null,
    changed: bool = false,
    submitted: bool = false,
    canceled: bool = false,

    /// Allocates the buffers; nothing allocates afterwards. Reserves the value node's text storage.
    pub fn init(a: Allocator, config: Config) Error!TextInput {
        const rt = &config.screen.runtime;
        const engine = rt.engine orelse return error.NoEngine;
        const node = rt.readNode(config.value) orelse return error.UnknownNode;
        const style = try engine.style((node.p.text orelse return error.NotText).style);
        const view_len = edit.viewCapacity(config.capacity, config.preedit_capacity, true);
        const storage = try a.alloc(u8, config.capacity + config.preedit_capacity + view_len);
        errdefer a.free(storage);
        const stops = try a.alloc(caret.Stop, view_len + 1);
        errdefer a.free(stops);
        try config.screen.node(config.value).reserveText(view_len, null);
        return .{
            .a = a,
            .cfg = config,
            .editor = .init(storage[0..config.capacity], storage[config.capacity..][0..config.preedit_capacity], .{
                .max_codepoints = config.max_codepoints,
                .filter = config.filter,
            }),
            .engine = engine,
            .style = style,
            .storage = storage,
            .view_buf = storage[config.capacity + config.preedit_capacity ..],
            .stops = stops,
            .bullet = config.mask orelse 0x2022,
            .masked = config.mask != null,
        };
    }

    pub fn deinit(i: *TextInput) void {
        i.a.free(i.stops);
        i.a.free(i.storage);
        i.* = undefined;
    }

    pub fn value(i: *const TextInput) []const u8 {
        return i.editor.text();
    }

    /// Replace the text (no filter, no `changed` event); the caret moves to the end.
    pub fn setValue(i: *TextInput, bytes: []const u8) void {
        _ = i.editor.setText(bytes);
        i.touch();
    }

    pub fn setMasked(i: *TextInput, on: bool) void {
        i.masked = on;
        i.touch();
    }

    pub fn isFocused(i: *const TextInput) bool {
        return i.focused;
    }

    /// The host should have SDL text input active exactly while this is true.
    pub fn wantsText(i: *const TextInput) bool {
        return i.focused;
    }

    /// Blur ends any composition.
    pub fn setFocus(i: *TextInput, on: bool) void {
        if (i.focused == on) return;
        i.focused = on;
        if (!on) i.editor.cancelPreedit();
        i.touch();
    }

    /// Returns whether the input used the key. While composing the IME owns the keys except Escape, which cancels it.
    pub fn key(i: *TextInput, k: Key, mods: Mods) bool {
        if (!i.focused) return false;
        const e = &i.editor;
        if (e.composing()) {
            if (k != .escape) return false;
            e.cancelPreedit();
            i.touch();
            return true;
        }
        switch (k) {
            .left => if (mods.ctrl) e.wordLeft(mods.shift) else e.moveLeft(mods.shift),
            .right => if (mods.ctrl) e.wordRight(mods.shift) else e.moveRight(mods.shift),
            .home => e.home(mods.shift),
            .end => e.end(mods.shift),
            .select_all => e.selectAll(),
            .backspace => {
                if (mods.ctrl and !e.hasSelection()) e.wordLeft(true);
                i.changed = e.backspace() or i.changed;
            },
            .delete => {
                if (mods.ctrl and !e.hasSelection()) e.wordRight(true);
                i.changed = e.delete() or i.changed;
            },
            .enter => i.submitted = true,
            .escape => i.canceled = true,
        }
        i.touch();
        return true;
    }

    /// Committed text from the host (SDL text input).
    pub fn insertText(i: *TextInput, bytes: []const u8) void {
        if (!i.focused) return;
        i.changed = i.editor.insert(bytes) or i.changed;
        i.touch();
    }

    /// An IME composition update. `start` is the cursor in codepoints, negative when unset; an empty string cancels.
    pub fn editing(i: *TextInput, bytes: []const u8, start: i32) void {
        if (!i.focused) return;
        var cursor: usize = bytes.len;
        if (start >= 0) {
            cursor = 0;
            var remaining: usize = @intCast(start);
            while (remaining > 0 and cursor < bytes.len) : (remaining -= 1) cursor = uni.nextCodepoint(bytes, cursor);
        }
        i.changed = i.editor.setPreedit(bytes, cursor) or i.changed;
        i.touch();
    }

    pub fn poll(i: *TextInput) ?Event {
        inline for (.{ "changed", "submitted", "canceled" }) |name| {
            if (@field(i, name)) {
                @field(i, name) = false;
                return @field(Event, name);
            }
        }
        return null;
    }

    /// A tap at a canvas point inside the field focuses the input and puts the caret under the point.
    /// A plain rectangle test: overlapping nodes do not hide the field.
    pub fn tap(i: *TextInput, x: f32, y: f32) Error!bool {
        const screen = i.cfg.screen;
        const info = try screen.read(i.cfg.field orelse i.cfg.value);
        if (!info.visible or x < info.rect.x or y < info.rect.y or x >= info.rect.x + info.rect.w or y >= info.rect.y + info.rect.h)
            return false;
        i.setFocus(true);
        if (i.editor.composing()) return true;
        try i.refreshIfDirty();
        const geo = try i.geometry();
        const index = caret.indexAt(i.stops[0..i.stop_count], (x - geo.origin[0]) / geo.scale[0] - i.lineShift(0), (y - geo.origin[1]) / geo.scale[1]);
        i.editor.moveTo(i.textOffset(i.stops[index].byte), false);
        i.touch();
        return true;
    }

    /// Advance the blink clock and bring the nodes up to date with the model.
    pub fn step(i: *TextInput, dt: f32) Error!void {
        try i.refreshIfDirty();
        const period = 2 * i.cfg.blink_half_period;
        i.blink = @mod(i.blink + dt, period);
        try i.showCaret();
    }

    /// The insertion point in device pixels, one canvas pixel wide, for `Context.startText(area, 0)`.
    pub fn caretRect(i: *TextInput) Error!text.Rect {
        try i.refreshIfDirty();
        const geo = try i.geometry();
        const local = caret.rectAt(i.stops[0..i.stop_count], caret.indexOfByte(i.stops[0..i.stop_count], i.view.caret));
        const scale = i.cfg.screen.runtime.scale;
        return .{
            .x = (geo.origin[0] + (local.x + i.lineShift(0)) * geo.scale[0]) * scale,
            .y = (geo.origin[1] + local.y * geo.scale[1]) * scale,
            .w = scale,
            .h = local.h * geo.scale[1] * scale,
        };
    }

    fn touch(i: *TextInput) void {
        i.blink = 0;
        i.dirty = true;
    }

    fn mask(i: *const TextInput) ?u21 {
        return if (i.masked) i.bullet else null;
    }

    // A stop's offset is in the displayed text; with a mask each grapheme shows as one bullet.
    fn textOffset(i: *const TextInput, shown: usize) usize {
        if (!i.masked) return shown;
        const size = std.unicode.utf8CodepointSequenceLength(i.bullet) catch 1;
        var left = shown / size;
        var at: usize = 0;
        const t = i.editor.text();
        while (left > 0 and at < t.len) : (left -= 1) at = uni.next(t, at);
        return at;
    }

    fn refreshIfDirty(i: *TextInput) Error!void {
        if (i.dirty) try i.refresh();
    }

    fn request(i: *const TextInput, bytes: []const u8) text.Request {
        const rt = &i.cfg.screen.runtime;
        const style = rt.readNode(i.cfg.value).?.p.text.?;
        return .{
            .style = i.style,
            .text = bytes,
            .max_width = null,
            .wrap = .none,
            .halign = style.halign,
            .line_height = style.line_height,
            .scale = rt.scale,
            .lang = rt.language,
            .direction = if (rt.view) |view| view.textDirection() else null,
        };
    }

    const Geometry = struct {
        /// Canvas position of the layout origin and canvas pixels per layout pixel.
        origin: [2]f32,
        scale: [2]f32,
    };

    fn geometry(i: *const TextInput) Error!Geometry {
        const screen = i.cfg.screen;
        const info = try screen.read(i.cfg.value);
        const n = screen.runtime.readNode(i.cfg.value).?;
        const sx = if (n.rect.w > 0) info.rect.w / n.rect.w else 1;
        const sy = if (n.rect.h > 0) info.rect.h / n.rect.h else 1;
        const block_x = if (n.text_block) |block| block.x - n.rect.x else 0;
        const block_y = if (n.text_block) |block| block.y - n.rect.y else 0;
        return .{ .origin = .{ info.rect.x + block_x * sx, info.rect.y + block_y * sy }, .scale = .{ sx, sy } };
    }

    // The runtime shifts a line by its alignment after layout; stops are before that shift.
    fn lineShift(i: *const TextInput, line: u32) f32 {
        const n = i.cfg.screen.runtime.readNode(i.cfg.value).?;
        const block = n.text_block orelse return 0;
        const lines = block.lines(i.engine);
        if (lines.len == 0) return 0;
        return block.line_alignment.offset(lines[@min(line, lines.len - 1)]);
    }

    fn refresh(i: *TextInput) Error!void {
        i.dirty = false;
        const screen = i.cfg.screen;
        i.view = i.editor.view(i.view_buf, i.mask()) catch unreachable;
        try screen.node(i.cfg.value).set(.text, .{ .literal = i.view.text });
        i.stop_count = (try i.engine.caretStops(&i.request(i.view.text), i.stops)).len;
        // Layout the value node first so its alignment shift is known.
        _ = try screen.read(i.cfg.value);
        const stops = i.stops[0..i.stop_count];
        const at = stops[caret.indexOfByte(stops, i.view.caret)];
        if (i.cfg.caret) |node| {
            try screen.node(node).setPositionOffset(.{
                @round(at.x + i.lineShift(at.line) + i.cfg.caret_offset[0]),
                at.top + i.cfg.caret_offset[1],
            });
        }
        if (i.cfg.selection) |node| try i.bar(node, stops, i.view.selection);
        if (i.cfg.preedit) |node| try i.bar(node, stops, i.view.preedit);
        if (i.cfg.placeholder) |node| try screen.node(node).set(.visible, i.view.text.len == 0 and !i.focused);
    }

    // A highlight over the first line of `range`, hidden when empty.
    fn bar(i: *TextInput, node: Id, stops: []const caret.Stop, range: edit.Range) Error!void {
        var rects: [1]text.Rect = undefined;
        const shown = range.start != range.end and caret.selectionRects(stops, range.start, range.end, &rects) == 1;
        const handle = i.cfg.screen.node(node);
        try handle.set(.visible, shown);
        if (!shown) return;
        try handle.set(.w, .{ .px = rects[0].w });
        try handle.setPositionOffset(.{
            @round(rects[0].x + i.lineShift(0) + i.cfg.caret_offset[0]),
            rects[0].y + i.cfg.caret_offset[1],
        });
    }

    fn showCaret(i: *TextInput) Error!void {
        const node = i.cfg.caret orelse return;
        const on = i.focused and i.blink < i.cfg.blink_half_period;
        if (i.caret_visible == on) return;
        i.caret_visible = on;
        try i.cfg.screen.node(node).set(.visible, on);
    }
};
