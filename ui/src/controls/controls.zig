//! Controls for GabKit UI over a `Screen`: button, toggle, check box, radio button (grouped), tab group, scroll view,
//! text input focus and a generic draggable. A port of `gum/src/controls/ui.zig` onto node `Id`s. The host feeds
//! pointer, hover, wheel and key input and `step(dt)`; the controls write the visual states into the tree and queue
//! `Event`s that the caller drains with `poll`. Nothing calls back into host code.
//!
//! Binding is by the behavior names baked on a document (`.behaviors = .{ "button" }`, found on the node's document or
//! any base) or explicit `bind(id, kind)`. Two spellings select the same kinds; the one a document uses decides the
//! state names (`bind` tries the native names, then the Gum ones):
//!
//! | kind          | native behavior / category | Gum behavior / category                      |
//! |---------------|----------------------------|----------------------------------------------|
//! | button        | `button`                   | `ButtonBehavior` / `ButtonCategory`          |
//! | toggle        | `toggle`                   | `ToggleBehavior` / `ToggleCategory`          |
//! | check box     | `check_box`                | `CheckBoxBehavior` / `CheckBoxCategory`      |
//! | radio button  | `radio_button`             | `RadioButtonBehavior` / `RadioButtonCategory`|
//! | tab group     | `tab_group`                | a `TabCategory` category, no behavior        |
//! | scroll view   | `scroll_view`              | `ScrollViewerBehavior`                       |
//! | text input    | `text_input`               | `TextBoxBehavior`, `PasswordBoxBehavior`     |
//! | draggable     | `draggable`                | none                                         |
//!
//! States: native `enabled`, `highlighted`, `pushed`, `disabled`, `focused`; Gum `Enabled`, `Highlighted`, `Pushed`,
//! `Disabled`, `Focused`. Checked kinds append `_on`, `_off` or `_indeterminate` (`pushed_on`) or `On`, `Off`,
//! `Indeterminate` (`PushedOn`); a toggle has no indeterminate state and shows `off`. A missing category or state is
//! ignored, as Gum does; a missing `focused` state falls back to the hovered or enabled one. A tab group's category
//! holds `tab1`..`tabN` (Gum `Tab1`..`TabN`) and its tab buttons are nodes named `tab1`.. or `Tab1`.. below it; they
//! are bound as buttons. A scroll view needs a node named `Clip` (Gum `ClipContainerInstance`) holding one named
//! `Inner` (`InnerPanelInstance`); the inner panel is moved with `setPositionOffset`, so scrolling never relayouts.
//!
//! Rules carried over from Gum (`FrameworkElement.GetDesiredState`, `InteractiveGue`, `ButtonBase`):
//! * Desired state: disabled; pushed while a pointer pressed it and is still over it; focused; highlighted while a mouse
//!   hovers it and nothing is pressed (never for touch); else enabled.
//! * The handler is the frontmost node under the point; the control is its nearest bound ancestor-or-self. A click needs
//!   the release over the pressed control, which must be enabled. One pointer captures a control: a second pointer on a
//!   pressed button or a held scroll view is ignored until the first ends.
//! * A press that travels more than `Config.slop` (canvas pixels: the slop is scaled by the view's scale, so it is the
//!   same on a 1x and a 3x screen) over a scroll view becomes a scroll drag (inertia on release) and
//!   cancels the press under it. Over a draggable it becomes a drag (`drag_start`, `drag`..., `drag_end`) and cancels
//!   the press; a draggable pressed and released without travel clicks. A press owns its pointer until up or cancel,
//!   wherever the pointer goes.
//! * Toggle and check box flip `checked` (`three_state` cycles false, true, null); a radio button checks itself and
//!   unchecks the others with the same parent and group name (`setRadioGroup`, default "").
//!
//! Keyboard: focusable controls (button, toggle, check box, radio, tab, text input; not draggables, scroll views or
//! tab groups) form a chain in tree pre-order. `key` handles Tab and Shift+Tab, Enter and Space (activate), the arrow
//! keys within a radio group or tab group (the target is focused and checked or selected) and Escape (clears focus).
//! It returns whether it consumed the key. A press on a text input focuses it (inside a scroll view the focus and the
//! `pressed` event wait for the release, so a drag that starts on the field scrolls instead); a press anywhere else
//! drops the focus of a text input. Pointer presses do not focus other controls, so `focused` visuals mean keyboard
//! focus. Arrow keys skip disabled and hidden members of a radio or tab group.
//!
//! Text input: a node bound `text_input` is the field node of a `TextInput`. Wire it like this: on `focus_changed` for
//! that node call `TextInput.setFocus(event.focused)`; on `pressed` call `TextInput.tap(event.x, event.y)` for the
//! caret; while it is focused offer each key to `TextInput.key` first and call `Controls.key` only when it returns
//! false (Tab then moves focus; Escape cancels the input and `blur` ends the focus); text and IME go straight to
//! the `TextInput`. Call `blur` after `submitted` or `canceled` to drop the focus.
//!
//! Hit testing: `Config.hit_policy` is passed to every `Screen.hitTest`, so a host that lets some nodes (a transparent
//! overlay) pass input through uses the same policy here. Null is the plain frontmost-node test.
//!
//! Runtime items: call `bindTree` on an item's root after `Screen.addItem` and `forget` on it before (or after)
//! `Screen.removeItem`; `forget` drops the controls of the subtree and of every removed node, clears the focus, hover
//! and pressed pointers that pointed at them (a lost focus raises `focus_changed`) and their `setEnabled` flags. Without
//! it the dead controls stay in the table (never hit, never focusable) and only cost memory.
//!
//! Hot reload: `HotReload` swaps the screen in place and node ids are ordinals, so after a reload call `rebind` (from
//! the reload callback, or right after `check` reports `.reloaded`). It binds the new tree and carries `checked`,
//! `three_state`, the radio group name, the selected tab, the scroll offset, `setEnabled` flags and the focus over by
//! node path; what no longer exists is dropped. Pointers in flight are cancelled silently and queued events dropped. Re-do
//! `TextInput.init` yourself (see `Report.structure_changed`).
//!
//! Allocation: `init`, `bind`, `bindTree`, `forget`, `rebind`, `setRadioGroup` and the first `setEnabled(id, false)` of
//! a node allocate (a node's path is kept for `rebind`). Pointer, hover, wheel, key, `step`, `poll` and the setters
//! allocate nothing once the tree and its layout are warm; the event queue is a fixed ring (`Config.event_capacity`,
//! `dropped` counts overflow). The one exception is state recording for hot reload (`Tree.remember`), which may
//! allocate.

const std = @import("std");
const ui = @import("gk_ui");
const policy = @import("gk_ui_policy");
const input = policy.input;
const scroll = @import("scroll.zig");
const text_input = @import("text_input.zig");
const Allocator = std.mem.Allocator;
const Tree = ui.tree.Tree;
const Index = ui.tree.Index;
pub const Id = ui.host.Id;
pub const Key = text_input.Key;
pub const Mods = text_input.Mods;

pub const Error = ui.tree.Error || ui.layout.Error || error{
    /// `bind`: a scroll view needs its `Clip` and `Inner` nodes, a tab group at least `Tab1`.
    MissingParts,
};

pub const Kind = enum { button, toggle, check_box, radio_button, tab_group, scroll_view, text_input, draggable };

pub const EventKind = enum {
    /// Push on an enabled control.
    pressed,
    /// A press ended without a click: the pointer left the control, or it became a scroll drag or a drag.
    canceled,
    /// Click on a control (every kind but scroll view and tab group), also from Enter or Space.
    clicked,
    /// `checked` changed: `Event.checked` holds the new value.
    toggled,
    /// A radio button became the checked one of its group, or a tab was selected: `Event.index` is its position.
    selected,
    /// A control gained or lost keyboard focus: `Event.focused` says which.
    focus_changed,
    /// A press on a draggable moved past the slop. `x`, `y` is where it was pressed.
    drag_start,
    /// The pointer moved during a drag: `x`, `y` is its position, `dx`, `dy` the change since the previous drag event
    /// (since the press for the first one).
    drag,
    /// The drag ended at `x`, `y`; `canceled` is set when the pointer was taken away.
    drag_end,
};

pub const Event = struct {
    kind: EventKind,
    /// The control's node (the tab group node for a tab selection).
    node: Id,
    pointer: u32 = 0,
    /// Pointer position in drawable pixels, like `Screen.hitTest`; zero for keyboard events.
    x: f32 = 0,
    y: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    checked: ?bool = null,
    index: u32 = 0,
    focused: bool = false,
    canceled: bool = false,
};

pub const Device = enum {
    /// Hover highlights controls (`highlighted` state).
    mouse,
    /// A finger is over nothing unless it is down; no hover.
    touch,
};

pub const Config = struct {
    /// Pointer travel in canvas pixels (multiplied by the view's scale for the drawable-pixel pointer) after which a
    /// press over a scroll view or draggable becomes a drag.
    slop: f32 = 10,
    /// Passed to every hit test, like the policy a host gives `Screen.hitTest`. Null hits the frontmost node.
    hit_policy: ?ui.hit.Policy = null,
    scroll: scroll.Config = .{},
    device: Device = .touch,
    /// Events held between `poll` calls; further events are dropped and counted in `Controls.dropped`.
    event_capacity: usize = 64,
};

const max_pointers = 4;

const Dialect = enum { auto, native, gum };
const Base = enum { enabled, highlighted, pushed, disabled, focused };
const Visual = struct { base: Base, checked: ?bool };

const Control = struct {
    id: Id,
    kind: Kind,
    dialect: Dialect,
    checked: ?bool = false,
    three_state: bool = false,
    /// Owned when non-empty.
    group: []const u8 = "",
    /// Owned when non-empty.
    tabs: []Id = &.{},
    selected: ?u32 = null,
    clip: Id = 0,
    inner: Id = 0,
    scroll: scroll.Model = .{},
    applied: ?Visual = null,
    /// The document lacks the `focused` state for this `checked` value (false, true, null): focus shows as hover or
    /// enabled instead.
    no_focused: [3]bool = .{ false, false, false },
    /// Bound with `bind`, not by a behavior name: `rebind` binds it again.
    explicit: bool = false,
    /// Set while `rebind` carries values over, so one new node takes values from one old control only.
    carried: bool = false,
    /// The node's path from the root for `rebind`; null for runtime items. Owned when non-empty.
    path: ?[]const u8 = null,
    /// Set while `forget` compacts the list.
    drop: bool = false,
};

/// `setEnabled` state of a node, by id: ids carry a generation, so an entry of a removed item never matches a new one.
const Flag = struct { path: ?[]const u8, off: bool };

const Slot = struct {
    id: u32 = 0,
    active: bool = false,
    tracker: input.Tracker = undefined,
    press: ?u32 = null,
    over: bool = false,
    scroll: ?u32 = null,
    scrolling: bool = false,
    drag: ?u32 = null,
    dragging: bool = false,
    /// The press is on a text input inside a scroll view: focus and `pressed` wait for the release.
    deferred: bool = false,
    last_x: f32 = 0,
    last_y: f32 = 0,
};

pub const Controls = struct {
    gpa: Allocator,
    screen: *ui.Screen,
    cfg: Config,
    list: std.ArrayList(Control) = .empty,
    by_id: std.AutoHashMapUnmanaged(Id, u32) = .empty,
    /// Nodes `setEnabled` was called on with false, and how many of them are off now; their subtrees are disabled with them.
    flags: std.AutoHashMapUnmanaged(Id, Flag) = .empty,
    off_count: usize = 0,
    slots: [max_pointers]Slot = @splat(.{}),
    hover_ctl: ?u32 = null,
    focus_ctl: ?u32 = null,
    time: f32 = 0,
    events: []Event,
    head: usize = 0,
    len: usize = 0,
    /// Events lost because the queue was full.
    dropped: usize = 0,

    /// Binds every control the document's behaviors name, applies the initial visual states and allocates the event
    /// queue. `screen` must outlive the controls and not move.
    pub fn init(gpa: Allocator, screen: *ui.Screen, cfg: Config) Error!Controls {
        var c: Controls = .{ .gpa = gpa, .screen = screen, .cfg = cfg, .events = &.{} };
        errdefer c.deinit();
        c.events = try gpa.alloc(Event, @max(cfg.event_capacity, 1));
        try c.bindTree(screen.runtime.publicId(0));
        try c.refreshAll();
        try c.finish();
        return c;
    }

    pub fn deinit(c: *Controls) void {
        for (c.list.items) |*ctl| c.release(ctl);
        c.list.deinit(c.gpa);
        c.by_id.deinit(c.gpa);
        var it = c.flags.valueIterator();
        while (it.next()) |f| c.freePath(f.path);
        c.flags.deinit(c.gpa);
        if (c.events.len != 0) c.gpa.free(c.events);
        c.* = undefined;
    }

    fn freePath(c: *Controls, path: ?[]const u8) void {
        if (path) |p| if (p.len != 0) c.gpa.free(@constCast(p));
    }

    /// Frees what a control owns.
    fn release(c: *Controls, ctl: *Control) void {
        c.freePath(ctl.path);
        if (ctl.tabs.len != 0) c.gpa.free(ctl.tabs);
        if (ctl.group.len != 0) c.gpa.free(@constCast(ctl.group));
        ctl.* = undefined;
    }

    /// The node's path from the root, `/` separated, for `rebind`; null for runtime items, whose ids are not stable.
    fn pathOf(c: *Controls, index: Index) Allocator.Error!?[]const u8 {
        const rt = &c.screen.runtime;
        if (index >= rt.static_count) return null;
        var len: usize = 0;
        var cur = index;
        while (rt.nodes[cur].parent) |parent| : (cur = parent) len += rt.nodes[cur].p.name.len + 1;
        if (len == 0) return "";
        const buf = try c.gpa.alloc(u8, len - 1);
        var end = buf.len;
        cur = index;
        while (rt.nodes[cur].parent) |parent| : (cur = parent) {
            const name = rt.nodes[cur].p.name;
            end -= name.len;
            @memcpy(buf[end..][0..name.len], name);
            if (end > 0) {
                end -= 1;
                buf[end] = '/';
            }
        }
        return buf;
    }

    // ── events ───────────────────────────────────────────────────────────────────────────────

    /// Next queued event, oldest first.
    pub fn poll(c: *Controls) ?Event {
        if (c.len == 0) return null;
        const e = c.events[c.head];
        c.head = (c.head + 1) % c.events.len;
        c.len -= 1;
        return e;
    }

    pub fn clearEvents(c: *Controls) void {
        c.head = 0;
        c.len = 0;
    }

    fn emit(c: *Controls, e: Event) void {
        if (c.len == c.events.len) {
            c.dropped += 1;
            return;
        }
        c.events[(c.head + c.len) % c.events.len] = e;
        c.len += 1;
    }

    // ── binding ──────────────────────────────────────────────────────────────────────────────

    const Named = struct { []const u8, Kind, Dialect };
    const behavior_names = [_]Named{
        .{ "button", .button, .native },
        .{ "toggle", .toggle, .native },
        .{ "check_box", .check_box, .native },
        .{ "radio_button", .radio_button, .native },
        .{ "tab_group", .tab_group, .native },
        .{ "scroll_view", .scroll_view, .native },
        .{ "text_input", .text_input, .native },
        .{ "draggable", .draggable, .native },
        .{ "ButtonBehavior", .button, .gum },
        .{ "ToggleBehavior", .toggle, .gum },
        .{ "CheckBoxBehavior", .check_box, .gum },
        .{ "RadioButtonBehavior", .radio_button, .gum },
        .{ "ScrollViewerBehavior", .scroll_view, .gum },
        .{ "TextBoxBehavior", .text_input, .gum },
        .{ "PasswordBoxBehavior", .text_input, .gum },
    };

    fn behaviorFor(rt: *const Tree, index: Index) ?struct { Kind, Dialect } {
        var doc = rt.nodes[index].state_doc;
        while (doc) |d| {
            const document = rt.model.documents[d];
            for (document.behaviors) |name| {
                for (behavior_names) |known| if (std.mem.eql(u8, known[0], name)) return .{ known[1], known[2] };
            }
            if (index != 0) for (document.states) |category| {
                if (std.mem.eql(u8, category.name, "TabCategory")) return .{ .tab_group, .gum };
            };
            doc = document.base orelse rt.model.nodes[document.root].component;
        }
        return null;
    }

    /// Binds the controls of the subtree of `root` by their documents' behavior names. A node already bound is kept.
    /// Call it for a runtime item after `Screen.addItem`.
    pub fn bindTree(c: *Controls, root: Id) Error!void {
        const rt = &c.screen.runtime;
        const start = rt.slot(root) orelse return error.UnknownNode;
        var i: ?Index = start;
        while (i) |index| : (i = nextInSubtree(rt, start, index)) {
            const found = behaviorFor(rt, index) orelse continue;
            c.bindWith(rt.publicId(index), found[0], found[1], false) catch |err| switch (err) {
                error.MissingParts => {},
                else => return err,
            };
        }
    }

    /// Binds `id` as control `kind` (a node bound twice is kept as it was). Fails with `MissingParts` when a scroll
    /// view or tab group lacks the nodes it needs.
    pub fn bind(c: *Controls, id: Id, kind: Kind) Error!void {
        try c.bindWith(id, kind, .auto, true);
    }

    fn bindWith(c: *Controls, id: Id, kind: Kind, dialect: Dialect, explicit: bool) Error!void {
        const rt = &c.screen.runtime;
        const index = rt.slot(id) orelse return error.UnknownNode;
        if (c.by_id.contains(id)) return;
        const mark = c.list.items.len;
        const path = try c.pathOf(index);
        c.list.append(c.gpa, .{ .id = id, .kind = kind, .dialect = dialect, .path = path, .explicit = explicit }) catch |err| {
            c.freePath(path);
            return err;
        };
        // Whatever fails below, the entries from `mark` on (this control and any tab buttons) go again.
        errdefer c.truncateTo(mark);
        try c.by_id.put(c.gpa, id, @intCast(mark));
        switch (kind) {
            .scroll_view => {
                const clip = findNamed(rt, index, "Clip", "ClipContainerInstance") orelse return error.MissingParts;
                const inner = findNamed(rt, clip, "Inner", "InnerPanelInstance") orelse
                    findNamed(rt, index, "Inner", "InnerPanelInstance") orelse return error.MissingParts;
                c.list.items[mark].clip = rt.publicId(clip);
                c.list.items[mark].inner = rt.publicId(inner);
            },
            .tab_group => {
                var tabs: std.ArrayList(Id) = .empty;
                errdefer tabs.deinit(c.gpa);
                var n: usize = 1;
                while (true) : (n += 1) {
                    var native: [16]u8 = undefined;
                    var gum: [16]u8 = undefined;
                    const a = std.fmt.bufPrint(&native, "tab{d}", .{n}) catch break;
                    const b = std.fmt.bufPrint(&gum, "Tab{d}", .{n}) catch break;
                    const tab = findNamed(rt, index, a, b) orelse break;
                    try tabs.append(c.gpa, rt.publicId(tab));
                }
                if (tabs.items.len == 0) return error.MissingParts;
                c.list.items[mark].tabs = try tabs.toOwnedSlice(c.gpa);
            },
            else => {},
        }
        try c.warm(&c.list.items[mark]);
        for (c.list.items[mark].tabs) |tab| try c.bindWith(tab, .button, .auto, false);
    }

    /// Drops the controls from index `n` on, as a failed bind does.
    fn truncateTo(c: *Controls, n: usize) void {
        while (c.list.items.len > n) {
            var ctl = c.list.pop().?;
            _ = c.by_id.remove(ctl.id);
            c.release(&ctl);
        }
    }

    /// Grows the tree's state scratch buffers to the largest selection this control makes, so pointer and key input
    /// never allocates. Missing states are fine.
    fn warm(c: *Controls, ctl: *Control) Error!void {
        const rt = &c.screen.runtime;
        var buf: [64]u8 = undefined;
        for ([_]Dialect{ .native, .gum }) |dialect| {
            for (std.enums.values(Base)) |base| for ([_]?bool{ false, true, null }) |value| {
                const named = names(ctl.kind, dialect, .{ .base = base, .checked = value }, &buf) orelse continue;
                rt.checkState(ctl.id, named[0], named[1]) catch |err| switch (err) {
                    error.UnknownState, error.UnknownNode => {},
                    else => return err,
                };
            };
        }
        if (ctl.kind == .tab_group) for (ctl.tabs, 0..) |_, i| {
            inline for (.{ Dialect.native, Dialect.gum }) |dialect| {
                const named = tabState(dialect, i, &buf);
                rt.checkState(ctl.id, named[0], named[1]) catch |err| switch (err) {
                    error.UnknownState, error.UnknownNode => {},
                    else => return err,
                };
            }
        };
    }

    /// Pre-order successor inside the subtree of `root`.
    fn nextInSubtree(rt: *const Tree, root: Index, index: Index) ?Index {
        if (rt.nodes[index].first) |child| return child;
        var cur = index;
        while (cur != root) {
            if (rt.nodes[cur].next) |sibling| return sibling;
            cur = rt.nodes[cur].parent orelse return null;
        }
        return null;
    }

    /// First descendant of `root` (not `root`) named `a` or `b`, in pre-order.
    fn findNamed(rt: *const Tree, root: Index, a: []const u8, b: []const u8) ?Index {
        var i = nextInSubtree(rt, root, root);
        while (i) |index| : (i = nextInSubtree(rt, root, index)) {
            const name = rt.nodes[index].p.name;
            if (std.mem.eql(u8, name, a) or std.mem.eql(u8, name, b)) return index;
        }
        return null;
    }

    fn controlOf(c: *const Controls, id: Id) ?u32 {
        return c.by_id.get(id);
    }

    /// The kind a node is bound as.
    pub fn kindOf(c: *const Controls, id: Id) ?Kind {
        return c.list.items[c.controlOf(id) orelse return null].kind;
    }

    fn isPressable(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .text_input, .draggable => true,
            .tab_group, .scroll_view => false,
        };
    }

    fn isFocusKind(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .text_input => true,
            else => false,
        };
    }

    /// Nearest control of a pressable kind at or above the handler node.
    fn findPress(c: *const Controls, handler: Id) ?u32 {
        return c.findUp(handler, null);
    }

    fn findScroll(c: *const Controls, handler: Id) ?u32 {
        return c.findUp(handler, .scroll_view);
    }

    fn findUp(c: *const Controls, handler: Id, only: ?Kind) ?u32 {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(handler);
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            const k = c.list.items[ci].kind;
            if (if (only) |want| k == want else isPressable(k)) return ci;
        }
        return null;
    }

    fn hitAt(c: *Controls, x: f32, y: f32) Error!?Id {
        return c.screen.hitTest(x, y, c.cfg.hit_policy);
    }

    fn pressUnder(c: *Controls, x: f32, y: f32) Error!?u32 {
        const h = try c.hitAt(x, y) orelse return null;
        return c.findPress(h);
    }

    /// The control a press at (`x`, `y`) would go to, for cursor shapes and tooltips.
    pub fn controlAt(c: *Controls, x: f32, y: f32) Error!?Id {
        return c.list.items[try c.pressUnder(x, y) orelse return null].id;
    }

    // ── pointer input ────────────────────────────────────────────────────────────────────────

    fn slotFor(c: *Controls, id: u32) ?*Slot {
        for (&c.slots) |*s| if (s.active and s.id == id) return s;
        return null;
    }

    fn pos(x: f32, y: f32) input.Vec2 {
        return .{ .x = x, .y = y };
    }

    /// A pointer went down at (`x`, `y`) in drawable pixels. `id` names the pointer until `pointerUp` or `pointerCancel`.
    pub fn pointerDown(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        if (c.slotFor(id) != null) try c.pointerCancel(id);
        const s = for (&c.slots) |*s| {
            if (!s.active) break s;
        } else return;
        // The hit test lays the tree out first, so the scale is current for the slop.
        const handler = try c.hitAt(x, y);
        const slop = c.cfg.slop * c.screen.runtime.scale;
        s.* = .{ .id = id, .active = true, .last_x = x, .last_y = y };
        s.tracker = input.Tracker.init(.{
            .max_tap_distance = slop,
            .max_tap_time = 0.3,
            .min_swipe_distance = slop,
            .max_swipe_time = 0.5,
            .move_threshold = slop * slop,
        });
        s.tracker.down(pos(x, y), c.time, false);
        var target: ?u32 = null;
        if (handler) |h| {
            // A control captures one pointer: a second pointer on a pressed button or a held scroll view is ignored
            // until the first releases or cancels, so one press is at most one click and a drag has one driver.
            if (c.findPress(h)) |p| if (c.enabled(c.list.items[p].id) and !c.isCaptured(p, null)) {
                target = p;
                s.press = p;
                s.over = true;
                if (c.list.items[p].kind == .draggable) s.drag = p;
            };
            if (s.drag == null) if (c.findScroll(h)) |sc| if (c.enabled(c.list.items[sc].id) and !c.isCaptured(null, sc)) {
                s.scroll = sc;
                c.list.items[sc].scroll.stop();
            };
            if (target) |p| if (c.list.items[p].kind == .text_input) {
                // Inside a scroll view the press may become a scroll: focus and `pressed` wait for the release.
                if (s.scroll != null) s.deferred = true else try c.setFocus(p);
            };
        }
        if (c.focus_ctl) |f| if (c.list.items[f].kind == .text_input and target != f) try c.setFocus(null);
        if (target) |p| if (!s.deferred) c.emit(.{ .kind = .pressed, .node = c.list.items[p].id, .pointer = id, .x = x, .y = y });
        try c.refreshAll();
        try c.finish();
    }

    /// A pressed pointer moved. A pointer that is not down is ignored: use `hover` for the mouse.
    pub fn pointerMove(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        const under = try c.pressUnder(x, y);
        if (c.cfg.device == .mouse) c.hover_ctl = under;
        if (c.slotFor(id)) |s| {
            s.tracker.move(pos(x, y), c.time);
            s.over = if (s.press) |p| under == p else false;
            if (s.drag != null and !s.dragging and s.tracker.isMoved()) {
                s.dragging = true;
                s.last_x = s.tracker.start.x;
                s.last_y = s.tracker.start.y;
                const p = s.drag.?;
                s.press = null;
                s.over = false;
                const node = c.list.items[p].id;
                c.emit(.{ .kind = .canceled, .node = node, .pointer = id, .x = x, .y = y });
                c.emit(.{ .kind = .drag_start, .node = node, .pointer = id, .x = s.last_x, .y = s.last_y });
            }
            if (s.dragging) {
                c.emit(.{ .kind = .drag, .node = c.list.items[s.drag.?].id, .pointer = id, .x = x, .y = y, .dx = x - s.last_x, .dy = y - s.last_y });
                s.last_x = x;
                s.last_y = y;
            }
            if (!s.scrolling and s.scroll != null and s.tracker.isMoved()) {
                s.scrolling = true;
                s.last_x = s.tracker.start.x;
                s.last_y = s.tracker.start.y;
                c.list.items[s.scroll.?].scroll.beginDrag();
                if (s.press) |p| {
                    s.press = null;
                    s.over = false;
                    if (!s.deferred) c.emit(.{ .kind = .canceled, .node = c.list.items[p].id, .pointer = id, .x = x, .y = y });
                }
            }
            if (s.scrolling) {
                const scale = c.screen.runtime.scale;
                c.list.items[s.scroll.?].scroll.drag((x - s.last_x) / scale, (y - s.last_y) / scale);
                s.last_x = x;
                s.last_y = y;
            }
        }
        try c.refreshAll();
        try c.finish();
    }

    pub fn pointerUp(c: *Controls, id: u32, x: f32, y: f32) Error!void {
        const under = try c.pressUnder(x, y);
        if (c.slotFor(id)) |s| {
            _ = s.tracker.up(pos(x, y), c.time);
            s.active = false;
            if (s.dragging) {
                c.emit(.{ .kind = .drag_end, .node = c.list.items[s.drag.?].id, .pointer = id, .x = x, .y = y });
            } else if (s.scrolling) {
                c.list.items[s.scroll.?].scroll.release(c.cfg.scroll);
            } else if (s.press) |p| {
                const ctl = &c.list.items[p];
                if (under == p and c.enabled(ctl.id)) {
                    if (s.deferred) {
                        try c.setFocus(p);
                        c.emit(.{ .kind = .pressed, .node = ctl.id, .pointer = id, .x = x, .y = y });
                    }
                    try c.activate(p, id, x, y);
                } else if (!s.deferred) c.emit(.{ .kind = .canceled, .node = ctl.id, .pointer = id, .x = x, .y = y });
            }
        }
        if (c.cfg.device == .mouse) c.hover_ctl = under;
        try c.refreshAll();
        try c.finish();
    }

    /// The pointer was taken away (window focus lost, gesture stolen): no click, no fling.
    pub fn pointerCancel(c: *Controls, id: u32) Error!void {
        if (c.slotFor(id)) |s| {
            s.tracker.cancel();
            s.active = false;
            if (s.scrolling) {
                const m = &c.list.items[s.scroll.?].scroll;
                m.dragging = false;
                m.stop();
            }
            if (s.dragging) c.emit(.{ .kind = .drag_end, .node = c.list.items[s.drag.?].id, .pointer = id, .x = s.last_x, .y = s.last_y, .canceled = true });
            if (s.press) |p| if (!s.deferred) c.emit(.{ .kind = .canceled, .node = c.list.items[p].id, .pointer = id });
        }
        try c.refreshAll();
        try c.finish();
    }

    /// A mouse with no button down is at (`x`, `y`): highlights the control under it. Ignored for touch.
    pub fn hover(c: *Controls, x: f32, y: f32) Error!void {
        if (c.cfg.device != .mouse) return;
        c.hover_ctl = try c.pressUnder(x, y);
        try c.refreshAll();
    }

    /// The mouse left the window.
    pub fn hoverLeave(c: *Controls) Error!void {
        c.hover_ctl = null;
        try c.refreshAll();
    }

    pub fn setDevice(c: *Controls, device: Device) Error!void {
        c.cfg.device = device;
        if (device == .touch) c.hover_ctl = null;
        try c.refreshAll();
    }

    /// Scrolls the scroll view under (`x`, `y`) by (`dx`, `dy`) canvas pixels, positive towards the end of the
    /// content (a mouse wheel notch is typically `-notches * 48`).
    pub fn wheel(c: *Controls, x: f32, y: f32, dx: f32, dy: f32) Error!void {
        const h = try c.hitAt(x, y) orelse return;
        const sc = c.findScroll(h) orelse return;
        if (!c.enabled(c.list.items[sc].id)) return;
        const m = &c.list.items[sc].scroll;
        m.scrollTo(m.x + dx, m.y + dy);
        try c.finish();
    }

    // ── activation ───────────────────────────────────────────────────────────────────────────

    fn activate(c: *Controls, ci: u32, pointer: u32, x: f32, y: f32) Error!void {
        const ctl = &c.list.items[ci];
        switch (ctl.kind) {
            .tab_group, .scroll_view => {},
            .text_input, .draggable => c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y }),
            .button => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                try c.selectTabFor(ctl.id);
            },
            .toggle, .check_box => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                const next: ?bool = if (ctl.three_state)
                    (if (ctl.checked == false) true else if (ctl.checked == true) null else false)
                else
                    ctl.checked != true;
                try c.setCheckedAt(ci, next);
            },
            .radio_button => {
                c.emit(.{ .kind = .clicked, .node = ctl.id, .pointer = pointer, .x = x, .y = y });
                try c.setCheckedAt(ci, true);
            },
        }
    }

    fn isWithin(rt: *const Tree, node: Id, ancestor: Id) bool {
        const top = rt.slot(ancestor) orelse return false;
        var cur: ?Index = rt.slot(node);
        while (cur) |index| : (cur = rt.nodes[index].parent) if (index == top) return true;
        return false;
    }

    fn selectTabFor(c: *Controls, button: Id) Error!void {
        const rt = &c.screen.runtime;
        for (c.list.items, 0..) |g, gi| {
            if (g.kind != .tab_group) continue;
            for (g.tabs, 0..) |t, i| if (isWithin(rt, button, t)) {
                try c.selectTabAt(@intCast(gi), @intCast(i));
                return;
            };
        }
    }

    fn tabState(dialect: Dialect, i: usize, buf: *[64]u8) struct { []const u8, []const u8 } {
        const state = (if (dialect == .gum) std.fmt.bufPrint(buf, "Tab{d}", .{i + 1}) else std.fmt.bufPrint(buf, "tab{d}", .{i + 1})) catch unreachable;
        return .{ if (dialect == .gum) "TabCategory" else "tab_group", state };
    }

    fn selectTabAt(c: *Controls, gi: u32, i: u32) Error!void {
        const g = &c.list.items[gi];
        if (g.selected == i) return;
        g.selected = i;
        var buf: [64]u8 = undefined;
        for (candidates(g.dialect)) |dialect| {
            const named = tabState(dialect, i, &buf);
            if (try c.setState(g.id, named[0], named[1])) {
                if (g.dialect == .auto) g.dialect = dialect;
                break;
            }
        }
        c.emit(.{ .kind = .selected, .node = g.id, .index = i });
    }

    fn parentOf(c: *const Controls, id: Id) ?Index {
        const rt = &c.screen.runtime;
        return rt.nodes[rt.slot(id) orelse return null].parent;
    }

    fn sameGroup(c: *const Controls, a: *const Control, b: *const Control) bool {
        return a.kind == .radio_button and b.kind == .radio_button and c.parentOf(a.id) == c.parentOf(b.id) and
            std.mem.eql(u8, a.group, b.group);
    }

    fn setCheckedAt(c: *Controls, ci: u32, v: ?bool) Error!void {
        const ctl = &c.list.items[ci];
        if (ctl.checked == v) return;
        ctl.checked = v;
        ctl.applied = null;
        const node = ctl.id;
        var index: u32 = 0;
        if (ctl.kind == .radio_button and v == true) {
            // position within the group in tree order, then uncheck the others
            var before: u32 = 0;
            var seen_self = false;
            for (c.list.items, 0..) |*o, oi| {
                if (oi == ci) {
                    seen_self = true;
                    continue;
                }
                if (!c.sameGroup(&c.list.items[ci], o)) continue;
                if (!seen_self) before += 1;
                if (o.checked == true) try c.setCheckedAt(@intCast(oi), false);
            }
            index = before;
        }
        c.emit(.{ .kind = .toggled, .node = node, .checked = v });
        if (c.list.items[ci].kind == .radio_button and v == true) c.emit(.{ .kind = .selected, .node = node, .index = index });
    }

    // ── keyboard and focus ───────────────────────────────────────────────────────────────────

    /// Handles a key press; returns whether it was consumed. See the module comment for the keys.
    pub fn key(c: *Controls, k: Key, mods: Mods) Error!bool {
        try c.validateFocus();
        if (k == .tab) return c.moveFocus(mods.shift);
        const f = c.focus_ctl orelse return false;
        const ctl = &c.list.items[f];
        if (k == .escape) {
            try c.setFocus(null);
            return true;
        }
        if (ctl.kind == .text_input) return false;
        switch (k) {
            .enter, .space => {
                try c.activate(f, 0, 0, 0);
                try c.refreshAll();
                try c.finish();
                return true;
            },
            .left, .up => return c.arrow(f, true),
            .right, .down => return c.arrow(f, false),
            else => return false,
        }
    }

    /// The focused control's node.
    pub fn focused(c: *const Controls) ?Id {
        const id = c.list.items[c.focus_ctl orelse return null].id;
        return if (c.screen.runtime.slot(id) != null) id else null;
    }

    /// Focuses a bound, enabled, visible, focusable control. Returns whether it took the focus.
    pub fn focus(c: *Controls, id: Id) Error!bool {
        const ci = c.controlOf(id) orelse return false;
        if (!c.focusable(ci)) return false;
        try c.setFocus(ci);
        return true;
    }

    /// Drops the focus (a text input's included).
    pub fn blur(c: *Controls) Error!void {
        try c.setFocus(null);
    }

    fn setFocus(c: *Controls, ci: ?u32) Error!void {
        if (c.focus_ctl == ci) return;
        if (c.focus_ctl) |old| c.emit(.{ .kind = .focus_changed, .node = c.list.items[old].id });
        c.focus_ctl = ci;
        if (ci) |now| c.emit(.{ .kind = .focus_changed, .node = c.list.items[now].id, .focused = true });
        try c.refreshAll();
    }

    fn visible(c: *const Controls, id: Id) bool {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(id);
        if (cur == null) return false;
        while (cur) |index| : (cur = rt.nodes[index].parent) if (!rt.nodes[index].p.visible) return false;
        return true;
    }

    fn focusable(c: *const Controls, ci: u32) bool {
        const ctl = &c.list.items[ci];
        return isFocusKind(ctl.kind) and c.enabled(ctl.id) and c.visible(ctl.id);
    }

    fn validateFocus(c: *Controls) Error!void {
        if (c.focus_ctl) |f| if (!c.focusable(f)) try c.setFocus(null);
    }

    fn preorderNext(rt: *const Tree, index: Index) ?Index {
        return nextInSubtree(rt, 0, index);
    }

    fn moveFocus(c: *Controls, back: bool) Error!bool {
        const rt = &c.screen.runtime;
        var first: ?u32 = null;
        var last: ?u32 = null;
        var before: ?u32 = null;
        var after: ?u32 = null;
        var seen = false;
        var i: ?Index = 0;
        while (i) |index| : (i = preorderNext(rt, index)) {
            const ci = c.by_id.get(rt.publicId(index)) orelse continue;
            if (!c.focusable(ci)) continue;
            if (first == null) first = ci;
            last = ci;
            if (c.focus_ctl == ci) {
                seen = true;
            } else if (!seen) {
                before = ci;
            } else if (after == null) after = ci;
        }
        const target = if (back) before orelse last else after orelse first;
        const t = target orelse return false;
        try c.setFocus(t);
        return true;
    }

    /// Moves within the radio group or tab group of control `f`. `back` goes to the previous member.
    fn arrow(c: *Controls, f: u32, back: bool) Error!bool {
        const rt = &c.screen.runtime;
        const cur = &c.list.items[f];
        if (cur.kind == .radio_button) {
            const parent = rt.nodes[rt.slot(cur.id) orelse return false].parent orelse return false;
            var prev: ?u32 = null;
            var next: ?u32 = null;
            var first: ?u32 = null;
            var last: ?u32 = null;
            var seen = false;
            var child = rt.nodes[parent].first;
            while (child) |index| : (child = rt.nodes[index].next) {
                const ci = c.by_id.get(rt.publicId(index)) orelse continue;
                if (!c.sameGroup(cur, &c.list.items[ci]) or !c.focusable(ci)) continue;
                if (first == null) first = ci;
                last = ci;
                if (ci == f) {
                    seen = true;
                } else if (!seen) {
                    prev = ci;
                } else if (next == null) next = ci;
            }
            const t = (if (back) prev orelse last else next orelse first) orelse return false;
            try c.setFocus(t);
            try c.setCheckedAt(t, true);
            try c.refreshAll();
            return true;
        }
        for (c.list.items, 0..) |g, gi| {
            if (g.kind != .tab_group) continue;
            const at = for (g.tabs, 0..) |t, i| {
                if (isWithin(rt, cur.id, t)) break i;
            } else continue;
            // The next enabled, visible tab in that direction, wrapping; the tab itself is not a candidate.
            const count = g.tabs.len;
            var hop: usize = 1;
            while (hop < count) : (hop += 1) {
                const n = if (back) (at + count - hop) % count else (at + hop) % count;
                const tab = c.controlOf(g.tabs[n]) orelse continue;
                if (!c.focusable(tab)) continue;
                try c.setFocus(tab);
                try c.selectTabAt(@intCast(gi), @intCast(n));
                return true;
            }
            return false;
        }
        return false;
    }

    // ── lifetime of bindings ─────────────────────────────────────────────────────────────────

    /// The new index of control `old` once the dropped ones are gone, or null when it is dropped itself.
    fn survivor(c: *const Controls, old: ?u32) ?u32 {
        const o = old orelse return null;
        if (c.list.items[o].drop) return null;
        var before: u32 = 0;
        for (c.list.items[0..o]) |ctl| before += @intFromBool(ctl.drop);
        return o - before;
    }

    /// Unbinds the controls in the subtree of `root` and every control whose node is gone, with their `setEnabled`
    /// flags; clears the focus, hover and pressed pointers that pointed at them (a lost focus raises `focus_changed`).
    /// Call it for a runtime item before `Screen.removeItem`, or after it (then `root` is stale and only the dead
    /// controls go). The controls that stay keep their order.
    pub fn forget(c: *Controls, root: Id) Error!void {
        const rt = &c.screen.runtime;
        const live_root = rt.slot(root) != null;
        var any = false;
        for (c.list.items) |*ctl| {
            ctl.drop = rt.slot(ctl.id) == null or (live_root and isWithin(rt, ctl.id, root));
            any = any or ctl.drop;
        }
        var again = true;
        while (again) {
            again = false;
            var it = c.flags.iterator();
            while (it.next()) |e| {
                if (rt.slot(e.key_ptr.*) != null and !(live_root and isWithin(rt, e.key_ptr.*, root))) continue;
                if (e.value_ptr.off) c.off_count -= 1;
                c.freePath(e.value_ptr.path);
                c.flags.removeByPtr(e.key_ptr);
                again = true;
                break;
            }
        }
        if (!any) return;
        if (c.focus_ctl) |f| if (c.list.items[f].drop) c.emit(.{ .kind = .focus_changed, .node = c.list.items[f].id });
        c.focus_ctl = c.survivor(c.focus_ctl);
        c.hover_ctl = c.survivor(c.hover_ctl);
        for (&c.slots) |*s| {
            if (!s.active) continue;
            // What a pointer cancel would have said about a press or drag that dies with its control.
            if (s.dragging and c.survivor(s.drag) == null)
                c.emit(.{ .kind = .drag_end, .node = c.list.items[s.drag.?].id, .pointer = s.id, .x = s.last_x, .y = s.last_y, .canceled = true });
            if (s.press) |p| if (c.list.items[p].drop and !s.deferred) c.emit(.{ .kind = .canceled, .node = c.list.items[p].id, .pointer = s.id });
            if (c.survivor(s.press) == null) {
                s.press = null;
                s.over = false;
                s.deferred = false;
            }
            if (s.scroll != null and c.survivor(s.scroll) == null) {
                s.scroll = null;
                s.scrolling = false;
            }
            if (s.drag != null and c.survivor(s.drag) == null) {
                s.drag = null;
                s.dragging = false;
            }
        }
        for (&c.slots) |*s| {
            if (!s.active) continue;
            s.press = c.survivor(s.press);
            s.scroll = c.survivor(s.scroll);
            s.drag = c.survivor(s.drag);
        }
        var w: usize = 0;
        for (c.list.items) |*ctl| {
            if (ctl.drop) {
                c.release(ctl);
            } else {
                c.list.items[w] = ctl.*;
                w += 1;
            }
        }
        c.list.shrinkRetainingCapacity(w);
        c.by_id.clearRetainingCapacity();
        for (c.list.items, 0..) |ctl, i| c.by_id.putAssumeCapacity(ctl.id, @intCast(i));
        try c.refreshAll();
        try c.finish();
    }

    /// Re-binds the screen after a hot reload swapped it in place (see the module comment). On an error the controls
    /// are left partly bound: `deinit` them.
    pub fn rebind(c: *Controls) Error!void {
        const rt = &c.screen.runtime;
        var old = c.list;
        c.list = .empty;
        defer {
            for (old.items) |*o| c.release(o);
            old.deinit(c.gpa);
        }
        var old_flags = c.flags;
        c.flags = .empty;
        c.off_count = 0;
        defer {
            var it = old_flags.valueIterator();
            while (it.next()) |f| c.freePath(f.path);
            old_flags.deinit(c.gpa);
        }
        const focus_path: ?[]const u8 = if (c.focus_ctl) |f| old.items[f].path else null;
        c.by_id.clearRetainingCapacity();
        c.hover_ctl = null;
        c.focus_ctl = null;
        for (&c.slots) |*s| s.active = false;
        try c.bindTree(rt.publicId(0));
        for (old.items) |*o| {
            if (!o.explicit) continue;
            const id = rt.find(o.path orelse continue) orelse continue;
            c.bindWith(id, o.kind, o.dialect, true) catch |err| switch (err) {
                error.MissingParts => {},
                else => return err,
            };
        }
        for (old.items) |*o| {
            const path = o.path orelse continue;
            const id = rt.find(path) orelse continue;
            const ci = c.by_id.get(id) orelse continue;
            const n = &c.list.items[ci];
            if (n.kind != o.kind or n.carried) continue;
            n.carried = true;
            n.checked = o.checked;
            n.three_state = o.three_state;
            if (n.group.len != 0) c.gpa.free(@constCast(n.group));
            n.group = o.group;
            o.group = "";
            n.scroll.x = o.scroll.x;
            n.scroll.y = o.scroll.y;
            if (n.kind == .tab_group) if (o.selected) |sel| if (sel < n.tabs.len) try c.selectTabAt(ci, sel);
        }
        var flags = old_flags.iterator();
        while (flags.next()) |e| {
            if (!e.value_ptr.off) continue;
            const id = rt.find(e.value_ptr.path orelse continue) orelse continue;
            try c.setEnabled(id, false);
        }
        if (focus_path) |path| if (rt.find(path)) |id| if (c.by_id.get(id)) |ci| if (c.focusable(ci)) {
            c.focus_ctl = ci;
        };
        c.clearEvents();
        // The game rebuilds its text inputs unfocused: tell it which control still has the focus.
        if (c.focus_ctl) |f| c.emit(.{ .kind = .focus_changed, .node = c.list.items[f].id, .focused = true });
        try c.refreshAll();
        try c.finish();
    }

    // ── programmatic API ─────────────────────────────────────────────────────────────────────

    /// `IsEnabled`: a disabled node disables the controls in its subtree (the `disabled` state) and drops their
    /// focus. The first `setEnabled(id, false)` of a node allocates (its path is kept for `rebind`); toggling it again
    /// does not.
    pub fn setEnabled(c: *Controls, id: Id, on: bool) Error!void {
        const rt = &c.screen.runtime;
        const index = rt.slot(id) orelse return error.UnknownNode;
        if (c.flags.getPtr(id)) |f| {
            if (f.off == !on) return;
            f.off = !on;
            if (on) c.off_count -= 1 else c.off_count += 1;
        } else if (!on) {
            const path = try c.pathOf(index);
            errdefer c.freePath(path);
            try c.flags.put(c.gpa, id, .{ .path = path, .off = true });
            c.off_count += 1;
        } else return;
        try c.validateFocus();
        try c.refreshAll();
    }

    pub fn isEnabled(c: *const Controls, id: Id) bool {
        return c.enabled(id);
    }

    fn enabled(c: *const Controls, id: Id) bool {
        const rt = &c.screen.runtime;
        var cur: ?Index = rt.slot(id);
        if (cur == null) return false;
        if (c.off_count == 0) return true;
        while (cur) |index| : (cur = rt.nodes[index].parent) {
            if (c.flags.get(rt.publicId(index))) |f| if (f.off) return false;
        }
        return true;
    }

    /// `IsChecked` setter: raises `toggled` (and `selected` for a radio button) when it changes.
    pub fn setChecked(c: *Controls, id: Id, v: ?bool) Error!void {
        const ci = c.controlOf(id) orelse return;
        switch (c.list.items[ci].kind) {
            .toggle, .check_box, .radio_button => {},
            else => return,
        }
        try c.setCheckedAt(ci, v);
        try c.refreshAll();
    }

    pub fn checked(c: *const Controls, id: Id) ?bool {
        const ci = c.controlOf(id) orelse return false;
        return c.list.items[ci].checked;
    }

    pub fn setThreeState(c: *Controls, id: Id, three_state: bool) void {
        if (c.controlOf(id)) |ci| c.list.items[ci].three_state = three_state;
    }

    /// Radio buttons of one parent with the same name are exclusive (default ""). Allocates.
    pub fn setRadioGroup(c: *Controls, id: Id, name: []const u8) Error!void {
        const ci = c.controlOf(id) orelse return;
        const owned = try c.gpa.dupe(u8, name);
        if (c.list.items[ci].group.len != 0) c.gpa.free(@constCast(c.list.items[ci].group));
        c.list.items[ci].group = owned;
    }

    pub fn selectTab(c: *Controls, group: Id, index: u32) Error!void {
        const gi = c.controlOf(group) orelse return;
        const g = &c.list.items[gi];
        if (g.kind != .tab_group or index >= g.tabs.len) return;
        try c.selectTabAt(gi, index);
    }

    pub fn selectedTab(c: *const Controls, group: Id) ?u32 {
        return c.list.items[c.controlOf(group) orelse return null].selected;
    }

    pub fn scrollTo(c: *Controls, id: Id, x: f32, y: f32) Error!void {
        const ci = c.controlOf(id) orelse return;
        if (c.list.items[ci].kind != .scroll_view) return;
        c.list.items[ci].scroll.scrollTo(x, y);
        try c.finish();
    }

    /// The scroll offset in canvas pixels, after the last range update.
    pub fn scrollOffset(c: *const Controls, id: Id) ?[2]f32 {
        const ctl = c.list.items[c.controlOf(id) orelse return null];
        if (ctl.kind != .scroll_view) return null;
        return .{ ctl.scroll.x, ctl.scroll.y };
    }

    /// Advances time: drag-speed sampling and scroll inertia.
    pub fn step(c: *Controls, dt: f32) Error!void {
        c.time += dt;
        for (c.list.items) |*ctl| {
            if (ctl.kind == .scroll_view) _ = ctl.scroll.step(dt, c.cfg.scroll);
        }
        try c.finish();
    }

    // ── tree sync ────────────────────────────────────────────────────────────────────────────

    fn candidates(dialect: Dialect) []const Dialect {
        return switch (dialect) {
            .auto => &.{ .native, .gum },
            .native => &.{.native},
            .gum => &.{.gum},
        };
    }

    /// Selects a state; false when the node has no such category or state.
    fn setState(c: *Controls, id: Id, category: []const u8, state: []const u8) Error!bool {
        c.screen.runtime.setState(id, category, state) catch |err| switch (err) {
            error.UnknownState, error.UnknownNode => return false,
            else => return err,
        };
        return true;
    }

    fn names(k: Kind, dialect: Dialect, v: Visual, buf: *[64]u8) ?struct { []const u8, []const u8 } {
        const gum = dialect == .gum;
        const category: []const u8 = switch (k) {
            .button => if (gum) "ButtonCategory" else "button",
            .toggle => if (gum) "ToggleCategory" else "toggle",
            .check_box => if (gum) "CheckBoxCategory" else "check_box",
            .radio_button => if (gum) "RadioButtonCategory" else "radio_button",
            else => return null,
        };
        const base: []const u8 = switch (v.base) {
            .enabled => if (gum) "Enabled" else "enabled",
            .highlighted => if (gum) "Highlighted" else "highlighted",
            .pushed => if (gum) "Pushed" else "pushed",
            .disabled => if (gum) "Disabled" else "disabled",
            .focused => if (gum) "Focused" else "focused",
        };
        const suffix: []const u8 = switch (k) {
            .button => "",
            .toggle => if (v.checked == true) (if (gum) "On" else "_on") else (if (gum) "Off" else "_off"),
            else => if (v.checked) |on|
                (if (on) (if (gum) "On" else "_on") else (if (gum) "Off" else "_off"))
            else if (gum) "Indeterminate" else "_indeterminate",
        };
        return .{ category, std.fmt.bufPrint(buf, "{s}{s}", .{ base, suffix }) catch return null };
    }

    fn applyVisual(c: *Controls, ctl: *Control, v: Visual) Error!bool {
        var buf: [64]u8 = undefined;
        for (candidates(ctl.dialect)) |dialect| {
            const named = names(ctl.kind, dialect, v, &buf) orelse return false;
            if (try c.setState(ctl.id, named[0], named[1])) {
                if (ctl.dialect == .auto) ctl.dialect = dialect;
                return true;
            }
        }
        return false;
    }

    fn pushedOn(c: *const Controls, ci: u32) bool {
        for (c.slots) |s| if (s.active and s.press == ci and s.over) return true;
        return false;
    }

    fn anyPress(c: *const Controls) bool {
        for (c.slots) |s| if (s.active and (s.press != null or s.dragging)) return true;
        return false;
    }

    /// True when an active pointer already holds the pressed control `press` or the scroll view `scroll_view`.
    fn isCaptured(c: *const Controls, press: ?u32, scroll_view: ?u32) bool {
        for (c.slots) |s| {
            if (!s.active) continue;
            if (press != null and (s.press == press or s.drag == press)) return true;
            if (scroll_view != null and s.scroll == scroll_view) return true;
        }
        return false;
    }

    fn checkedIndex(v: ?bool) usize {
        return if (v) |b| @intFromBool(b) else 2;
    }

    fn desired(c: *const Controls, ci: u32) Visual {
        const ctl = c.list.items[ci];
        const base: Base = if (!c.enabled(ctl.id)) .disabled else if (c.pushedOn(ci)) .pushed else if (c.focus_ctl == ci and !ctl.no_focused[checkedIndex(ctl.checked)]) .focused else if (c.hover_ctl == ci and !c.anyPress()) .highlighted else .enabled;
        return .{ .base = base, .checked = ctl.checked };
    }

    fn refreshAll(c: *Controls) Error!void {
        for (c.list.items, 0..) |*ctl, i| {
            switch (ctl.kind) {
                .button, .toggle, .check_box, .radio_button => {},
                else => continue,
            }
            var v = c.desired(@intCast(i));
            if (ctl.applied) |a| if (a.base == v.base and a.checked == v.checked) continue;
            ctl.applied = v;
            if (try c.applyVisual(ctl, v) or v.base != .focused) continue;
            // No `focused` state for this value in the document: show what the control would without focus, now and
            // whenever it has this value.
            ctl.no_focused[checkedIndex(v.checked)] = true;
            v = c.desired(@intCast(i));
            ctl.applied = v;
            _ = try c.applyVisual(ctl, v);
        }
    }

    /// Keeps every scroll view inside its range and writes its offset into the inner panel.
    fn finish(c: *Controls) Error!void {
        const rt = &c.screen.runtime;
        _ = try ui.layout.ensure(rt, c.screen.view);
        for (c.list.items) |*ctl| {
            if (ctl.kind != .scroll_view) continue;
            const clip = rt.slot(ctl.clip) orelse continue;
            const inner = rt.slot(ctl.inner) orelse continue;
            ctl.scroll.setMax(rt.nodes[inner].rect.w - rt.nodes[clip].rect.w, rt.nodes[inner].rect.h - rt.nodes[clip].rect.h);
            try c.screen.node(ctl.inner).setPositionOffset(.{ 0 - ctl.scroll.x, 0 - ctl.scroll.y });
        }
    }
};
