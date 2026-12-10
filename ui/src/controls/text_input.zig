//! Text input bound to authored nodes of a `Screen`: single-line, or multi-line with `Config.multiline`.
//!
//! The value node shows the text: no `shrink`, no `max_lines`, a style the engine knows, `halign` and `valign` as
//! authored (`init` checks). A single-line input needs `wrap = .none`. A multi-line one may wrap (`wrap = .word`
//! wraps at the node's width minus its padding) or not (long lines scroll sideways); its node must not fit its text
//! (give it the size of the visible area), and it cannot be masked. Optional nodes may sit anywhere in the tree: the
//! caret, selection highlights and a preedit underline are moved with `setPositionOffset` so their left edge lands on
//! the text (the offset is the canvas-pixel delta from the node's laid-out rect, so mirrored RTL layouts work) and are
//! sized with `w`; a placeholder node is shown while the field is empty and unfocused. The host maps its events onto
//! `key`, `insertText`, `editing` and `setFocus`, calls `step` every frame, and reads `caretRect` to place the IME.
//!
//! Scrolling: when the text is larger than the value node's rect (minus its padding) the visible text scrolls so the
//! caret stays inside it: horizontally always, vertically in multi-line mode. Horizontally the caret keeps
//! `scroll_margin` canvas pixels from the edge where the text allows it (never scrolling past the text's ends, and the
//! caret node's width at the trailing end); vertically the margin is 0, the whole caret line is kept in view. Hanging
//! spaces of a wrapped line, which lie past the wrap width, do not scroll the text. The scroll is a paint-only `setPositionOffset` on the value node (no relayout) and is clamped, so deleting
//! text never leaves a gap, and it is zero while the text fits. It only applies when the value node's parent has
//! `clip = true`: author a clipping node with the size of the visible text area and put the value node, the caret,
//! the selection and preedit bars inside it, as siblings (decorations are shifted by the same amount, so they must not
//! be descendants of the value node). Without a clipping parent the text does not scroll. The viewport is the value
//! node's rect, so the value node should fill the clip. An unfocused field keeps its scroll.
//!
//! Multi-line: Enter inserts a line break and Ctrl+Enter submits (`submit_on_enter` swaps them: Enter submits and
//! Shift+Enter inserts). Up and Down move by visual line keeping the preferred x, Home and End go to the start and
//! end of the visual line (Ctrl+Home and Ctrl+End to the text's), PageUp and PageDown move by the lines that fit the
//! viewport. A selection spans lines with one highlight bar per visible line: `selection` plus `selection_more`
//! (at most `max_selection_bars` in all) are reused for the lines in view from the top, so give a field
//! ceil(viewport height / line height) + 1 bars (a partial line shows at both ends). Extra lines are not highlighted. A
//! selected line break on an empty line is highlighted one space wide. A soft-wrapped line's End stops before its
//! hanging spaces; at any other soft break (inside a word, after a hyphen, between CJK characters) it goes to the next
//! line's start, because a caret there cannot say which line it is on until caret affinity exists (U7), so End is not
//! idempotent there. Ctrl+Backspace at a line start and Ctrl+Delete at a line end remove just the line break.
//! Filters see no `\n` unless `filter_newlines`.
//!
//! Decorations are moved by a layout-space delta that the runtime applies in their parent's paint space, so they must
//! share the value node's paint ancestry and the value node must have no paint transform of its own (checked in
//! debug builds, ignoring `tint`; its scroll offset is not a paint transform). The input owns the caret node's
//! visibility: hidden while unfocused, and while focused it blinks with `alpha`, so it stays laid out. A focused
//! caret node can be the `Screen.hitTest` result; `tap` does its own rectangle test, so hosts should route taps
//! through it. When the field is the value node itself it is hit-tested through its parent, so it does not scroll away.
//!
//! The caret-stop cache key has no font-catalog epoch: after a runtime catalog load call `setValue` or refocus.
//! `key` for a motion that needs the layout (Up, Down, Page, Home, End in multi-line mode) refreshes the nodes first;
//! an error from that is returned by the next `step`, `tap` or `caretRect`.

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
    /// A multi-line input shows its line breaks as text, so it cannot be masked.
    MaskedMultiline,
    /// `selection` and `selection_more` hold more than `max_selection_bars` nodes.
    TooManySelectionBars,
};

pub const max_selection_bars = 32;

/// `tab` and `space` are for `Controls` (focus and activation), and so are `up` and `down` unless the input is
/// multi-line. `page_up` and `page_down` are used by multi-line inputs only.
/// `f10` and `alt` (the host's `Event.alt_tap`: Alt pressed and released alone) reach the menu bar only; `f2` renames in a tree view.
pub const Key = enum { left, right, home, end, backspace, delete, enter, escape, select_all, tab, space, up, down, page_up, page_down, f2, f10, alt };
/// `ctrl` stands for the platform's word-motion modifier (Command on macOS).
pub const Mods = packed struct { shift: bool = false, ctrl: bool = false, alt: bool = false };
pub const Event = enum { changed, submitted, canceled };

pub const Config = struct {
    screen: *ui.Screen,
    value: Id,
    /// Tapping inside this node focuses the input; defaults to the value node.
    field: ?Id = null,
    /// The input owns this node's visibility and alpha. An authored alpha of 0 is treated as 255.
    caret: ?Id = null,
    /// The first selection highlight; the input sizes and moves it. See `selection_more`.
    selection: ?Id = null,
    /// More highlight nodes for the following lines of a multi-line selection. Copied by `init`.
    selection_more: []const Id = &.{},
    /// Underline under the IME composition (its first line).
    preedit: ?Id = null,
    placeholder: ?Id = null,
    /// Byte capacity of the value and of the IME composition.
    capacity: usize = 64,
    preedit_capacity: usize = 64,
    max_codepoints: usize = std.math.maxInt(usize),
    filter: ?edit.Filter = null,
    /// Masks each grapheme with this codepoint (a password field); `setMasked` toggles it. Not with `multiline`.
    mask: ?u21 = null,
    /// Line breaks enter the text; see the module comment.
    multiline: bool = false,
    /// Multi-line: Enter submits and Shift+Enter inserts a line break, instead of Enter inserting and Ctrl+Enter submitting.
    submit_on_enter: bool = false,
    /// Multi-line: the filter also sees `\n`.
    filter_newlines: bool = false,
    /// Canvas pixels the caret keeps from the edge of the value node while scrolling horizontally (vertically the margin
    /// is 0).
    scroll_margin: f32 = 4,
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
    max_width: f32,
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
    bars: []Id,
    /// How far the text is scrolled, in canvas pixels: the value node sits at minus this.
    scroll: [2]f32 = .{ 0, 0 },
    /// The x a run of Up and Down keeps, in layout space relative to the text origin.
    want_x: ?f32 = null,
    deferred: ?Error = null,
    /// The wrap width of the last shaping, infinite when the value node does not wrap.
    wrap_width: f32 = std.math.inf(f32),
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
        if (config.multiline) {
            if (config.mask != null) return error.MaskedMultiline;
        } else if (authored.wrap != .none) return error.ValueNodeWraps;
        if (authored.shrink != null) return error.ValueNodeShrinks;
        if (authored.max_lines != 0) return error.ValueNodeLimitsLines;
        if (!(config.blink_half_period > 0) or !std.math.isFinite(config.blink_half_period)) return error.InvalidBlinkPeriod;
        const style = try engine.style(authored.style);
        const bar_count = @intFromBool(config.selection != null) + config.selection_more.len;
        if (bar_count > max_selection_bars) return error.TooManySelectionBars;
        const bars = try a.alloc(Id, bar_count);
        errdefer a.free(bars);
        if (config.selection) |first| bars[0] = first;
        @memcpy(bars[bars.len - config.selection_more.len ..], config.selection_more);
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
                .multiline = config.multiline,
                .filter_newlines = config.filter_newlines,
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
            .bars = bars,
            .bullet = config.mask orelse 0x2022,
            .masked = config.mask != null,
        };
    }

    pub fn deinit(i: *TextInput) void {
        i.a.free(i.bars);
        i.a.free(i.stops);
        i.a.free(i.storage);
        i.* = undefined;
    }

    pub fn value(i: *const TextInput) []const u8 {
        return i.editor.text();
    }

    /// Replace the text (no filter, no `changed` event; line breaks only in multi-line mode); the caret moves to the end.
    pub fn setValue(i: *TextInput, bytes: []const u8) void {
        _ = i.editor.setText(bytes);
        i.touch();
    }

    /// Ignored by a multi-line input.
    pub fn setMasked(i: *TextInput, on: bool) void {
        if (i.cfg.multiline) return;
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
        const multi = i.cfg.multiline;
        var want: ?f32 = null;
        switch (k) {
            .left => if (mods.ctrl) e.wordLeft(mods.shift) else e.moveLeft(mods.shift),
            .right => if (mods.ctrl) e.wordRight(mods.shift) else e.moveRight(mods.shift),
            .home => if (multi and !mods.ctrl) i.lineEdge(false, mods.shift) else e.home(mods.shift),
            .end => if (multi and !mods.ctrl) i.lineEdge(true, mods.shift) else e.end(mods.shift),
            .select_all => e.selectAll(),
            .backspace => {
                // At a line start the word jump would take the previous word with the break: delete just the break.
                const at_break = e.caret > 0 and e.text()[e.caret - 1] == '\n';
                if (mods.ctrl and !e.hasSelection() and !at_break) e.wordLeft(true);
                i.changed = e.backspace() or i.changed;
            },
            .delete => {
                const at_break = e.caret < e.len and e.text()[e.caret] == '\n';
                if (mods.ctrl and !e.hasSelection() and !at_break) e.wordRight(true);
                i.changed = e.delete() or i.changed;
            },
            .enter => {
                const submit = !multi or (if (i.cfg.submit_on_enter) !mods.shift else mods.ctrl);
                if (submit) i.submitted = true else i.changed = e.insert("\n") or i.changed;
            },
            .escape => i.canceled = true,
            .up, .down, .page_up, .page_down => if (multi) {
                want = i.moveVertical(k, mods.shift);
            } else return false,
            .tab, .space, .f2, .f10, .alt => return false,
        }
        i.touch();
        i.want_x = want;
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
        const slot = rt.slot(i.cfg.value) orelse return error.UnknownNode;
        const field = rt.slot(i.cfg.field orelse i.cfg.value) orelse return error.UnknownNode;
        // The value node scrolls, so a field that is the value node is tested in its parent's space.
        const hit = ui.emit.paintGeometry(rt, if (field == slot) rt.nodes[field].parent orelse field else field);
        if (!hit.visible or !rt.nodes[field].p.visible) return false;
        const local = hit.map.inverse(rt, x, y);
        const r = rt.nodes[field].rect;
        if (local[0] < r.x or local[1] < r.y or local[0] >= r.x + r.w or local[1] >= r.y + r.h) return false;
        i.setFocus(true);
        if (i.editor.composing()) return true;
        // Focus changes nothing the stops depend on, so the refresh above is still current. The value node's own paint
        // map includes its scroll, so the point comes out in the unscrolled layout space the stops are in.
        const origin = i.textOrigin();
        const point = ui.emit.paintGeometry(rt, slot).map.inverse(rt, x, y);
        const stops = i.stops[0..i.stop_count];
        const index = i.stopAt(stops, @as(f32, @floatCast(point[0])) - origin[0], @as(f32, @floatCast(point[1])) - origin[1]);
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
        i.want_x = null;
    }

    // The stop nearest to a point in the text's layout space: the line by y, then the stop by x with the line's shift.
    fn stopAt(i: *const TextInput, stops: []const caret.Stop, px: f32, py: f32) usize {
        var line = stops[stops.len - 1].line;
        for (stops) |stop| {
            if (py < stop.bottom) {
                line = stop.line;
                break;
            }
        }
        const shift = i.lineShift(line);
        var best: usize = 0;
        var distance = std.math.inf(f32);
        for (stops, 0..) |stop, k| {
            if (stop.line != line) continue;
            const d = @abs(stop.x + shift - px);
            if (d < distance) {
                distance = d;
                best = k;
            }
        }
        return best;
    }

    // Brings the nodes and stops up to date for a key that needs the layout; an error waits for the next frame call.
    fn ensureFresh(i: *TextInput) bool {
        if (!i.stale()) return true;
        i.refresh() catch |err| {
            i.deferred = err;
            return false;
        };
        return true;
    }

    // Up, Down, PageUp and PageDown: by visual line, keeping the preferred x. Returns it, or null when the layout failed.
    fn moveVertical(i: *TextInput, k: Key, extend: bool) ?f32 {
        if (!i.ensureFresh()) return null;
        const stops = i.stops[0..i.stop_count];
        const at = stops[caret.indexOfByte(stops, i.view.caret)];
        const want = i.want_x orelse i.lineShift(at.line) + at.x;
        const last: i64 = stops[stops.len - 1].line;
        const delta: i64 = switch (k) {
            .up => -1,
            .down => 1,
            .page_up => -i.pageLines(stops),
            .page_down => i.pageLines(stops),
            else => unreachable,
        };
        var target = @as(i64, at.line) + delta;
        if (target < 0 or target > last) {
            // An arrow past the first or last line, or a page from it, goes to the start or the end of the text.
            const arrow = k == .up or k == .down;
            const edge: i64 = if (target < 0) 0 else last;
            if (arrow or at.line == edge) {
                i.editor.moveTo(if (target < 0) 0 else i.editor.len, extend);
                return want;
            }
            target = edge;
        }
        const line: u32 = @intCast(target);
        const shift = i.lineShift(line);
        var best: usize = 0;
        var distance = std.math.inf(f32);
        for (stops, 0..) |stop, n| {
            if (stop.line != line) continue;
            const d = @abs(stop.x + shift - want);
            if (d < distance) {
                distance = d;
                best = n;
            }
        }
        i.editor.moveTo(stops[best].byte, extend);
        return want;
    }

    // The lines that fit the viewport, at least one.
    fn pageLines(i: *const TextInput, stops: []const caret.Stop) i64 {
        const n = i.cfg.screen.runtime.readNode(i.cfg.value).?;
        const line = stops[0].bottom - stops[0].top;
        const lines = @floor((n.rect.h - 2 * n.p.padding[1]) / @max(line, 0.01));
        return @max(1, @as(i64, @intFromFloat(@min(lines, 1e6))));
    }

    // Home and End of the visual line in multi-line mode.
    fn lineEdge(i: *TextInput, to_end: bool, extend: bool) void {
        if (!i.ensureFresh()) return;
        const stops = i.stops[0..i.stop_count];
        const at = caret.indexOfByte(stops, i.view.caret);
        const line = stops[at].line;
        var first = at;
        while (first > 0 and stops[first - 1].line == line) first -= 1;
        var last = at;
        while (last + 1 < stops.len and stops[last + 1].line == line) last += 1;
        if (!to_end) return i.editor.moveTo(stops[first].byte, extend);
        var target = last;
        const t = i.editor.text();
        const b = stops[last].byte;
        // A line that wraps ends before its hanging spaces; at any other soft break (inside a word, after a hyphen, between
        // CJK characters) it ends at the next line's start: without caret affinity the two are the same byte.
        if (last + 1 < stops.len and b < t.len and t[b] != '\n') {
            if (t[b] == ' ' or t[b] == '\t') {
                while (target > first and (t[stops[target - 1].byte] == ' ' or t[stops[target - 1].byte] == '\t')) target -= 1;
            } else target = last + 1;
        }
        i.editor.moveTo(stops[target].byte, extend);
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
        if (i.deferred) |err| {
            i.deferred = null;
            return err;
        }
        if (i.stale()) try i.refresh();
    }

    fn request(i: *const TextInput, bytes: []const u8) text.Request {
        const rt = &i.cfg.screen.runtime;
        const node = rt.readNode(i.cfg.value).?;
        const style = node.p.text.?;
        const wrapped = i.cfg.multiline and style.wrap == .word;
        // The runtime's own wrap width (it differs from the node's inner width for fit-width nodes), once it has shaped
        // the text; an empty text has no lines, so the inner width stands in.
        const inner = @max(0, node.rect.w - 2 * node.p.padding[0]);
        const width: f32 = if (node.text_cache[0]) |entry| entry.width orelse inner else inner;
        return .{
            .style = i.style,
            .text = bytes,
            .max_width = if (wrapped) width else null,
            .wrap = if (wrapped) .word else .none,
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

    // Move `node` so its left edge lands at layout-space x, top at y, under the text's scroll. Needs current layout.
    fn place(i: *TextInput, node: Id, x: f32, y: f32) Error!void {
        const rect = i.cfg.screen.runtime.readNode(node).?.rect;
        try i.cfg.screen.node(node).setPositionOffset(.{ x - i.scroll[0] - rect.x, y - i.scroll[1] - rect.y });
    }

    // The x of a stop for scrolling, in layout space. In a wrapped box the hanging whitespace of a line lies outside the wrap
    // width (at the far side in right-to-left text): it is not content, so it must not scroll the text.
    fn scrollX(i: *const TextInput, stop: caret.Stop, origin: f32) f32 {
        var x = stop.x;
        if (!std.math.isInf(i.wrap_width) and (x > i.wrap_width or x < 0) and hanging(i.view.text, stop.byte)) x = std.math.clamp(x, 0, i.wrap_width);
        return origin + i.lineShift(stop.line) + x;
    }

    // Whether the stop at `byte` is in a run of blanks that ends its line: on a blank, or at a line end after one.
    fn hanging(t: []const u8, byte: usize) bool {
        if (byte < t.len and (t[byte] == ' ' or t[byte] == '\t')) return true;
        return byte > 0 and byte <= t.len and (t[byte - 1] == ' ' or t[byte - 1] == '\t') and (byte == t.len or t[byte] == '\n');
    }

    // Scrolls the value node so the caret is inside its rect, and by no more than the text needs.
    fn updateScroll(i: *TextInput, stops: []const caret.Stop, at: caret.Stop, origin: [2]f32) Error!void {
        const rt = &i.cfg.screen.runtime;
        const n = rt.readNode(i.cfg.value).?;
        var next: [2]f32 = .{ 0, 0 };
        if (if (n.parent) |parent| rt.nodes[parent].p.clip else false) {
            const pad = n.p.padding;
            var lo: f32 = std.math.inf(f32);
            var hi: f32 = -std.math.inf(f32);
            for (stops) |stop| {
                const x = i.scrollX(stop, origin[0]);
                lo = @min(lo, x);
                hi = @max(hi, x);
            }
            const x = i.scrollX(at, origin[0]);
            const caret_w = if (i.cfg.caret) |node| @max(1, rt.readNode(node).?.rect.w) else 1;
            next[0] = fitAxis(i.scroll[0], lo, hi, n.rect.x + pad[0], n.rect.x + n.rect.w - pad[0], x, x + caret_w, i.cfg.scroll_margin, caret_w);
            if (i.cfg.multiline) next[1] = fitAxis(
                i.scroll[1],
                origin[1] + stops[0].top,
                origin[1] + stops[stops.len - 1].bottom,
                n.rect.y + pad[1],
                n.rect.y + n.rect.h - pad[1],
                origin[1] + at.top,
                origin[1] + at.bottom,
                0,
                0,
            );
        }
        // Whole canvas pixels keep the text sharp.
        i.scroll = .{ @round(next[0]), @round(next[1]) };
        try i.cfg.screen.node(i.cfg.value).setPositionOffset(.{ 0 - i.scroll[0], 0 - i.scroll[1] });
    }

    // The scroll that shows [view_lo, view_hi] of content spanning [lo, hi], starting from `s` and moving only as far as
    // needed to keep the box [c_lo, c_hi] `margin` inside. Never beyond the content's ends: the scroll stays within
    // [lo - view_lo, hi + end_pad - view_hi], where `end_pad` leaves room for the caret at the end. Zero while the
    // content fits.
    fn fitAxis(s: f32, lo: f32, hi: f32, view_lo: f32, view_hi: f32, c_lo: f32, c_hi: f32, margin: f32, end_pad: f32) f32 {
        if (hi - lo <= view_hi - view_lo) return 0;
        const m = @min(margin, (view_hi - view_lo) / 4);
        var r = s;
        if (c_lo - r < view_lo + m) r = c_lo - view_lo - m;
        if (c_hi - r > view_hi - m) r = c_hi - view_hi + m;
        return std.math.clamp(r, lo - view_lo, hi + end_pad - view_hi);
    }

    fn sameStops(i: *const TextInput, req: *const text.Request, em: f32) bool {
        const last = i.stop_key orelse return false;
        return req.text.len != 0 and last.style == req.style and last.scale == req.scale and last.direction == req.direction and
            last.line_height == req.line_height and last.halign == req.halign and last.max_width == (req.max_width orelse -1) and last.em == em and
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
            .max_width = req.max_width orelse -1,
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
        errdefer i.dirty = true;
        const screen = i.cfg.screen;
        const value_node = screen.runtime.readNode(i.cfg.value).?;
        var geometry = value_node.paint;
        geometry.tint = .white;
        geometry.parent_axes = false;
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
        i.wrap_width = req.max_width orelse std.math.inf(f32);
        const em = if (screen.runtime.readNode(i.cfg.value).?.text_block) |block| block.em else 0;
        if (!i.sameStops(&req, em)) {
            i.stop_count = (try i.engine.caretStops(&req, i.stops)).len;
            i.stops_computed += 1;
            i.rememberStops(&req, em);
        }
        const stops = i.stops[0..i.stop_count];
        const at = stops[caret.indexOfByte(stops, i.view.caret)];
        const origin = i.textOrigin();
        try i.updateScroll(stops, at, origin);
        if (i.cfg.caret) |node| {
            try i.place(
                node,
                @round(origin[0] + i.lineShift(at.line) + at.x + i.cfg.caret_offset[0]),
                origin[1] + at.top + i.cfg.caret_offset[1],
            );
        }
        try i.selectionBars(stops, origin);
        if (i.cfg.preedit) |node| try i.bar(node, stops, i.view.preedit, origin);
        if (i.cfg.placeholder) |node| try screen.node(node).set(.visible, i.view.text.len == 0 and !i.focused);
        i.markSeen();
    }

    // The advance of a space in the value node's style: how wide a selected line break on an empty line is drawn.
    fn spaceWidth(i: *TextInput) f32 {
        var out: [3]caret.Stop = undefined;
        var req = i.request(" x");
        req.max_width = null;
        req.wrap = .none;
        const stops = i.engine.caretStops(&req, &out) catch return 0;
        return if (stops.len >= 2) @max(0, stops[1].x - stops[0].x) else 0;
    }

    // The first line with any part below the top of the viewport.
    fn firstVisibleLine(i: *const TextInput, stops: []const caret.Stop, origin: [2]f32) u32 {
        const n = i.cfg.screen.runtime.readNode(i.cfg.value).?;
        const top = n.rect.y + n.p.padding[1] + i.scroll[1];
        for (stops) |stop| if (origin[1] + stop.bottom > top) return stop.line;
        return 0;
    }

    // One highlight bar per line of the selection that is in view, the rest hidden.
    fn selectionBars(i: *TextInput, stops: []const caret.Stop, origin: [2]f32) Error!void {
        if (i.bars.len == 0) return;
        var rects: [max_selection_bars]text.Rect = undefined;
        var lines: [max_selection_bars]u32 = undefined;
        const range = i.view.selection;
        const first: u32 = if (i.cfg.multiline) i.firstVisibleLine(stops, origin) else 0;
        const blank = if (i.cfg.multiline and range.start != range.end and std.mem.indexOfScalar(u8, i.view.text[range.start..range.end], '\n') != null) i.spaceWidth() else 0;
        const count = if (range.start == range.end) 0 else caret.selectionRectsFrom(stops, range.start, range.end, first, rects[0..i.bars.len], &lines, i.view.text, blank);
        for (i.bars, 0..) |node, k| {
            if (k < count) try i.placeBar(node, rects[k], lines[k], origin, false) else try i.cfg.screen.node(node).set(.visible, false);
        }
    }

    // A bar under the first line of `range`, hidden when empty.
    fn bar(i: *TextInput, node: Id, stops: []const caret.Stop, range: edit.Range, origin: [2]f32) Error!void {
        var rects: [1]text.Rect = undefined;
        var lines: [1]u32 = undefined;
        const shown = range.start != range.end and caret.selectionRectsFrom(stops, range.start, range.end, 0, &rects, &lines, "", 0) == 1;
        if (shown) try i.placeBar(node, rects[0], lines[0], origin, true) else try i.cfg.screen.node(node).set(.visible, false);
    }

    // Shows `node` over `r` (or along its bottom edge) on a line of the text.
    fn placeBar(i: *TextInput, node: Id, r: text.Rect, line: u32, origin: [2]f32, at_bottom: bool) Error!void {
        const handle = i.cfg.screen.node(node);
        try handle.set(.visible, true);
        // The width changes the node's rect, which in a mirrored layout moves its left edge.
        try handle.set(.w, .{ .px = r.w });
        _ = try i.cfg.screen.read(node);
        const y = if (at_bottom) r.y + r.h - i.cfg.screen.runtime.readNode(node).?.rect.h else r.y;
        try i.place(node, @round(origin[0] + i.lineShift(line) + r.x + i.cfg.caret_offset[0]), origin[1] + y + i.cfg.caret_offset[1]);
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
