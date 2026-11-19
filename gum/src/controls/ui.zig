//! Gum Forms controls over a baked tree: Button, Toggle / CheckBox, RadioButton (grouped), a tab group, a scroll view
//! and a text-box focus request. The host feeds pointer events and `step(dt)`; the controls apply Gum's visual
//! states to the tree and push `Event`s into a queue the caller drains with `poll`. Nothing calls back into host code.
//!
//! Where each behavior comes from (Gum source under MonoGameGum/Forms/Controls unless noted):
//! * Binding by behavior name: `<X>Behavior` baked on the element (or a base) selects the control; the state category is
//!   `<X>Category` (`ButtonBase`/`Button.UpdateState`, `CheckBox.UpdateState`, `RadioButton.UpdateState`,
//!   `ToggleButton.UpdateState`: categories "ButtonCategory", "CheckBoxCategory", "RadioButtonCategory",
//!   "ToggleCategory").
//! * State names and rules: `FrameworkElement.GetDesiredState`: disabled -> "Disabled"; pointer pushed on it and still
//!   over it -> "Pushed"; pointer over it with a mouse and nothing else pushed -> "Highlighted" (never for touch);
//!   otherwise "Enabled". `GetDesiredStateWithChecked` appends "On" / "Off" / "Indeterminate" (CheckBox, RadioButton);
//!   `ToggleButton` appends "On" / "Off". The Focused states need keyboard or gamepad focus and are not produced.
//!   A missing category or state is ignored, as `GraphicalUiElement.SetProperty` does for unknown states.
//! * Push / click: `InteractiveGue.DoUiActivityRecursively`: push on a handler that is enabled; click on release only
//!   when the pointer is still over the control that was pushed and it is enabled (`ButtonBase.HandleClick`).
//!   `OnClick`: Toggle/CheckBox flip `IsChecked` (`ToggleButton.OnClick`, three-state cycles false -> true -> null);
//!   RadioButton checks itself and unchecks the others of its group (`RadioButton.SetThisAsOnlyCheckedInGroup`;
//!   group = same parent and `GroupName`).
//! * Hit-testing and event bubbling: hit.zig. The handler is the deepest `HasEvents` node; the control is its nearest
//!   ancestor-or-self that is bound (Gum bubbles events from children of a control).
//! * Tab group: the Kit's `TabBar` (category "TabCategory", states Tab1..TabN, instances Tab1..TabN of buttons) is
//!   bound as a tab group: clicking tab `i` applies state "Tab{i+1}" and emits `selected`. Not a Gum Forms control.
//! * Scroll view: `ScrollViewer` (InnerPanelInstance inside ClipContainerInstance). Range `[0, max(0, inner - clip)]`,
//!   hard clamp (no elastic overscroll in Gum). Drag and inertia are this runtime's (scroll.zig).
//! * Slop: a press that moves further than `Config.slop` over a scroll view becomes a drag and cancels the press on
//!   the control under it. Gum has no drag slop for this; `gk_ui_policy`'s `Tracker.move_threshold` carries it.
//! * Text input stays host-side: a click on a TextBox / PasswordBox emits `focus_request`; `setText` writes a Text node.
//!
//! `IsEnabled`: `Ui.setEnabled` / the `IsEnabled` variable; enabled state is recursive (`IsEnabledRecursively`).
//! A tree built with `Ui` is laid out by `Ui` (it re-lays-out after every state change, so Pushed states that change
//! geometry are hit-tested correctly); call `setCanvas` when the canvas size changes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui_policy = @import("gk_ui_policy");
const input = ui_policy.input;
const data = @import("../data.zig");
const tree_mod = @import("../tree.zig");
const layout = @import("../layout.zig");
const hit = @import("../hit.zig");
const scroll = @import("scroll.zig");

const Tree = tree_mod.Tree;
const Node = tree_mod.Node;

pub const Error = layout.Error || tree_mod.Error || error{NotText};

pub const Kind = enum { button, toggle, check_box, radio_button, tab_group, scroll_view, text_box };

pub const EventKind = enum {
    /// Push on an enabled control (`Click`'s counterpart `Push`).
    pressed,
    /// A press ended without a click: the pointer left the control, or it became a scroll drag.
    canceled,
    /// Click on a control (every kind but scroll view and tab group).
    clicked,
    /// `checked` changed (`Checked` / `Unchecked` / `Indeterminate`): `Event.checked` holds the new value.
    toggled,
    /// A radio button became the checked one of its group, or a tab was selected: `Event.index` is its position.
    selected,
    /// A text box was clicked; the host opens its keyboard / IME and later calls `setText`.
    focus_request,
};

pub const Event = struct {
    kind: EventKind,
    /// The control's node (the tab group node for a tab selection).
    node: *Node,
    pointer: u32 = 0,
    checked: ?bool = null,
    index: u32 = 0,
};

pub const Device = enum {
    /// Hover highlights controls (`Highlighted` state).
    mouse,
    /// A finger is over nothing unless it is down (`InputDevice.TouchScreen`); no hover.
    touch,
};

pub const Config = struct {
    /// Pointer travel (canvas px) after which a press over a scroll view becomes a drag.
    slop: f32 = 10,
    scroll: scroll.Config = .{},
    device: Device = .touch,
};

const max_pointers = 4;

const Base = enum { enabled, highlighted, pushed, disabled };
const Visual = struct { base: Base, checked: ?bool };

const Control = struct {
    node: *Node,
    kind: Kind,
    checked: ?bool = false,
    three_state: bool = false,
    group: []const u8 = "",
    tabs: []*Node = &.{},
    selected: ?u32 = null,
    clip: ?*Node = null,
    inner: ?*Node = null,
    scroll: scroll.Model = .{},
    touched_x: bool = false,
    touched_y: bool = false,
    applied: ?Visual = null,
};

const Slot = struct {
    id: u32 = 0,
    active: bool = false,
    tracker: input.Tracker = undefined,
    press: ?u32 = null,
    over: bool = false,
    scroll: ?u32 = null,
    dragging: bool = false,
    last_x: f32 = 0,
    last_y: f32 = 0,
};

pub const Ui = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    tree: *Tree,
    cfg: Config,
    canvas_w: f32,
    canvas_h: f32,
    controls: std.ArrayList(Control) = .empty,
    by_node: std.AutoHashMapUnmanaged(*Node, u32) = .empty,
    slots: [max_pointers]Slot = @splat(.{}),
    hover: ?u32 = null,
    time: f32 = 0,
    dirty: bool = false,
    events: std.ArrayList(Event) = .empty,
    head: usize = 0,

    /// Binds every control found in `t` (by behavior name), applies the initial visual states and lays the tree out
    /// against the baked canvas size. `t` must outlive the Ui and is not owned by it.
    pub fn init(gpa: Allocator, t: *Tree, cfg: Config) Error!*Ui {
        const u = try gpa.create(Ui);
        errdefer gpa.destroy(u);
        u.* = .{ .gpa = gpa, .arena = .init(gpa), .tree = t, .cfg = cfg, .canvas_w = t.data.canvas_w, .canvas_h = t.data.canvas_h };
        errdefer u.arena.deinit();
        errdefer u.controls.deinit(gpa);
        errdefer u.by_node.deinit(gpa);
        errdefer u.events.deinit(gpa);
        try u.bindAll(t.root);
        u.refreshAll();
        u.dirty = true;
        try u.finish();
        return u;
    }

    pub fn deinit(u: *Ui) void {
        const gpa = u.gpa;
        u.controls.deinit(gpa);
        u.by_node.deinit(gpa);
        u.events.deinit(gpa);
        u.arena.deinit();
        gpa.destroy(u);
    }

    pub fn setCanvas(u: *Ui, w: f32, h: f32) Error!void {
        u.canvas_w = w;
        u.canvas_h = h;
        u.dirty = true;
        try u.finish();
    }

    // ── events ───────────────────────────────────────────────────────────────────────────────

    /// Next queued event, oldest first.
    pub fn poll(u: *Ui) ?Event {
        if (u.head >= u.events.items.len) return null;
        const e = u.events.items[u.head];
        u.head += 1;
        if (u.head == u.events.items.len) u.clearEvents();
        return e;
    }

    pub fn clearEvents(u: *Ui) void {
        u.events.clearRetainingCapacity();
        u.head = 0;
    }

    fn emit(u: *Ui, e: Event) Error!void {
        try u.events.append(u.gpa, e);
    }

    // ── binding ──────────────────────────────────────────────────────────────────────────────

    fn kindFor(behavior: []const u8) ?Kind {
        const map = [_]struct { []const u8, Kind }{
            .{ "ButtonBehavior", .button },
            .{ "ToggleBehavior", .toggle },
            .{ "CheckBoxBehavior", .check_box },
            .{ "RadioButtonBehavior", .radio_button },
            .{ "ScrollViewerBehavior", .scroll_view },
            .{ "TextBoxBehavior", .text_box },
            .{ "PasswordBoxBehavior", .text_box },
        };
        for (map) |m| if (std.mem.eql(u8, m[0], behavior)) return m[1];
        return null;
    }

    fn hasCategory(u: *const Ui, elem: u32, name: []const u8) bool {
        var ei: ?u32 = elem;
        while (ei) |e| : (ei = u.tree.data.elements[e].base) {
            for (u.tree.data.elements[e].categories) |c| if (std.mem.eql(u8, c.name, name)) return true;
        }
        return false;
    }

    fn bindAll(u: *Ui, n: *Node) Error!void {
        var found: ?Kind = null;
        var ei: ?u32 = n.elem;
        find: while (ei) |e| : (ei = u.tree.data.elements[e].base) {
            for (u.tree.data.elements[e].behaviors) |b| if (kindFor(b)) |k| {
                found = k;
                break :find;
            };
        }
        if (found == null and !n.is_screen and u.hasCategory(n.elem, "TabCategory")) found = .tab_group;
        if (found) |k| try u.bind(n, k);
        for (n.children.items) |c| try u.bindAll(c);
    }

    /// Binds `n` as control `kind` (also done automatically from behavior names). A scroll view needs instances
    /// called `ClipContainerInstance` and `InnerPanelInstance`; a tab group needs `Tab1`..`TabN`; otherwise it is
    /// skipped.
    pub fn bind(u: *Ui, n: *Node, kind: Kind) Error!void {
        if (u.by_node.contains(n)) return;
        var c: Control = .{ .node = n, .kind = kind };
        switch (kind) {
            .scroll_view => {
                c.clip = findInst(n, "ClipContainerInstance");
                c.inner = findInst(n, "InnerPanelInstance");
                if (c.clip == null or c.inner == null) return;
            },
            .tab_group => {
                var list: std.ArrayList(*Node) = .empty;
                var i: usize = 1;
                while (true) : (i += 1) {
                    var buf: [16]u8 = undefined;
                    const nm = std.fmt.bufPrint(&buf, "Tab{d}", .{i}) catch break;
                    const t = findInst(n, nm) orelse break;
                    try list.append(u.arena.allocator(), t);
                }
                if (list.items.len == 0) return;
                c.tabs = list.items;
            },
            else => {},
        }
        try u.by_node.put(u.gpa, n, @intCast(u.controls.items.len));
        try u.controls.append(u.gpa, c);
    }

    fn findInst(n: *const Node, name: []const u8) ?*Node {
        for (n.insts) |i| if (std.mem.eql(u8, i.name, name)) return i;
        return null;
    }

    fn controlOf(u: *const Ui, n: *const Node) ?u32 {
        return u.by_node.get(@constCast(n));
    }

    fn isPressable(k: Kind) bool {
        return switch (k) {
            .button, .toggle, .check_box, .radio_button, .text_box => true,
            else => false,
        };
    }

    /// Nearest pressable control at or above the handler node.
    fn findPress(u: *const Ui, h: *const Node) ?u32 {
        var cur: ?*const Node = h;
        while (cur) |c| : (cur = c.parent) {
            if (u.controlOf(c)) |i| if (isPressable(u.controls.items[i].kind)) return i;
        }
        return null;
    }

    fn findScroll(u: *const Ui, h: *const Node) ?u32 {
        var cur: ?*const Node = h;
        while (cur) |c| : (cur = c.parent) {
            if (u.controlOf(c)) |i| if (u.controls.items[i].kind == .scroll_view) return i;
        }
        return null;
    }

    // ── pointer input ────────────────────────────────────────────────────────────────────────

    fn slotFor(u: *Ui, id: u32) ?*Slot {
        for (&u.slots) |*s| if (s.active and s.id == id) return s;
        return null;
    }

    fn pos(x: f32, y: f32) input.Vec2 {
        return .{ .x = x, .y = y };
    }

    pub fn pointerDown(u: *Ui, id: u32, x: f32, y: f32) Error!void {
        if (u.slotFor(id)) |_| try u.pointerCancel(id);
        const s = for (&u.slots) |*s| {
            if (!s.active) break s;
        } else return;
        s.* = .{ .id = id, .active = true, .last_x = x, .last_y = y };
        s.tracker = input.Tracker.init(.{
            .max_tap_distance = u.cfg.slop,
            .max_tap_time = 0.3,
            .min_swipe_distance = u.cfg.slop,
            .max_swipe_time = 0.5,
            .move_threshold = u.cfg.slop * u.cfg.slop,
        });
        s.tracker.down(pos(x, y), u.time, false);
        if (hit.hitTest(u.tree.root, x, y)) |h| {
            // A control captures one pointer: a second pointer on a pressed button or a held scroll view is ignored
            // until the first releases or cancels, so one press is at most one click and a drag has one driver.
            if (u.findPress(h)) |p| if (hit.isEnabled(u.controls.items[p].node) and !u.isCaptured(p, null)) {
                s.press = p;
                s.over = true;
                try u.emit(.{ .kind = .pressed, .node = u.controls.items[p].node, .pointer = id });
            };
            if (u.findScroll(h)) |sc| if (hit.isEnabled(u.controls.items[sc].node) and !u.isCaptured(null, sc)) {
                s.scroll = sc;
                u.controls.items[sc].scroll.stop();
            };
        }
        u.refreshAll();
        try u.finish();
    }

    pub fn pointerMove(u: *Ui, id: u32, x: f32, y: f32) Error!void {
        const h = hit.hitTest(u.tree.root, x, y);
        u.hover = if (u.cfg.device == .mouse and h != null) u.findPress(h.?) else null;
        if (u.slotFor(id)) |s| {
            s.tracker.move(pos(x, y), u.time);
            s.over = if (s.press) |p| (h != null and u.findPress(h.?) == p) else false;
            if (!s.dragging and s.scroll != null and s.tracker.isMoved()) {
                s.dragging = true;
                s.last_x = s.tracker.start.x;
                s.last_y = s.tracker.start.y;
                u.controls.items[s.scroll.?].scroll.beginDrag();
                if (s.press) |p| {
                    s.press = null;
                    s.over = false;
                    try u.emit(.{ .kind = .canceled, .node = u.controls.items[p].node, .pointer = id });
                }
            }
            if (s.dragging) {
                u.controls.items[s.scroll.?].scroll.drag(x - s.last_x, y - s.last_y);
                s.last_x = x;
                s.last_y = y;
                u.dirty = true;
            }
        }
        u.refreshAll();
        try u.finish();
    }

    pub fn pointerUp(u: *Ui, id: u32, x: f32, y: f32) Error!void {
        const h = hit.hitTest(u.tree.root, x, y);
        if (u.slotFor(id)) |s| {
            _ = s.tracker.up(pos(x, y), u.time);
            s.active = false;
            if (s.dragging) {
                u.controls.items[s.scroll.?].scroll.release(u.cfg.scroll);
            } else if (s.press) |p| {
                const c = &u.controls.items[p];
                if (h != null and u.findPress(h.?) == p and hit.isEnabled(c.node)) {
                    try u.activate(p, id);
                } else try u.emit(.{ .kind = .canceled, .node = c.node, .pointer = id });
            }
        }
        u.hover = if (u.cfg.device == .mouse and h != null) u.findPress(h.?) else null;
        u.refreshAll();
        try u.finish();
    }

    /// The pointer was taken away (window focus lost, gesture stolen): no click, no fling.
    pub fn pointerCancel(u: *Ui, id: u32) Error!void {
        if (u.slotFor(id)) |s| {
            s.tracker.cancel();
            s.active = false;
            if (s.dragging) {
                const m = &u.controls.items[s.scroll.?].scroll;
                m.dragging = false;
                m.stop();
            }
            if (s.press) |p| try u.emit(.{ .kind = .canceled, .node = u.controls.items[p].node, .pointer = id });
        }
        u.refreshAll();
        try u.finish();
    }

    /// Scrolls the scroll view under (`x`, `y`) by (`dx`, `dy`) content units (mouse wheel).
    pub fn wheel(u: *Ui, x: f32, y: f32, dx: f32, dy: f32) Error!void {
        const h = hit.hitTest(u.tree.root, x, y) orelse return;
        const sc = u.findScroll(h) orelse return;
        const m = &u.controls.items[sc].scroll;
        m.scrollTo(m.x + dx, m.y + dy);
        u.dirty = true;
        try u.finish();
    }

    // ── activation ───────────────────────────────────────────────────────────────────────────

    fn activate(u: *Ui, ci: u32, pointer: u32) Error!void {
        const c = &u.controls.items[ci];
        switch (c.kind) {
            .text_box => try u.emit(.{ .kind = .focus_request, .node = c.node, .pointer = pointer }),
            .button => {
                try u.emit(.{ .kind = .clicked, .node = c.node, .pointer = pointer });
                try u.selectTabFor(c.node);
            },
            .toggle, .check_box => {
                try u.emit(.{ .kind = .clicked, .node = c.node, .pointer = pointer });
                const next: ?bool = if (c.three_state) (if (c.checked == false) true else if (c.checked == true) null else false) else c.checked != true;
                try u.setCheckedAt(ci, next);
            },
            .radio_button => {
                try u.emit(.{ .kind = .clicked, .node = c.node, .pointer = pointer });
                try u.setCheckedAt(ci, true);
            },
            .tab_group, .scroll_view => {},
        }
    }

    fn selectTabFor(u: *Ui, button: *Node) Error!void {
        for (u.controls.items, 0..) |g, gi| {
            if (g.kind != .tab_group) continue;
            for (g.tabs, 0..) |t, i| if (hit.isWithin(button, t)) {
                try u.selectTabAt(@intCast(gi), @intCast(i));
                return;
            };
        }
    }

    fn selectTabAt(u: *Ui, gi: u32, i: u32) Error!void {
        const g = &u.controls.items[gi];
        if (g.selected == i) return;
        g.selected = i;
        var buf: [16]u8 = undefined;
        const nm = std.fmt.bufPrint(&buf, "Tab{d}", .{i + 1}) catch unreachable;
        try u.applyState(g.node, "TabCategory", nm);
        try u.emit(.{ .kind = .selected, .node = g.node, .index = i });
    }

    fn setCheckedAt(u: *Ui, ci: u32, v: ?bool) Error!void {
        const c = &u.controls.items[ci];
        if (c.checked == v) return;
        c.checked = v;
        c.applied = null;
        u.dirty = true;
        const node = c.node;
        var index: u32 = 0;
        if (c.kind == .radio_button and v == true) {
            const group = c.group;
            const parent = node.parent;
            // position within the group in tree order, then uncheck the others
            var pos_in_group: u32 = 0;
            var seen_self = false;
            for (u.controls.items, 0..) |o, oi| {
                if (o.kind != .radio_button or o.node.parent != parent or !std.mem.eql(u8, o.group, group)) continue;
                if (oi == ci) {
                    seen_self = true;
                    continue;
                }
                if (!seen_self) pos_in_group += 1;
                if (o.checked == true) try u.setCheckedAt(@intCast(oi), false);
            }
            index = pos_in_group;
        }
        try u.emit(.{ .kind = .toggled, .node = node, .checked = v });
        if (u.controls.items[ci].kind == .radio_button and v == true) try u.emit(.{ .kind = .selected, .node = node, .index = index });
    }

    // ── programmatic API ─────────────────────────────────────────────────────────────────────

    /// `FrameworkElement.IsEnabled`: applies the Enabled / Disabled state and refreshes the controls under `n`.
    pub fn setEnabled(u: *Ui, n: *Node, enabled: bool) Error!void {
        try u.tree.setEnabled(n, enabled);
        for (u.controls.items) |*c| if (hit.isWithin(c.node, n)) {
            c.applied = null;
        };
        u.refreshAll();
        u.dirty = true;
        try u.finish();
    }

    pub fn isEnabled(u: *const Ui, n: *const Node) bool {
        _ = u;
        return hit.isEnabled(n);
    }

    /// `IsChecked` setter: raises `toggled` (and `selected` for a radio button) when it changes.
    pub fn setChecked(u: *Ui, n: *Node, v: ?bool) Error!void {
        const ci = u.controlOf(n) orelse return;
        switch (u.controls.items[ci].kind) {
            .toggle, .check_box, .radio_button => {},
            else => return,
        }
        try u.setCheckedAt(ci, v);
        u.refreshAll();
        try u.finish();
    }

    pub fn checked(u: *const Ui, n: *const Node) ?bool {
        const ci = u.controlOf(n) orelse return false;
        return u.controls.items[ci].checked;
    }

    pub fn setThreeState(u: *Ui, n: *Node, three_state: bool) void {
        if (u.controlOf(n)) |ci| u.controls.items[ci].three_state = three_state;
    }

    /// `RadioButton.GroupName`: radio buttons of one parent with the same name are exclusive (default "").
    pub fn setRadioGroup(u: *Ui, n: *Node, name: []const u8) Error!void {
        const ci = u.controlOf(n) orelse return;
        u.controls.items[ci].group = try u.arena.allocator().dupe(u8, name);
    }

    pub fn selectTab(u: *Ui, group: *Node, index: u32) Error!void {
        const gi = u.controlOf(group) orelse return;
        if (u.controls.items[gi].kind != .tab_group or index >= u.controls.items[gi].tabs.len) return;
        try u.selectTabAt(gi, index);
        try u.finish();
    }

    pub fn selectedTab(u: *const Ui, group: *const Node) ?u32 {
        const gi = u.controlOf(group) orelse return null;
        return u.controls.items[gi].selected;
    }

    pub fn scrollTo(u: *Ui, n: *Node, x: f32, y: f32) Error!void {
        const ci = u.controlOf(n) orelse return;
        if (u.controls.items[ci].kind != .scroll_view) return;
        u.controls.items[ci].scroll.scrollTo(x, y);
        u.dirty = true;
        try u.finish();
    }

    pub fn scrollOffset(u: *const Ui, n: *const Node) ?hit.Point {
        const ci = u.controlOf(n) orelse return null;
        const c = u.controls.items[ci];
        if (c.kind != .scroll_view) return null;
        return .{ .x = c.scroll.x, .y = c.scroll.y };
    }

    /// Text input stays host-side: the host edits the string and writes it back here.
    pub fn setText(u: *Ui, n: *Node, text: []const u8) Error!void {
        if (n.kind != .text) return error.NotText;
        try u.tree.setString(n, "Text", text);
        u.dirty = true;
        try u.finish();
    }

    /// Advances time: scroll drag sampling and inertia.
    pub fn step(u: *Ui, dt: f32) Error!void {
        u.time += dt;
        for (u.controls.items) |*c| {
            if (c.kind == .scroll_view and c.scroll.step(dt, u.cfg.scroll)) u.dirty = true;
        }
        try u.finish();
    }

    // ── tree sync ────────────────────────────────────────────────────────────────────────────

    fn applyState(u: *Ui, n: *Node, category: []const u8, state: []const u8) Error!void {
        u.tree.setState(n, category, state) catch |err| switch (err) {
            error.UnknownState, error.UnknownCategory => return,
            else => return err,
        };
        u.dirty = true;
    }

    /// True when an active pointer already holds the pressed control `press` or the scroll view `scroll_view`.
    fn isCaptured(u: *const Ui, press: ?u32, scroll_view: ?u32) bool {
        for (u.slots) |s| {
            if (!s.active) continue;
            if (press != null and s.press == press) return true;
            if (scroll_view != null and s.scroll == scroll_view) return true;
        }
        return false;
    }

    fn isPushedOn(u: *const Ui, ci: u32) bool {
        for (u.slots) |s| if (s.active and s.press == ci and s.over) return true;
        return false;
    }

    fn anyPress(u: *const Ui) bool {
        for (u.slots) |s| if (s.active and s.press != null) return true;
        return false;
    }

    fn desired(u: *const Ui, ci: u32) Visual {
        const c = u.controls.items[ci];
        const base: Base = if (!hit.isEnabled(c.node)) .disabled else if (u.isPushedOn(ci)) .pushed else if (u.hover == ci and !u.anyPress()) .highlighted else .enabled;
        return .{ .base = base, .checked = c.checked };
    }

    fn refreshAll(u: *Ui) void {
        for (u.controls.items, 0..) |*c, i| {
            const category: []const u8 = switch (c.kind) {
                .button => "ButtonCategory",
                .toggle => "ToggleCategory",
                .check_box => "CheckBoxCategory",
                .radio_button => "RadioButtonCategory",
                else => continue,
            };
            const v = u.desired(@intCast(i));
            if (c.applied) |a| if (a.base == v.base and a.checked == v.checked) continue;
            c.applied = v;
            const base_name = switch (v.base) {
                .enabled => "Enabled",
                .highlighted => "Highlighted",
                .pushed => "Pushed",
                .disabled => "Disabled",
            };
            var buf: [48]u8 = undefined;
            const name = switch (c.kind) {
                .button => base_name,
                .toggle => std.fmt.bufPrint(&buf, "{s}{s}", .{ base_name, if (v.checked == true) "On" else "Off" }) catch continue,
                else => std.fmt.bufPrint(&buf, "{s}{s}", .{ base_name, if (v.checked) |b| (if (b) "On" else "Off") else "Indeterminate" }) catch continue,
            };
            u.applyState(c.node, category, name) catch {};
        }
    }

    /// Re-lays the tree out when something changed, keeping every scroll view inside its range.
    fn finish(u: *Ui) Error!void {
        if (!u.dirty) return;
        u.dirty = false;
        var pass: u8 = 0;
        while (true) : (pass += 1) {
            // The first pass re-lays out only what the setters changed; a scroll write is a generic touch (full).
            _ = try layout.ensure(u.tree, u.canvas_w, u.canvas_h);
            var again = false;
            for (u.controls.items) |*c| {
                if (c.kind == .scroll_view and u.syncScroll(c)) again = true;
            }
            if (!again) break;
            u.tree.touch();
            // Offsets that keep moving after three passes are laid out once more and left for the next change.
            if (pass == 2) {
                try layout.layout(u.tree, u.canvas_w, u.canvas_h);
                break;
            }
        }
    }

    /// Recomputes a scroll view's range from the laid-out sizes and writes the offset into the inner panel.
    /// Returns true when the panel moved, so the tree needs another layout.
    fn syncScroll(u: *Ui, c: *Control) bool {
        _ = u;
        const clip = c.clip.?;
        const inner = c.inner.?;
        c.scroll.setMax(inner.w - clip.w, inner.h - clip.h);
        var moved = false;
        if (c.scroll.max_x > 0 or c.touched_x) {
            c.touched_x = true;
            if (inner.p.x != -c.scroll.x or inner.p.xu != 0) moved = true;
            inner.p.x = -c.scroll.x;
            inner.p.xu = 0;
        }
        if (c.scroll.max_y > 0 or c.touched_y) {
            c.touched_y = true;
            if (inner.p.y != -c.scroll.y or inner.p.yu != 1) moved = true;
            inner.p.y = -c.scroll.y;
            inner.p.yu = 1;
        }
        return moved;
    }
};
