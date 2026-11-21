//! Single-line text input bound to authored nodes of a `Screen`.
//!
//! The value node shows the text: one line (`wrap = .none`, no `shrink`, no `max_lines`; `init` checks), `halign` and
//! `valign` as authored, a style the engine knows. Optional nodes may sit anywhere in the tree: the caret, a
//! selection highlight and a preedit underline are moved with `setPositionOffset` so their left edge lands on the
//! text (the offset is the canvas-pixel delta from the node's laid-out rect, so mirrored RTL layouts work) and are
//! sized with `w`; a placeholder node is shown while the field is empty and unfocused. The host maps its events onto
//! `key`, `insertText`, `editing` and `setFocus`, calls `step` every frame, and reads `caretRect` to place the IME.
//!
//! Decorations are moved by a layout-space delta that the runtime applies in their parent's paint space, so they must
//! share the value node's paint ancestry and the value node must have no paint transform of its own (checked in
//! debug builds, ignoring `tint`). The input owns the caret node's visibility: hidden while unfocused, and while
//! focused it blinks with `alpha`, so it stays laid out. A focused caret node can be the `Screen.hitTest` result;
//! `tap` does its own rectangle test, so hosts should route taps through it.
//!
//! The caret-stop cache key has no font-catalog epoch: after a runtime catalog load call `setValue` or refocus.
//!
//! Not built yet: the field does not scroll to the caret, so text wider than the field overflows it.

const std = @import("std");
const ui = @import("gk_ui");
const edit = @import("edit.zig");
const uni = @import("unicode.zig");
const text = ui.text_api;
const caret = text.caret;
const Allocator = std.mem.Allocator;
const Id = ui.host.Id;

pub const Error = ui.tree.Error || ui.layout.Error || error{
    NoEngine,
    NotText,
    /// The value node must not wrap: author `wrap = .none`.
    ValueNodeWraps,
    /// The value node must not shrink: caret positions assume the authored size.
    ValueNodeShrinks,
    /// The value node must not limit lines.
    ValueNodeLimitsLines,
    /// `blink_half_period` must be a positive, finite number of seconds.
    InvalidBlinkPeriod,
};

/// `tab`, `space`, `up` and `down` are for `Controls` (focus and activation); a text input does not use them.
pub const Key = enum { left, right, home, end, backspace, delete, enter, escape, select_all, tab, space, up, down };
/// `ctrl` stands for the platform's word-motion modifier (Command on macOS).
pub const Mods = packed struct { shift: bool = false, ctrl: bool = false };
pub const Event = enum { changed, submitted, canceled };

pub const Config = struct {
    screen: *ui.Screen,
    value: Id,
    /// Tapping inside this node focuses the input; defaults to the value node.
    field: ?Id = null,
    /// The input owns this node's visibility and alpha. An authored alpha of 0 is treated as 255.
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
    /// Added to the caret and bar positions, in layout-space canvas pixels (the delta is applied in the decoration's
    /// parent paint space: decorations share the value node's paint ancestry).
    caret_offset: [2]f32 = .{ 0, 0 },
    /// Seconds the caret stays on, and off. Must be positive.
    blink_half_period: f32 = 0.5,
};

const StopKey = struct {
    style: text.StyleId,
    scale: f32,
    direction: ?text.Direction,
    line_height: f32,
    halign: text.HAlign,
    em: f32,
    lang_len: usize,
    text_len: usize,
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
    /// The tree revision and view after this input's own writes; a difference means something else changed.
    seen_revision: u64 = 0,
    seen_view: ?ui.tree.Tree.View = null,
    blink: f32 = 0,
    caret_visible: ?bool = null,
    /// The caret's authored alpha, shown while the blink is on.
    caret_alpha: u8 = 255,
    /// What the cached stops were computed from.
    stop_key: ?StopKey = null,
    stop_lang: [32]u8 = undefined,
    stop_text: []u8,
    /// Test hook: how many times the engine was asked for caret stops.
    stops_computed: usize = 0,
    changed: bool = false,
    submitted: bool = false,
    canceled: bool = false,

    /// Allocates the buffers; nothing allocates afterwards. Reserves the value node's text storage.
    pub fn init(a: Allocator, config: Config) Error!TextInput {
        const rt = &config.screen.runtime;
        const engine = rt.engine orelse return error.NoEngine;
        const node = rt.readNode(config.value) orelse return error.UnknownNode;
        const authored = node.p.text orelse return error.NotText;
        if (authored.wrap != .none) return error.ValueNodeWraps;
        if (authored.shrink != null) return error.ValueNodeShrinks;
        if (authored.max_lines != 0) return error.ValueNodeLimitsLines;
        if (!(config.blink_half_period > 0) or !std.math.isFinite(config.blink_half_period)) return error.InvalidBlinkPeriod;
        const style = try engine.style(authored.style);
        const view_len = edit.viewCapacity(config.capacity, config.preedit_capacity, true);
        const storage = try a.alloc(u8, config.capacity + config.preedit_capacity + 2 * view_len);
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
            .view_buf = storage[config.capacity + config.preedit_capacity ..][0..view_len],
            .stop_text = storage[config.capacity + config.preedit_capacity + view_len ..],
            .caret_alpha = if (config.caret) |id| blk: {
                const alpha = (rt.readNode(id) orelse return error.UnknownNode).p.alpha;
                break :blk if (alpha == 0) 255 else alpha;
            } else 255,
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

    /// Replace the text (no filter, no `changed` event, no line breaks); the caret moves to the end.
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
            .tab, .space, .up, .down => return false,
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
    /// SDL's TEXT_EDITING start is taken as codepoints, as on the desktop backends; Android is unverified.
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

    /// A tap at a drawable-pixel point (the coordinates `Screen.hitTest` takes) inside the field focuses the input
    /// and puts the caret under the point. A rectangle test through the field's paint transform, not an occlusion
    /// test: overlapping nodes do not hide the field.
    pub fn tap(i: *TextInput, x: f32, y: f32) Error!bool {
        const screen = i.cfg.screen;
        const rt = &screen.runtime;
        try i.refreshIfStale();
        const field = rt.slot(i.cfg.field orelse i.cfg.value) orelse return error.UnknownNode;
        const hit = ui.emit.paintGeometry(rt, field);
        if (!hit.visible) return false;
        const local = hit.map.inverse(rt, x, y);
        const r = rt.nodes[field].rect;
        if (local[0] < r.x or local[1] < r.y or local[0] >= r.x + r.w or local[1] >= r.y + r.h) return false;
        i.setFocus(true);
        if (i.editor.composing()) return true;
        // Focus changes nothing the stops depend on, so the refresh above is still current.
        const origin = i.textOrigin();
        const point = ui.emit.paintGeometry(rt, rt.slot(i.cfg.value).?).map.inverse(rt, x, y);
        const stops = i.stops[0..i.stop_count];
        const index = caret.indexAt(stops, @as(f32, @floatCast(point[0])) - origin[0] - i.lineShift(0), @as(f32, @floatCast(point[1])) - origin[1]);
        i.editor.moveTo(i.textOffset(stops[index].byte), false);
        i.touch();
        return true;
    }

    /// Advance the blink clock and bring the nodes up to date with the model.
    pub fn step(i: *TextInput, dt: f32) Error!void {
        try i.refreshIfStale();
        i.blink = @mod(i.blink + dt, 2 * i.cfg.blink_half_period);
        try i.showCaret();
    }

    /// The insertion point as a drawable-pixel rectangle, one canvas pixel wide: the space of `Screen.hitTest`,
    /// including the letterbox margin. SDL's text input area is in window coordinates, so convert before
    /// `Context.startText`: multiply by `metrics.window / metrics.pixels` per axis.
    pub fn caretRect(i: *TextInput) Error!text.Rect {
        try i.refreshIfStale();
        const rt = &i.cfg.screen.runtime;
        const stops = i.stops[0..i.stop_count];
        const at = stops[caret.indexOfByte(stops, i.view.caret)];
        const origin = i.textOrigin();
        const map = ui.emit.paintGeometry(rt, rt.slot(i.cfg.value).?).map;
        const c = map.canvasRect(.{ .x = origin[0] + i.lineShift(at.line) + at.x, .y = origin[1] + at.top, .w = 1, .h = at.bottom - at.top });
        const a = ui.layout.canvasToDevice(rt, .{ c.x, c.y });
        const b = ui.layout.canvasToDevice(rt, .{ c.x + c.w, c.y + c.h });
        return .{ .x = a[0], .y = a[1], .w = b[0] - a[0], .h = b[1] - a[1] };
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

    fn stale(i: *const TextInput) bool {
        const screen = i.cfg.screen;
        return i.dirty or screen.runtime.revision != i.seen_revision or !std.meta.eql(@as(?ui.tree.Tree.View, screen.view), i.seen_view);
    }

    fn markSeen(i: *TextInput) void {
        i.seen_revision = i.cfg.screen.runtime.revision;
        i.seen_view = i.cfg.screen.view;
    }

    fn refreshIfStale(i: *TextInput) Error!void {
        if (i.stale()) try i.refresh();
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

    /// Layout-space origin of the text block. Without text the runtime places no block, so this repeats its rules.
    fn textOrigin(i: *const TextInput) [2]f32 {
        const rt = &i.cfg.screen.runtime;
        const n = rt.readNode(i.cfg.value).?;
        if (n.text_block) |block| return .{ block.x, block.y };
        const authored = n.p.text.?;
        const pad = n.p.padding;
        const width = @max(0, n.rect.w - 2 * pad[0]);
        const height = @max(0, n.rect.h - 2 * pad[1]);
        const line = if (i.stop_count != 0) i.stops[0].bottom - i.stops[0].top else 0;
        const direction = rt.view.?.textDirection() orelse .ltr;
        const spare = height - line;
        return .{
            n.rect.x + pad[0] + text.lineInset(width, direction, authored.halign),
            n.rect.y + pad[1] + switch (authored.valign) {
                .start => 0,
                .center => spare / 2,
                .end => spare,
            },
        };
    }

    // The runtime shifts a line by its alignment after layout; stops are before that shift.
    fn lineShift(i: *const TextInput, line: u32) f32 {
        const n = i.cfg.screen.runtime.readNode(i.cfg.value).?;
        const block = n.text_block orelse return 0;
        const lines = block.lines(i.engine);
        if (lines.len == 0) return 0;
        return block.line_alignment.offset(lines[@min(line, lines.len - 1)]);
    }

    // Move `node` so its left edge lands at layout-space x, top at y. Needs current layout.
    fn place(i: *TextInput, node: Id, x: f32, y: f32) Error!void {
        const rect = i.cfg.screen.runtime.readNode(node).?.rect;
        try i.cfg.screen.node(node).setPositionOffset(.{ x - rect.x, y - rect.y });
    }

    fn sameStops(i: *const TextInput, req: *const text.Request, em: f32) bool {
        const last = i.stop_key orelse return false;
        return req.text.len != 0 and last.style == req.style and last.scale == req.scale and last.direction == req.direction and
            last.line_height == req.line_height and last.halign == req.halign and last.em == em and
            last.lang_len == req.lang.len and last.text_len == req.text.len and
            std.mem.eql(u8, i.stop_lang[0..last.lang_len], req.lang) and std.mem.eql(u8, i.stop_text[0..last.text_len], req.text);
    }

    fn rememberStops(i: *TextInput, req: *const text.Request, em: f32) void {
        i.stop_key = if (req.lang.len > i.stop_lang.len) null else .{
            .style = req.style,
            .scale = req.scale,
            .direction = req.direction,
            .line_height = req.line_height,
            .halign = req.halign,
            .em = em,
            .lang_len = req.lang.len,
            .text_len = req.text.len,
        };
        if (i.stop_key == null) return;
        @memcpy(i.stop_lang[0..req.lang.len], req.lang);
        @memcpy(i.stop_text[0..req.text.len], req.text);
    }

    fn refresh(i: *TextInput) Error!void {
        i.dirty = false;
        const screen = i.cfg.screen;
        const value_node = screen.runtime.readNode(i.cfg.value).?;
        var geometry = value_node.paint;
        geometry.tint = .white;
        std.debug.assert(ui.schema.equal(geometry, ui.tree.PaintTransform{}));
        i.style = try i.engine.style(value_node.p.text.?.style);
        i.view = i.editor.view(i.view_buf, i.mask()) catch unreachable;
        try screen.node(i.cfg.value).set(.text, .{ .literal = i.view.text });
        // Layout skips hidden nodes, so the caret is shown (and laid out) before its rect is read. An unfocused caret is
        // hidden so it never wins a hit test; focusing refreshes before it is drawn.
        if (i.cfg.caret) |node| try screen.node(node).set(.visible, i.focused);
        // Layout first: node rects, the text block and the view's direction are needed below.
        _ = try screen.read(i.cfg.value);
        const req = i.request(i.view.text);
        const em = if (screen.runtime.readNode(i.cfg.value).?.text_block) |block| block.em else 0;
        if (!i.sameStops(&req, em)) {
            i.stop_count = (try i.engine.caretStops(&req, i.stops)).len;
            i.stops_computed += 1;
            i.rememberStops(&req, em);
        }
        const stops = i.stops[0..i.stop_count];
        const at = stops[caret.indexOfByte(stops, i.view.caret)];
        const origin = i.textOrigin();
        if (i.cfg.caret) |node| {
            try i.place(
                node,
                @round(origin[0] + i.lineShift(at.line) + at.x + i.cfg.caret_offset[0]),
                origin[1] + at.top + i.cfg.caret_offset[1],
            );
        }
        if (i.cfg.selection) |node| try i.bar(node, stops, i.view.selection, origin, false);
        if (i.cfg.preedit) |node| try i.bar(node, stops, i.view.preedit, origin, true);
        if (i.cfg.placeholder) |node| try screen.node(node).set(.visible, i.view.text.len == 0 and !i.focused);
        i.markSeen();
    }

    // A bar under (`at_bottom`) or over the first line of `range`, hidden when empty.
    fn bar(i: *TextInput, node: Id, stops: []const caret.Stop, range: edit.Range, origin: [2]f32, at_bottom: bool) Error!void {
        var rects: [1]text.Rect = undefined;
        const shown = range.start != range.end and caret.selectionRects(stops, range.start, range.end, &rects) == 1;
        const handle = i.cfg.screen.node(node);
        try handle.set(.visible, shown);
        if (!shown) return;
        // The width changes the node's rect, which in a mirrored layout moves its left edge.
        try handle.set(.w, .{ .px = rects[0].w });
        _ = try i.cfg.screen.read(node);
        const y = if (at_bottom) rects[0].y + rects[0].h - i.cfg.screen.runtime.readNode(node).?.rect.h else rects[0].y;
        try i.place(node, @round(origin[0] + i.lineShift(0) + rects[0].x + i.cfg.caret_offset[0]), origin[1] + y + i.cfg.caret_offset[1]);
    }

    fn showCaret(i: *TextInput) Error!void {
        const node = i.cfg.caret orelse return;
        const on = i.focused and i.blink < i.cfg.blink_half_period;
        if (i.caret_visible == on) return;
        i.caret_visible = on;
        try i.cfg.screen.node(node).set(.alpha, if (on) i.caret_alpha else 0);
        i.markSeen();
    }
};
