//! Floating windows of GabKit UI. A `Set` owns a fixed list of windows over one canvas: each has a title bar with a
//! collapse and a close button, drags by the title bar, resizes from all four edges and corners, folds to its title
//! bar, fades when the pointer is elsewhere, and stacks in z-order with a click raising and focusing it. It sits beside
//! `panels.zig` (splitters): a splitter divides one container, a window floats over the rest. Docking is on the same
//! control and the same `State`: a window dropped on another's title bar becomes a tab of it (a group shares one frame,
//! rectangle and fold, and the active tab's frame shows), and a window dropped on the left, right or bottom edge snaps
//! into a column or strip that follows the bounds. The middle stays empty. There is no split tree.
//!
//! A window is a `EkWindow` instance (`host/tools/editkit/EkWindow.ui.zon`): `Bar` (with `Title`, `CollapseSlot/Collapse`,
//! `CloseSlot/Close` and `Focus`) over a clipped `Body` that the screen fills through `.mount = "Body"`. The set writes the frame's
//! position, size and visibility, the subtree's tint alpha (its opacity, through the paint transform, so every sprite
//! and glyph under it fades), the focus mark and the template's `fold` state (`expanded` or `collapsed`, which switches
//! the collapse icon); the body's content stays with the owner, which reads `bodyRect`. The title bar height, the frame
//! line and the buttons' rectangles are read from the bound nodes (`Skin`), so the control holds no copy of the skin.
//! The title bar buttons are ordinary `Controls` buttons: `press` reports them as parts and the owner forwards the
//! press, then maps the click back with `partOfNode`.
//!
//! Input is the owner's to route: `at` is a rect-limited hit test that returns the topmost window under a point;
//! `press` raises and focuses it and starts a drag or a resize; `move` and `release` follow it; `cancel` ends it. A
//! press outside every window blurs, so the keyboard goes back to whatever is behind. Nothing here reads the platform or
//! the file system: `write` and `parse` turn the states into bytes and the owner stores them.
//!
//! Nothing allocates after `init`: the windows live in the owner's slice, a layout file parses into a stack scratch.

const std = @import("std");
const ui = @import("gk_ui");

pub const Id = ui.host.Id;
pub const Rect = ui.draw.Rect;
const Screen = ui.Screen;

/// The resize band straddles each edge: this much outside the window and this much inside.
pub const grip_out: f32 = 3;
pub const grip_in: f32 = 2;
/// Canvas pixels a press on the title bar must move before it drags.
pub const drag_slop: f32 = 5;
/// Seconds between the two clicks of a title bar double click, which folds or unfolds the window.
pub const double_click: f32 = 0.35;
pub const fold_seconds: f32 = 0.14;
pub const max_windows = 16;
/// The layout file's version. Version 2 files (all floating) are still read.
pub const version = 3;
/// A drop within this many pixels of the left, right or bottom edge of the bounds snaps the window there.
pub const snap_zone: f32 = 40;
/// The widest a tab of a group's title bar gets.
pub const tab_max_width: f32 = 120;
const tab_min_width: f32 = 40;
/// The most a docked edge takes of the bounds' width (a column) or height (the bottom strip).
const dock_max_fraction: f32 = 0.5;
const dock_max_fraction_bottom: f32 = 0.6;
/// A canvas keeps at least this much (or a quarter of its width) between the left and right columns for the game.
const game_min_width: f32 = 160;
const z_limit: u16 = 60000;
/// The template's state category for the fold: `expanded` and `collapsed`. A template without it keeps its icon.
pub const fold_category = "fold";

/// The frame's geometry in canvas pixels, read from the bound template by `Set.bind`; the defaults are `EkWindow`'s, for
/// a set used without nodes (tests, a headless owner).
pub const Skin = struct {
    /// From the frame's top to the body's top.
    bar_height: f32 = 24,
    /// The frame line: from the frame's left edge to the body's, and below the body.
    border: f32 = 1,
    /// The buttons: x from the frame's right edge (negative), y from its top, and the size.
    close: Rect = .{ .x = -22, .y = 3, .w = 18, .h = 18 },
    collapse: Rect = .{ .x = -42, .y = 3, .w = 18, .h = 18 },
};

/// Where a window sits: floating, or snapped to an edge of the bounds. Windows on the left and right edges stack in a
/// full-height column, those at the bottom sit side by side in a strip between the columns.
pub const Dock = enum { float, left, right, bottom };

/// What a layout file keeps of one window.
pub const State = struct {
    rect: Rect = .{ .x = 40, .y = 60, .w = 320, .h = 240 },
    collapsed: bool = false,
    z: u16 = 0,
    visible: bool = true,
    /// 0 to 1, the window's own transparency; `Set.idle_fade` multiplies it while the pointer is elsewhere.
    opacity: f32 = 1,
    /// The edge the window is snapped to, or `float`.
    dock: Dock = .float,
    /// 0 for a window on its own. Windows with the same nonzero group are tabs of one frame: they share the rectangle,
    /// the dock and the fold, and only the active one shows. A group has at least two open windows and one active.
    group: u8 = 0,
    /// The shown tab of its group. A window with no group is active.
    active: bool = true,
    /// The order among the units (a window or a group) of one dock edge, low first.
    slot: u8 = 0,
};

pub const Config = struct {
    /// Key in the layout file: letters, digits and underscores.
    name: []const u8,
    title: []const u8,
    /// Smallest size, canvas pixels; the height includes the title bar.
    min_w: f32 = 180,
    min_h: f32 = 90,
    resizable: bool = true,
    /// Whether `Set.idle_fade` applies.
    fade: bool = true,
    /// The state `Set.resetLayout` returns to when the owner gives no other.
    state: State = .{},
};

/// The frame's parts, found by name under the frame node.
pub const Binding = struct {
    frame: Id,
    title: Id,
    collapse: Id,
    close: Id,
    focus: Id,
    body: Id,

    pub fn find(screen: *const Screen, frame: Id) ?Binding {
        const rt = &screen.runtime;
        return .{
            .frame = frame,
            .title = rt.findFrom(frame, "Bar/Title") orelse return null,
            .collapse = rt.findFrom(frame, "Bar/CollapseSlot/Collapse") orelse return null,
            .close = rt.findFrom(frame, "Bar/CloseSlot/Close") orelse return null,
            .focus = rt.findFrom(frame, "Bar/Focus") orelse return null,
            .body = rt.findFrom(frame, "Body") orelse return null,
        };
    }
};

const Applied = struct {
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    alpha: u8 = 255,
    visible: bool = false,
    focused: bool = false,
    collapsed: bool = false,
    body: bool = true,
};

pub const Window = struct {
    name: []const u8,
    title: []const u8,
    min_w: f32,
    min_h: f32,
    resizable: bool,
    fade: bool,
    state: State,
    defaults: State,
    /// 0 open to 1 folded, eased toward the goal by `Set.step`.
    fold: f32 = 0,
    /// The owner keeps the window out of sight without closing it (its shell is hidden): not persisted.
    suppressed: bool = false,
    /// The owner shows the window without opening it in the layout (a console shown alone): not persisted.
    transient: bool = false,
    skin: Skin = .{},
    /// The size before the window was snapped to an edge, which a drag out restores; 0 when unknown.
    float_size: [2]f32 = .{ 0, 0 },
    /// The template has the `fold` states.
    fold_states: bool = false,
    binding: ?Binding = null,
    applied: Applied = .{},
    applied_valid: bool = false,
};

/// The part of a window a pointer is over. `tab` is a tab in the title bar of a tabbed group.
pub const Part = enum { body, title, collapse, close, edge, tab };

pub const Edge = packed struct(u4) {
    left: bool = false,
    right: bool = false,
    top: bool = false,
    bottom: bool = false,

    fn any(e: Edge) bool {
        return @as(u4, @bitCast(e)) != 0;
    }
};

pub const Hit = struct {
    window: usize,
    part: Part,
    /// Which edges or corner the press grabs, for `.edge`.
    edge: Edge = .{},
    /// Which tab of the window's group, for `.tab`.
    tab: u8 = 0,
};

/// What a drag that takes a window out of its tab group or dock changes, kept so a cancelled drag puts it back: the
/// dragged window, the windows of its group and the dock sizes. Nothing else in the layout is touched.
const Saved = struct {
    member: [max_windows]bool,
    rect: [max_windows]Rect,
    dock: [max_windows]Dock,
    group: [max_windows]u8,
    active: [max_windows]bool,
    slot: [max_windows]u8,
    z: [max_windows]u16,
    float_size: [max_windows][2]f32,
    dock_size: [3]f32,
};

/// Where a dragged window would land if it were dropped now.
pub const Drop = union(enum) {
    none,
    /// A tab of this window's group.
    tab: usize,
    edge: Dock,
};

const Drag = union(enum) {
    none,
    title: struct { window: usize, x: f32, y: f32, grab_x: f32, grab_y: f32, moving: bool, from_tab: bool = false },
    resize: struct { window: usize, edge: Edge, start: Rect, x: f32, y: f32 },
};

fn ease(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

fn inside(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

pub const Set = struct {
    items: []Window,
    /// The area windows live in; set it from the canvas, less any strips the owner keeps for itself.
    bounds: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// Opacity factor of the windows with `fade` while the pointer is not over them; 1 turns the fade off.
    idle_fade: f32 = 1,
    focused: ?usize = null,
    hovered: ?usize = null,
    /// The user moved, resized or folded a window: the owner stops recomputing its default layout.
    customized: bool = false,
    /// The persisted layout changed since the owner last cleared this; a drag in progress should delay the save.
    dirty: bool = false,
    drag: Drag = .none,
    /// While a window is dragged: where releasing it would put it. The owner may draw `dropPreview`.
    drop: Drop = .none,
    /// The layout before a drag took a window out of its group or edge; null when the drag changed none of that.
    saved: ?Saved = null,
    /// How far the left and right columns reach in and how tall the bottom strip is, canvas pixels: set by the first
    /// window snapped to the edge and by resizing it, kept while the edge is empty, clamped to the bounds on use.
    dock_size: [3]f32 = .{ 320, 320, 240 },
    clock: f32 = 0,
    last_click_window: ?usize = null,
    last_click: f32 = -10,
    /// The draw order (sibling order of the frames) is out of date.
    order_dirty: bool = true,
    /// The frames sit just below this node (a popup layer, say); null puts them at the end of their parent.
    above: ?Id = null,
    /// How far the resize band reaches outside a window's edge, in canvas pixels. A finger needs a wider band than a mouse,
    /// so the owner widens it with a touch layout.
    grip_band_out: f32 = grip_out,
    /// How far the resize band reaches inside a window's edge, in canvas pixels.
    grip_band_in: f32 = grip_in,

    /// The only constructor: the fixed-size scratch arrays below rely on its bound check.
    pub fn init(buffer: []Window, configs: []const Config) error{TooManyWindows}!Set {
        if (configs.len > buffer.len or configs.len > max_windows) return error.TooManyWindows;
        for (configs, buffer[0..configs.len], 0..) |c, *w, i| {
            for (c.name) |ch| std.debug.assert(std.ascii.isAlphanumeric(ch) or ch == '_');
            var state = c.state;
            state.z = @intCast(i + 1);
            const skin: Skin = .{};
            w.* = .{ .name = c.name, .title = c.title, .min_w = c.min_w, .min_h = @max(c.min_h, skin.bar_height + 1), .resizable = c.resizable, .fade = c.fade, .state = state, .defaults = state };
        }
        return .{ .items = buffer[0..configs.len] };
    }

    pub fn index(set: *const Set, name: []const u8) ?usize {
        for (set.items, 0..) |w, i| if (std.mem.eql(u8, w.name, name)) return i;
        return null;
    }

    // ── geometry ────────────────────────────────────────────────────────────────────────────────

    /// The rectangle on screen: the stored one, its height following the fold.
    pub fn shown(set: *const Set, i: usize) Rect {
        const w = &set.items[i];
        const bar = w.skin.bar_height;
        var r = w.state.rect;
        r.h = bar + (r.h - bar) * (1 - ease(w.fold));
        return r;
    }

    /// Where the body's content goes, canvas pixels (the frame line and the title bar excluded), for the expanded
    /// window: a fold clips the body instead of re-laying it out.
    pub fn bodyRect(set: *const Set, i: usize) Rect {
        const w = &set.items[i];
        const r = w.state.rect;
        const s = w.skin;
        return .{ .x = r.x + s.border, .y = r.y + s.bar_height, .w = r.w - 2 * s.border, .h = @max(0, r.h - s.bar_height - s.border) };
    }

    /// The stored size is expanded; the body is hidden while a window is folded or folding.
    pub fn bodyVisible(set: *const Set, i: usize) bool {
        return set.items[i].fold < 1;
    }

    /// Size and position within the bounds: at least the minimum size, no larger than the bounds, wholly inside them
    /// (or flush at the top-left when it cannot fit, which keeps the title bar reachable).
    fn clampRect(set: *const Set, min: [2]f32, r: Rect, h_override: ?f32) Rect {
        const b = set.bounds;
        if (b.w <= 0 or b.h <= 0) return r;
        var out = r;
        out.w = std.math.clamp(r.w, min[0], @max(min[0], b.w));
        out.h = std.math.clamp(r.h, min[1], @max(min[1], b.h));
        const shown_h = h_override orelse out.h;
        out.x = std.math.clamp(r.x, b.x, @max(b.x, b.x + b.w - out.w));
        out.y = std.math.clamp(r.y, b.y, @max(b.y, b.y + b.h - shown_h));
        return out;
    }

    fn constrain(set: *Set, i: usize) void {
        const w = &set.items[i];
        // A docked window's rectangle belongs to its edge.
        if (w.state.dock != .float) return set.layoutDocks();
        w.state.rect = set.clampRect(set.minSize(i), w.state.rect, if (w.state.collapsed) w.skin.bar_height else null);
        set.syncGroup(i);
    }

    pub fn setBounds(set: *Set, bounds: Rect) void {
        set.bounds = bounds;
        set.fit();
    }

    /// Pulls every window back inside the bounds (a canvas resize) and lays the docked ones out again.
    pub fn fit(set: *Set) void {
        for (0..set.items.len) |i| set.constrain(i);
        set.layoutDocks();
    }

    // ── hit testing ─────────────────────────────────────────────────────────────────────────────

    fn partAt(set: *const Set, i: usize, x: f32, y: f32) ?Hit {
        const w = &set.items[i];
        const r = set.shown(i);
        const resizing = w.resizable and !w.state.collapsed and w.fold == 0;
        const reach: Rect = if (resizing)
            .{ .x = r.x - set.grip_band_out, .y = r.y - set.grip_band_out, .w = r.w + 2 * set.grip_band_out, .h = r.h + 2 * set.grip_band_out }
        else
            r;
        if (!inside(reach, x, y)) return null;
        if (resizing) {
            // A docked window resizes from its inner edge only: the column or strip it sits in.
            const edge = dockEdge(w.state.dock, .{
                .left = x < r.x + set.grip_band_in,
                .right = x >= r.x + r.w - set.grip_band_in,
                .top = y < r.y + set.grip_band_in,
                .bottom = y >= r.y + r.h - set.grip_band_in,
            });
            if (edge.any()) return .{ .window = i, .part = .edge, .edge = edge };
        }
        const s = w.skin;
        if (y >= r.y + s.bar_height) return .{ .window = i, .part = .body };
        if (inside(button(r, s.close), x, y)) return .{ .window = i, .part = .close };
        if (inside(button(r, s.collapse), x, y)) return .{ .window = i, .part = .collapse };
        if (set.tabAtPoint(i, x, y)) |k| return .{ .window = i, .part = .tab, .tab = k };
        return .{ .window = i, .part = .title };
    }

    /// The edges of a hit a window may resize from: all of them while floating, only the one facing the game when docked.
    fn dockEdge(dock: Dock, edge: Edge) Edge {
        return switch (dock) {
            .float => edge,
            .left => .{ .right = edge.right },
            .right => .{ .left = edge.left },
            .bottom => .{ .top = edge.top },
        };
    }

    /// A title bar button's rectangle on screen, from its skin offset off the window's top-right corner.
    pub fn button(r: Rect, offset: Rect) Rect {
        return .{ .x = r.x + r.w + offset.x, .y = r.y + offset.y, .w = offset.w, .h = offset.h };
    }

    /// The topmost visible window under the point, and the part of it.
    pub fn at(set: *const Set, x: f32, y: f32) ?Hit {
        var best: ?Hit = null;
        var best_z: u32 = 0;
        for (set.items, 0..) |w, i| {
            if (!set.open(i)) continue;
            const hit = set.partAt(i, x, y) orelse continue;
            if (best == null or w.state.z > best_z) {
                best = hit;
                best_z = w.state.z;
            }
        }
        return best;
    }

    /// The window and button a `Controls` node belongs to, for the clicks the title bar buttons raise.
    pub fn partOfNode(set: *const Set, node: Id) ?Hit {
        for (set.items, 0..) |w, i| {
            const b = w.binding orelse continue;
            if (node == b.collapse) return .{ .window = i, .part = .collapse };
            if (node == b.close) return .{ .window = i, .part = .close };
        }
        return null;
    }

    // ── input ───────────────────────────────────────────────────────────────────────────────────

    /// A press at the point: the window under it comes to the front and takes the focus, and a press on its title
    /// bar or an edge starts a drag or a resize. Returns what it hit; null (and the focus is dropped) when it hit none.
    pub fn press(set: *Set, x: f32, y: f32) ?Hit {
        set.saved = null;
        var hit = set.at(x, y) orelse {
            set.drag = .none;
            set.blur();
            return null;
        };
        // A press on a tab shows that tab, then acts on its window like a press on a title bar.
        if (hit.part == .tab) {
            hit.window = set.tabMember(hit.window, hit.tab);
            set.activate(hit.window);
        }
        set.raise(hit.window);
        set.focus(hit.window);
        switch (hit.part) {
            .title, .tab => {
                const r = set.items[hit.window].state.rect;
                set.drag = .{ .title = .{ .window = hit.window, .x = x, .y = y, .grab_x = x - r.x, .grab_y = y - r.y, .moving = false, .from_tab = hit.part == .tab } };
            },
            .edge => set.drag = .{ .resize = .{ .window = hit.window, .edge = hit.edge, .start = set.items[hit.window].state.rect, .x = x, .y = y } },
            else => set.drag = .none,
        }
        return hit;
    }

    /// The pointer moved while pressed. True when a title or edge press owns the pointer (the owner forwards nothing
    /// else), also before the title press has moved past the slop.
    pub fn move(set: *Set, x: f32, y: f32) bool {
        switch (set.drag) {
            .none => return false,
            .title => |*t| {
                if (!t.moving) {
                    if (@max(@abs(x - t.x), @abs(y - t.y)) < drag_slop) return true;
                    t.moving = true;
                    // Dragging a tab takes it out of its group; dragging a docked window takes it out of its edge.
                    const w = &set.items[t.window];
                    if ((t.from_tab and w.state.group != 0) or w.state.dock != .float) set.saved = set.snapshot(t.window);
                    if (t.from_tab) set.leaveGroup(t.window);
                    set.undock(t.window);
                    t.grab_x = std.math.clamp(t.grab_x, 0, @max(0, set.items[t.window].state.rect.w - 30));
                }
                const w = &set.items[t.window];
                w.state.rect.x = x - t.grab_x;
                w.state.rect.y = y - t.grab_y;
                set.constrain(t.window);
                set.drop = set.dropAt(t.window, x, y);
                set.changed(true);
            },
            .resize => |r| {
                const w = &set.items[r.window];
                if (w.state.dock == .float) {
                    w.state.rect = set.resized(w, r.start, r.edge, x - r.x, y - r.y);
                    set.syncGroup(r.window);
                } else set.resizeDock(r.window, r.start, x - r.x, y - r.y);
                set.changed(true);
            },
        }
        return true;
    }

    /// One axis of a resize: the grabbed edge follows the pointer between the minimum size and the bounds.
    fn axis(start: f32, size: f32, delta: f32, grab_start: bool, grab_end: bool, min: f32, lo: f32, hi: f32) struct { f32, f32 } {
        const end = start + size;
        if (grab_start) {
            const s = std.math.clamp(start + delta, @min(lo, end - min), end - min);
            return .{ s, end - s };
        }
        if (grab_end) {
            const e = std.math.clamp(end + delta, start + min, @max(start + min, hi));
            return .{ start, e - start };
        }
        return .{ start, size };
    }

    fn resized(set: *const Set, w: *const Window, start: Rect, edge: Edge, dx: f32, dy: f32) Rect {
        const b = set.bounds;
        const bounded = b.w > 0 and b.h > 0;
        const x, const wd = axis(start.x, start.w, dx, edge.left, edge.right, w.min_w, if (bounded) b.x else -1e9, if (bounded) b.x + b.w else 1e9);
        const y, const ht = axis(start.y, start.h, dy, edge.top, edge.bottom, w.min_h, if (bounded) b.y else -1e9, if (bounded) b.y + b.h else 1e9);
        return .{ .x = x, .y = y, .w = wd, .h = ht };
    }

    /// The press ended. True when it was a title or edge press (the owner forwards nothing else); a title press that
    /// never moved is a click, and two in a row fold or unfold the window.
    pub fn release(set: *Set) bool {
        const drag = set.drag;
        set.drag = .none;
        switch (drag) {
            .none => return false,
            .resize => return true,
            .title => |t| {
                if (t.moving) {
                    set.saved = null;
                    set.applyDrop(t.window);
                    return true;
                }
                if (set.last_click_window == t.window and set.clock - set.last_click <= double_click) {
                    set.last_click_window = null;
                    set.toggleCollapse(t.window);
                } else {
                    set.last_click_window = t.window;
                    set.last_click = set.clock;
                }
                return true;
            },
        }
    }

    /// The pointer was taken away (a cancelled touch, the pointer left the window): the drag stops where it is.
    pub fn cancel(set: *Set) void {
        set.drag = .none;
        set.drop = .none;
        set.restore();
    }

    fn snapshot(set: *const Set, dragged: usize) Saved {
        var out: Saved = undefined;
        for (set.items, 0..) |w, i| {
            out.member[i] = set.sameGroup(dragged, i);
            out.rect[i] = w.state.rect;
            out.dock[i] = w.state.dock;
            out.group[i] = w.state.group;
            out.active[i] = w.state.active;
            out.slot[i] = w.state.slot;
            out.z[i] = w.state.z;
            out.float_size[i] = w.float_size;
        }
        out.dock_size = set.dock_size;
        return out;
    }

    /// Puts back what `snapshot` took, for a drag that ends without a drop, then fits the layout to the bounds as they
    /// are now (the canvas may have changed during the drag).
    fn restore(set: *Set) void {
        const saved = set.saved orelse return;
        set.saved = null;
        for (set.items, 0..) |*w, i| {
            if (!saved.member[i]) continue;
            w.state.rect = saved.rect[i];
            w.state.dock = saved.dock[i];
            w.state.group = saved.group[i];
            w.state.active = saved.active[i];
            w.state.slot = saved.slot[i];
            w.state.z = saved.z[i];
            w.float_size = saved.float_size[i];
        }
        set.dock_size = saved.dock_size;
        set.normalizeZ();
        set.normalizeGroups();
        set.fit();
    }

    /// A drag or resize is in progress: the owner holds back saving the layout until it ends.
    pub fn dragging(set: *const Set) bool {
        return switch (set.drag) {
            .none => false,
            .title => |t| t.moving,
            .resize => true,
        };
    }

    /// The pointer is at the point without a button down.
    pub fn hover(set: *Set, x: f32, y: f32) void {
        set.hovered = if (set.at(x, y)) |hit| hit.window else null;
    }

    pub fn hoverLeave(set: *Set) void {
        set.hovered = null;
    }

    // ── state ───────────────────────────────────────────────────────────────────────────────────

    fn changed(set: *Set, user_arranged: bool) void {
        set.dirty = true;
        if (user_arranged) set.customized = true;
    }

    /// Brings the window in front of the others. Not a layout change by itself, but z is saved: marks `dirty`, except for
    /// a transient window, whose showing is not part of the layout.
    pub fn raise(set: *Set, i: usize) void {
        var top: u16 = 0;
        var above: usize = 0;
        for (set.items, 0..) |w, j| {
            if (j != i and w.state.z >= set.items[i].state.z) above += 1;
            top = @max(top, w.state.z);
        }
        if (above == 0) return;
        if (top >= z_limit) {
            set.normalizeZ();
            top = @intCast(set.items.len);
        }
        set.items[i].state.z = top + 1;
        set.order_dirty = true;
        if (!set.items[i].transient) set.changed(false);
    }

    /// Ranks the z values 1..n in their current order (ties by position in the list).
    fn normalizeZ(set: *Set) void {
        var rank: [max_windows]u16 = undefined;
        for (set.items, 0..) |w, i| {
            var r: u16 = 1;
            for (set.items, 0..) |other, j| {
                if (other.state.z < w.state.z or (other.state.z == w.state.z and j < i)) r += 1;
            }
            rank[i] = r;
        }
        for (set.items, 0..) |*w, i| w.state.z = rank[i];
        set.order_dirty = true;
    }

    pub fn focus(set: *Set, i: usize) void {
        set.focused = i;
    }

    pub fn blur(set: *Set) void {
        set.focused = null;
    }

    /// Opens the window, in front and focused.
    pub fn show(set: *Set, i: usize) void {
        const w = &set.items[i];
        if (!w.state.visible) {
            w.state.visible = true;
            set.changed(false);
        }
        set.activate(i);
        set.constrain(i);
        set.layoutDocks();
        set.raise(i);
        set.focus(i);
    }

    /// Closes the window; a drag of it ends and the focus goes if it had it. A closed window leaves its tab group (its
    /// dock edge is kept: it opens there again).
    pub fn hide(set: *Set, i: usize) void {
        const w = &set.items[i];
        if (w.state.visible) {
            w.state.visible = false;
            set.changed(false);
        }
        set.letGo(i);
        set.leaveGroup(i);
        set.layoutDocks();
    }

    /// Keeps the window out of sight (or brings it back) without touching what is saved.
    pub fn setSuppressed(set: *Set, i: usize, suppressed: bool) void {
        set.items[i].suppressed = suppressed;
        if (suppressed) set.letGo(i);
    }

    /// Shows the window (in front and focused) without opening it in the saved layout, or stops doing so.
    pub fn setTransient(set: *Set, i: usize, on: bool) void {
        const w = &set.items[i];
        if (w.transient == on) return;
        w.transient = on;
        if (on) {
            set.constrain(i);
            set.raise(i);
            set.focus(i);
        } else if (!w.state.visible) set.letGo(i);
    }

    /// Whether the window can be seen and hit.
    pub fn open(set: *const Set, i: usize) bool {
        const w = &set.items[i];
        if (w.suppressed) return false;
        // Of a tab group only the active tab shows, unless the others are out of sight themselves.
        return w.transient or (w.state.visible and (w.state.active or set.tabCount(i) <= 1));
    }

    fn letGo(set: *Set, i: usize) void {
        if (set.focused == i) set.blur();
        if (set.hovered == i) set.hovered = null;
        switch (set.drag) {
            .none => {},
            .title => |t| if (t.window == i) {
                set.drag = .none;
                set.drop = .none;
                set.restore();
            },
            .resize => |r| if (r.window == i) {
                set.drag = .none;
            },
        }
    }

    pub fn setVisible(set: *Set, i: usize, visible: bool) void {
        if (visible) set.show(i) else set.hide(i);
    }

    /// Folds or unfolds the window. A transient window's fold is not a layout change: nothing is marked to save.
    pub fn setCollapsed(set: *Set, i: usize, collapsed: bool) void {
        const w = &set.items[i];
        if (w.state.collapsed == collapsed) return;
        w.state.collapsed = collapsed;
        // Opening it again can push it past the bounds. A group folds as one.
        set.constrain(i);
        if (!w.transient) set.changed(true);
    }

    pub fn toggleCollapse(set: *Set, i: usize) void {
        set.setCollapsed(i, !set.items[i].state.collapsed);
    }

    pub fn setOpacity(set: *Set, i: usize, opacity: f32) void {
        set.items[i].state.opacity = std.math.clamp(opacity, 0.1, 1);
        set.changed(false);
    }

    pub fn setIdleFade(set: *Set, fade: f32) void {
        set.idle_fade = std.math.clamp(fade, 0.1, 1);
        set.changed(false);
    }

    /// Every window back to the state it was configured with (or `states`, one per window), none customised. A state's
    /// nonzero `z` gives the stacking order; with zero the list order does.
    pub fn resetLayout(set: *Set, states: ?[]const State) void {
        for (set.items, 0..) |*w, i| {
            if (states) |list| w.defaults = list[i];
            w.state = w.defaults;
            w.float_size = .{ 0, 0 };
            if (w.state.z == 0) w.state.z = @intCast(i + 1);
        }
        set.normalizeZ();
        set.normalizeGroups();
        set.dock_size = .{ 320, 320, 240 };
        set.customized = false;
        set.drag = .none;
        set.drop = .none;
        set.saved = null;
        set.order_dirty = true;
        set.fit();
        set.dirty = true;
    }

    // ── tabs and docks ──────────────────────────────────────────────────────────────────────────

    fn sameGroup(set: *const Set, i: usize, j: usize) bool {
        const g = set.items[i].state.group;
        return i == j or (g != 0 and g == set.items[j].state.group);
    }

    /// How many tabs the window's group shows: its members that are not out of sight themselves, 1 for a window alone.
    pub fn tabCount(set: *const Set, i: usize) usize {
        const g = set.items[i].state.group;
        if (g == 0) return 1;
        var n: usize = 0;
        for (set.items) |w| {
            if (w.state.group == g and !w.suppressed) n += 1;
        }
        return @max(n, 1);
    }

    /// The window behind tab `k` of the window's group (tabs follow the list order of the windows).
    pub fn tabMember(set: *const Set, i: usize, k: usize) usize {
        const g = set.items[i].state.group;
        if (g == 0) return i;
        var n: usize = 0;
        for (set.items, 0..) |w, j| {
            if (w.state.group != g or w.suppressed) continue;
            if (n == k) return j;
            n += 1;
        }
        return i;
    }

    /// The position of the window among the tabs of its group.
    pub fn tabIndex(set: *const Set, i: usize) usize {
        const g = set.items[i].state.group;
        var n: usize = 0;
        for (set.items, 0..) |w, j| {
            if (j == i) return n;
            if (g != 0 and w.state.group == g and !w.suppressed) n += 1;
        }
        return 0;
    }

    /// Tab `k` of the window's group on screen. The tabs replace the title in the title bar, left of the two buttons,
    /// each as wide as the room allows up to `tab_max_width`.
    pub fn tabRect(set: *const Set, i: usize, k: usize) Rect {
        const w = &set.items[i];
        const r = w.state.rect;
        const n: f32 = @floatFromInt(set.tabCount(i));
        const x0 = r.x + w.skin.border;
        const x1 = r.x + r.w + w.skin.collapse.x - 2;
        const tab_w = @max(1, @min(tab_max_width, (x1 - x0) / n));
        return .{ .x = x0 + tab_w * @as(f32, @floatFromInt(k)), .y = r.y + w.skin.border, .w = tab_w, .h = w.skin.bar_height - w.skin.border - 1 };
    }

    fn tabAtPoint(set: *const Set, i: usize, x: f32, y: f32) ?u8 {
        const n = set.tabCount(i);
        if (n < 2) return null;
        const first = set.tabRect(i, 0);
        if (y < first.y or y >= first.y + first.h or x < first.x) return null;
        const k: usize = @intFromFloat((x - first.x) / first.w);
        return if (k < n) @intCast(k) else null;
    }

    /// The smallest size the window's group can take: the largest minimum of its windows.
    fn minSize(set: *const Set, i: usize) [2]f32 {
        var min: [2]f32 = .{ set.items[i].min_w, set.items[i].min_h };
        const g = set.items[i].state.group;
        if (g != 0) for (set.items) |w| {
            if (w.state.group != g) continue;
            min[0] = @max(min[0], w.min_w);
            min[1] = @max(min[1], w.min_h);
        };
        // Room for the two title bar buttons and a readable slice of each tab.
        if (set.tabCount(i) > 1) min[0] = @max(min[0], 56 + tab_min_width * @as(f32, @floatFromInt(set.tabCount(i))));
        return min;
    }

    /// Copies the window's rectangle, fold and dock to the other windows of its group: they are one frame.
    fn syncGroup(set: *Set, i: usize) void {
        const g = set.items[i].state.group;
        if (g == 0) return;
        const src = set.items[i];
        for (set.items, 0..) |*w, j| {
            if (j == i or w.state.group != g) continue;
            w.state.rect = src.state.rect;
            w.state.collapsed = src.state.collapsed;
            w.state.dock = src.state.dock;
            w.state.slot = src.state.slot;
            w.float_size = src.float_size;
            w.fold = src.fold;
        }
    }

    fn freeGroup(set: *const Set) u8 {
        var id: u8 = 1;
        while (id < 255) : (id += 1) {
            const used = for (set.items) |w| {
                if (w.state.group == id) break true;
            } else false;
            if (!used) return id;
        }
        return id;
    }

    /// Makes the window the shown tab of its group, in the place of the one shown now.
    fn activate(set: *Set, i: usize) void {
        const g = set.items[i].state.group;
        if (g == 0) {
            set.items[i].state.active = true;
            return;
        }
        if (set.items[i].state.active) return;
        for (set.items, 0..) |*w, j| {
            if (j == i or w.state.group != g or !w.state.active) continue;
            w.state.active = false;
            set.items[i].state.z = w.state.z;
        }
        set.items[i].state.active = true;
        set.order_dirty = true;
        set.changed(false);
    }

    /// Takes the window out of its tab group, which keeps its rectangle and dock. A group left with one window is
    /// dissolved, and a group that loses its shown tab shows another.
    fn leaveGroup(set: *Set, i: usize) void {
        const g = set.items[i].state.group;
        if (g == 0) return;
        const was_active = set.items[i].state.active;
        const z = set.items[i].state.z;
        set.items[i].state.group = 0;
        set.items[i].state.active = true;
        var left: usize = 0;
        var first: ?usize = null;
        for (set.items, 0..) |w, j| {
            if (w.state.group != g) continue;
            left += 1;
            if (first == null) first = j;
        }
        set.order_dirty = true;
        set.changed(false);
        if (left == 0) return;
        const next = &set.items[first.?];
        defer set.raise(i);
        if (left == 1) {
            next.state.group = 0;
            next.state.active = true;
        }
        if (was_active) {
            next.state.active = true;
            next.state.z = z;
        }
    }

    /// Repairs groups after a file or a reset: a group needs two open windows and exactly one shown tab, and its windows
    /// share the shown one's rectangle, fold and dock.
    fn normalizeGroups(set: *Set) void {
        for (set.items) |*w| {
            if (!w.state.visible or w.state.group == 0) {
                w.state.group = 0;
                w.state.active = true;
            }
        }
        var id: u16 = 1;
        while (id < 256) : (id += 1) {
            var count: usize = 0;
            var first: ?usize = null;
            var front: ?usize = null;
            for (set.items, 0..) |w, j| {
                if (w.state.group != id) continue;
                count += 1;
                if (first == null) first = j;
                if (front == null and w.state.active) front = j;
            }
            if (count == 0) continue;
            if (count == 1) {
                set.items[first.?].state.group = 0;
                set.items[first.?].state.active = true;
                continue;
            }
            const head = front orelse first.?;
            for (set.items, 0..) |*w, j| {
                if (w.state.group == id) w.state.active = j == head;
            }
            set.syncGroup(head);
        }
    }

    /// The first window of each docked unit (a window, or a group's first) of an edge, ordered by slot. `skip` leaves out
    /// that window's group.
    fn dockUnits(set: *const Set, edge: Dock, skip: ?usize, out: *[max_windows]u8) usize {
        var n: usize = 0;
        for (set.items, 0..) |w, i| {
            if (w.state.dock != edge or !w.state.visible) continue;
            if (skip) |s| if (set.sameGroup(s, i)) continue;
            if (w.state.group != 0) {
                var earlier = false;
                for (set.items[0..i]) |o| {
                    if (o.state.group == w.state.group) earlier = true;
                }
                if (earlier) continue;
            }
            out[n] = @intCast(i);
            n += 1;
        }
        // Insertion sort by slot: the list is tiny and the sort is stable, so equal slots keep the list order.
        var k: usize = 1;
        while (k < n) : (k += 1) {
            const unit = out[k];
            var pos = k;
            while (pos > 0 and set.items[out[pos - 1]].state.slot > set.items[unit].state.slot) : (pos -= 1) out[pos] = out[pos - 1];
            out[pos] = unit;
        }
        return n;
    }

    /// Places every docked window: the left and right columns run the height of the bounds, the bottom strip fills
    /// what is left between them, and the units of an edge share it equally. The left column takes at most half the
    /// width, the right one leaves the game a quarter of the width or 160 px, and the bottom strip takes at most 60% of
    /// the height. When the minimum sizes of the windows would not leave the game that room, the columns shrink below
    /// them (their bodies clip) instead of squeezing the game; a window too short for its share overlaps its neighbour.
    pub fn layoutDocks(set: *Set) void {
        const b = set.bounds;
        if (b.w <= 0 or b.h <= 0) return;
        var units: [3][max_windows]u8 = undefined;
        var n: [3]usize = undefined;
        var least: [3]f32 = @splat(0);
        for (&n, [_]Dock{ .left, .right, .bottom }, 0..) |*count, edge, e| {
            count.* = set.dockUnits(edge, null, &units[e]);
            for (units[e][0..count.*]) |u| least[e] = @max(least[e], set.minSize(u)[if (e == 2) 1 else 0]);
        }
        const game_room = @min(game_min_width, b.w * 0.25);
        least[0] = @min(least[0], b.w * dock_max_fraction);
        least[2] = @min(least[2], b.h * dock_max_fraction_bottom);
        const columns = b.w - game_room;
        if (least[0] + least[1] > columns) {
            const shrink = columns / (least[0] + least[1]);
            least[0] *= shrink;
            least[1] *= shrink;
        }
        var thick: [3]f32 = @splat(0);
        for (0..3) |e| {
            if (n[e] == 0) continue;
            const room: f32 = switch (e) {
                // The left column leaves the right one its minimum.
                0 => @min(b.w * dock_max_fraction, columns - least[1]),
                1 => b.w - thick[0] - game_room,
                else => b.h * dock_max_fraction_bottom,
            };
            thick[e] = std.math.clamp(set.dock_size[e], least[e], @max(least[e], room));
        }
        const span_x = b.x + thick[0];
        const span_w = b.w - thick[0] - thick[1];
        for (0..3) |e| {
            const total: f32 = @floatFromInt(n[e]);
            for (units[e][0..n[e]], 0..) |u, k| {
                const lo: f32 = @floatFromInt(k);
                const length: f32 = if (e == 2) span_w else b.h;
                const from = @floor(length * lo / total);
                const to = @floor(length * (lo + 1) / total);
                const rect: Rect = switch (e) {
                    0 => .{ .x = b.x, .y = b.y + from, .w = thick[0], .h = to - from },
                    1 => .{ .x = b.x + b.w - thick[1], .y = b.y + from, .w = thick[1], .h = to - from },
                    else => .{ .x = span_x + from, .y = b.y + b.h - thick[2], .w = to - from, .h = thick[2] },
                };
                const w = &set.items[u];
                const min = set.minSize(u);
                const fitted: [2]f32 = if (e == 2) .{ min[0], @min(min[1], thick[2]) } else .{ @min(min[0], thick[e]), min[1] };
                w.state.rect = set.clampRect(fitted, rect, if (w.state.collapsed) w.skin.bar_height else null);
                set.syncGroup(u);
            }
        }
    }

    /// The most an edge's column or strip may reach in: half the width for a column, 60% of the height for the strip.
    fn dockLimit(set: *const Set, e: usize) f32 {
        return if (e == 2) set.bounds.h * dock_max_fraction_bottom else set.bounds.w * dock_max_fraction;
    }

    /// A size for an edge as `layoutDocks` would use it, at least `least`: what is stored, so a file never holds a
    /// size the canvas could not show.
    fn clampDock(set: *const Set, e: usize, size: f32, least: f32) f32 {
        if (set.bounds.w <= 0 or set.bounds.h <= 0) return size;
        return std.math.clamp(size, least, @max(least, set.dockLimit(e)));
    }

    /// Snaps the window (and its group) to an edge, after the units already there. The first window of an empty edge
    /// sets how far the column reaches in or how tall the strip is.
    pub fn dockTo(set: *Set, i: usize, edge: Dock) void {
        if (edge == .float) return set.undock(i);
        var taken: [max_windows]u8 = undefined;
        const count = set.dockUnits(edge, i, &taken);
        const w = &set.items[i];
        if (w.state.dock == .float) w.float_size = .{ w.state.rect.w, w.state.rect.h };
        const e = @intFromEnum(edge) - 1;
        if (count == 0) set.dock_size[e] = set.clampDock(e, if (edge == .bottom) w.state.rect.h else w.state.rect.w, set.minSize(i)[if (edge == .bottom) 1 else 0]);
        w.state.slot = if (count == 0) 0 else set.items[taken[count - 1]].state.slot +| 1;
        w.state.dock = edge;
        set.syncGroup(i);
        set.customized = true;
        set.dirty = true;
        set.layoutDocks();
    }

    /// Takes the window (and its group) off its edge, back to the size it had before it was snapped.
    pub fn undock(set: *Set, i: usize) void {
        const w = &set.items[i];
        if (w.state.dock == .float) return;
        w.state.dock = .float;
        const keep = w.float_size;
        if (keep[0] > 0) {
            w.state.rect.w = keep[0];
            w.state.rect.h = keep[1];
        } else {
            w.state.rect.w = @min(w.state.rect.w, @max(w.min_w, set.bounds.w * 0.4));
            w.state.rect.h = @min(w.state.rect.h, @max(w.min_h, set.bounds.h * 0.5));
        }
        set.constrain(i);
        set.layoutDocks();
        set.changed(true);
    }

    /// A drag of a docked window's inner edge: the whole column or strip follows.
    fn resizeDock(set: *Set, i: usize, start: Rect, dx: f32, dy: f32) void {
        switch (set.items[i].state.dock) {
            .left => set.dock_size[0] = set.clampDock(0, start.w + dx, 0),
            .right => set.dock_size[1] = set.clampDock(1, start.w - dx, 0),
            .bottom => set.dock_size[2] = set.clampDock(2, start.h - dy, 0),
            .float => return,
        }
        set.layoutDocks();
    }

    /// Where the window dragged now would land when released at the point: a tab of the topmost other window whose title
    /// bar is there, else an edge when the point is within `snap_zone` of the bounds' left, right or bottom, else nowhere.
    fn dropAt(set: *const Set, dragged: usize, x: f32, y: f32) Drop {
        const b = set.bounds;
        var top: ?usize = null;
        for (set.items, 0..) |w, j| {
            if (set.sameGroup(dragged, j) or !set.open(j)) continue;
            if (!inside(set.shown(j), x, y)) continue;
            if (top == null or w.state.z > set.items[top.?].state.z) top = j;
        }
        if (top) |j| if (y < set.shown(j).y + set.items[j].skin.bar_height) return .{ .tab = j };
        if (b.w <= 0 or b.h <= 0) return .none;
        if (x < b.x + snap_zone) return .{ .edge = .left };
        if (x >= b.x + b.w - snap_zone) return .{ .edge = .right };
        if (y >= b.y + b.h - snap_zone) return .{ .edge = .bottom };
        return .none;
    }

    fn applyDrop(set: *Set, i: usize) void {
        const drop = set.drop;
        set.drop = .none;
        switch (drop) {
            .none => {},
            .edge => |edge| set.dockTo(i, edge),
            .tab => |target| set.joinTab(i, target),
        }
    }

    /// Makes the window (and its group) a tab of the target's group, shown first.
    fn joinTab(set: *Set, i: usize, target: usize) void {
        if (set.sameGroup(i, target)) return;
        var group = set.items[target].state.group;
        if (group == 0) {
            group = set.freeGroup();
            set.items[target].state.group = group;
        }
        const old = set.items[i].state.group;
        const src = set.items[target];
        for (set.items, 0..) |*w, j| {
            if (j != i and !(old != 0 and w.state.group == old)) continue;
            w.state.group = group;
            w.state.visible = true;
            w.state.rect = src.state.rect;
            w.state.dock = src.state.dock;
            w.state.slot = src.state.slot;
            w.state.collapsed = src.state.collapsed;
            w.fold = src.fold;
            w.float_size = src.float_size;
        }
        for (set.items) |*w| {
            if (w.state.group == group) w.state.active = false;
        }
        set.items[i].state.active = true;
        set.order_dirty = true;
        set.customized = true;
        set.dirty = true;
        set.constrain(i);
        set.layoutDocks();
    }

    /// The rectangle to highlight while a window is dragged over a drop: the title bar of the window it would tab into,
    /// or the strip or column it would take at an edge.
    pub fn dropPreview(set: *const Set) ?Rect {
        const b = set.bounds;
        switch (set.drop) {
            .none => return null,
            .tab => |j| {
                const r = set.shown(j);
                return .{ .x = r.x, .y = r.y, .w = r.w, .h = set.items[j].skin.bar_height };
            },
            .edge => |edge| {
                const dragged = switch (set.drag) {
                    .title => |t| t.window,
                    else => return null,
                };
                var taken: [max_windows]u8 = undefined;
                const empty = edge == .float or set.dockUnits(edge, dragged, &taken) == 0;
                const r = set.items[dragged].state.rect;
                switch (edge) {
                    .float => return null,
                    .left, .right => {
                        const w = set.clampDock(@intFromEnum(edge) - 1, if (empty) r.w else set.dock_size[@intFromEnum(edge) - 1], 0);
                        return .{ .x = if (edge == .left) b.x else b.x + b.w - w, .y = b.y, .w = w, .h = b.h };
                    },
                    .bottom => {
                        const h = set.clampDock(2, if (empty) r.h else set.dock_size[2], 0);
                        return .{ .x = b.x, .y = b.y + b.h - h, .w = b.w, .h = h };
                    },
                }
            },
        }
    }

    // ── time and nodes ──────────────────────────────────────────────────────────────────────────

    /// Advances the fold animation and the double-click clock. True while a window is still folding.
    pub fn step(set: *Set, dt: f32) bool {
        set.clock += dt;
        var moving = false;
        for (set.items) |*w| {
            const goal: f32 = if (w.state.collapsed) 1 else 0;
            if (w.fold == goal) continue;
            const delta = dt / fold_seconds;
            w.fold = if (goal > w.fold) @min(goal, w.fold + delta) else @max(goal, w.fold - delta);
            if (w.fold != goal) moving = true;
        }
        return moving;
    }

    pub fn settling(set: *const Set) bool {
        for (set.items) |w| {
            if (w.fold != (if (w.state.collapsed) @as(f32, 1) else 0)) return true;
        }
        return false;
    }

    /// The window's alpha byte: its opacity, times the idle fade while the pointer is elsewhere.
    pub fn alphaByte(set: *const Set, i: usize) u8 {
        const w = &set.items[i];
        var a = w.state.opacity;
        const over = set.hovered == i or set.focusedDrag(i);
        if (w.fade and !over) a *= set.idle_fade;
        return @intFromFloat(@round(std.math.clamp(a, 0, 1) * 255));
    }

    fn focusedDrag(set: *const Set, i: usize) bool {
        return switch (set.drag) {
            .none => false,
            .title => |t| t.window == i,
            .resize => |r| r.window == i,
        };
    }

    /// Binds a window to its frame node (an `EkWindow` instance), reads the skin's geometry from it and writes the
    /// title. Setup only: it lays the screen out.
    pub fn bind(set: *Set, screen: *Screen, i: usize, frame: Id) !void {
        const b = Binding.find(screen, frame) orelse return error.MissingParts;
        const w = &set.items[i];
        w.binding = b;
        w.applied_valid = false;
        w.skin = try readSkin(screen, b);
        w.min_h = @max(w.min_h, w.skin.bar_height + 1);
        // Selecting a state grows scratch buffers the first time: warm them here, not on the first fold.
        w.fold_states = true;
        for ([_][]const u8{ "expanded", "collapsed" }) |state| screen.runtime.checkState(frame, fold_category, state) catch |err| switch (err) {
            error.UnknownState => w.fold_states = false,
            else => return err,
        };
        try screen.node(b.title).reserveText(w.title.len + 8, null);
        try screen.node(b.title).set(.text, .{ .literal = w.title });
    }

    /// Hidden nodes `readSkin` may show for its read: the body, the frame and the frame's ancestors.
    const max_shown_for_skin = 32;

    /// The title bar height, the frame line and the button rectangles of a bound frame, from its laid-out nodes.
    fn readSkin(screen: *Screen, b: Binding) !Skin {
        // Hidden nodes are not laid out: the body, the frame and every hidden ancestor (a closed shell, a folded window)
        // show for the read and hide again after it, an error included.
        const rt = &screen.runtime;
        var unhidden: [max_shown_for_skin]Id = undefined;
        var unhidden_len: usize = 0;
        defer for (unhidden[0..unhidden_len]) |id| screen.node(id).set(.visible, false) catch {};
        var next = rt.slot(b.body);
        if (next) |body| {
            if (!rt.nodes[body].p.visible) {
                try screen.node(b.body).set(.visible, true);
                unhidden[0] = b.body;
                unhidden_len = 1;
            }
        }
        next = rt.slot(b.frame);
        while (next) |slot| : (next = rt.nodes[slot].parent) {
            if (rt.nodes[slot].p.visible) continue;
            if (unhidden_len == unhidden.len) return error.InvalidSkin;
            const id = rt.publicId(slot);
            try screen.node(id).set(.visible, true);
            unhidden[unhidden_len] = id;
            unhidden_len += 1;
        }
        const f = (try screen.read(b.frame)).rect;
        const body = (try screen.read(b.body)).rect;
        const close = (try screen.read(b.close)).rect;
        const collapse = (try screen.read(b.collapse)).rect;
        const right = f.x + f.w;
        const skin: Skin = .{
            .bar_height = body.y - f.y,
            .border = body.x - f.x,
            .close = .{ .x = close.x - right, .y = close.y - f.y, .w = close.w, .h = close.h },
            .collapse = .{ .x = collapse.x - right, .y = collapse.y - f.y, .w = collapse.w, .h = collapse.h },
        };
        if (!(skin.bar_height > 0 and skin.border >= 0 and close.w > 0 and collapse.w > 0)) return error.InvalidSkin;
        return skin;
    }

    /// Writes the frames' draw order (z ascending) when a raise changed it, then each frame's changes.
    pub fn apply(set: *Set, screen: *Screen) !void {
        if (set.order_dirty) {
            set.order_dirty = false;
            var done: [max_windows]bool = @splat(false);
            for (set.items) |_| {
                var next: ?usize = null;
                for (set.items, 0..) |w, i| {
                    if (done[i] or w.binding == null) continue;
                    if (next == null or w.state.z < set.items[next.?].state.z) next = i;
                }
                const i = next orelse break;
                done[i] = true;
                try screen.moveNode(set.items[i].binding.?.frame, set.above);
            }
        }
        for (0..set.items.len) |i| try set.applyOne(screen, i);
    }

    fn applyOne(set: *Set, screen: *Screen, i: usize) !void {
        const w = &set.items[i];
        const b = w.binding orelse return;
        const frame = screen.node(b.frame);
        if (!set.open(i)) {
            // Only the visibility is written while hidden; the next show writes everything, so a rectangle, fold or
            // opacity changed meanwhile (a reset, a canvas resize) reaches the nodes.
            if (!w.applied_valid or w.applied.visible) try frame.set(.visible, false);
            w.applied = .{ .visible = false };
            w.applied_valid = true;
            return;
        }
        const want: Applied = .{
            .rect = set.shown(i),
            .alpha = set.alphaByte(i),
            .visible = true,
            .focused = set.focused == i,
            .collapsed = w.state.collapsed,
            .body = w.fold < 1,
        };
        const have = w.applied;
        const fresh = !w.applied_valid or !have.visible;
        if (!fresh and std.meta.eql(want, have)) return;
        w.applied = want;
        w.applied_valid = true;
        if (fresh) try frame.set(.visible, true);
        if (fresh or !std.meta.eql(want.rect, have.rect)) {
            try frame.set(.x, want.rect.x);
            try frame.set(.y, want.rect.y);
            try frame.set(.w, .{ .px = want.rect.w });
            try frame.set(.h, .{ .px = want.rect.h });
        }
        // A node's own alpha covers only its own sprite or text; the paint tint multiplies the whole subtree.
        if (fresh or want.alpha != have.alpha)
            try frame.setPaintChannels(.{ .tint = true }, .{ .tint = .{ .r = 255, .g = 255, .b = 255, .a = want.alpha } });
        if (fresh or want.focused != have.focused) try screen.node(b.focus).set(.visible, want.focused);
        if (w.fold_states and (fresh or want.collapsed != have.collapsed))
            try frame.setState(fold_category, if (want.collapsed) "collapsed" else "expanded");
        if (fresh or want.body != have.body) try screen.node(b.body).set(.visible, want.body);
    }

    // ── persistence ─────────────────────────────────────────────────────────────────────────────

    /// The layout as JSON, one entry per window by name. The owner writes the bytes; this does no I/O.
    pub fn write(set: *const Set, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"version\":{d},\"customized\":{},\"idle_fade\":{d:.2},\"dock_sizes\":[{d:.0},{d:.0},{d:.0}],\"windows\":[", .{
            version, set.customized, set.idle_fade, set.dock_size[0], set.dock_size[1], set.dock_size[2],
        });
        for (set.items, 0..) |win, i| {
            if (i != 0) try w.writeAll(",");
            const s = win.state;
            try w.print("{{\"name\":\"{s}\",\"x\":{d:.0},\"y\":{d:.0},\"w\":{d:.0},\"h\":{d:.0},\"collapsed\":{},\"z\":{d},\"visible\":{},\"opacity\":{d:.2},\"dock\":\"{s}\",\"group\":{d},\"active\":{},\"slot\":{d}}}", .{
                win.name, s.rect.x, s.rect.y, s.rect.w, s.rect.h, s.collapsed, s.z, s.visible, s.opacity, @tagName(s.dock), s.group, s.active, s.slot,
            });
        }
        try w.writeAll("]}\n");
    }

    /// A rough upper bound of `write`'s output for this many windows, for the owner's buffer.
    pub fn writeBound(count: usize) usize {
        return 128 + count * 256;
    }

    /// The most a layout file may hold for `parse`: a hand-edited file can be larger than `write`'s output.
    pub const max_file_bytes = 6144;

    const WireWindow = struct {
        name: []const u8 = "",
        x: ?f64 = null,
        y: ?f64 = null,
        w: ?f64 = null,
        h: ?f64 = null,
        collapsed: ?bool = null,
        z: ?f64 = null,
        visible: ?bool = null,
        opacity: ?f64 = null,
        dock: ?[]const u8 = null,
        group: ?f64 = null,
        active: ?bool = null,
        slot: ?f64 = null,
    };
    /// The `windows` array, parsed into a fixed list: more than `max_windows` entries is not a layout, so the parse
    /// needs no room for the entries whatever the file holds.
    const WireList = struct {
        items: [max_windows]WireWindow = undefined,
        len: usize = 0,

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !WireList {
            if (try source.next() != .array_begin) return error.UnexpectedToken;
            var list: WireList = .{};
            while (try source.peekNextTokenType() != .array_end) {
                if (list.len == max_windows) return error.LengthMismatch;
                list.items[list.len] = try std.json.innerParse(WireWindow, a, source, options);
                list.len += 1;
            }
            _ = try source.next();
            return list;
        }
    };
    const Wire = struct {
        version: u32 = 0,
        customized: ?bool = null,
        idle_fade: ?f64 = null,
        dock_sizes: ?[3]f64 = null,
        windows: ?WireList = null,
    };

    pub const ParseError = error{
        /// Not a version-2 or version-3 layout: not JSON, another version, a field of the wrong type or too many windows.
        NotALayout,
        /// The parse scratch ran out (deeply nested or heavily escaped input).
        OutOfMemory,
    };

    /// Reads a layout over the current states, which stay the defaults for whatever the bytes lack: unknown windows
    /// are skipped, absent or out-of-range fields keep the default or clamp to the bounds, and bytes that are not a
    /// layout of this version change nothing.
    pub fn parse(set: *Set, bytes: []const u8) ParseError!void {
        if (bytes.len > max_file_bytes) return error.NotALayout;
        set.saved = null;
        // The entries go into `WireList`; the scratch holds the scanner's nesting stack and the strings that need
        // unescaping (names without escapes point into `bytes`), which a file of `max_file_bytes` cannot outgrow.
        var scratch: [16 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const wire = std.json.parseFromSliceLeaky(Wire, fixed.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotALayout,
        };
        // A version-2 layout has no docks: every window floats.
        if (wire.version != version and wire.version != 2) return error.NotALayout;
        const docks = wire.version == version;
        if (wire.customized) |on| set.customized = on;
        if (docks) if (wire.dock_sizes) |sizes| for (sizes, &set.dock_size) |v, *size| {
            size.* = coordinate(std.math.clamp(v, 0, 100000), size.*);
        };
        for (0..3) |e| set.dock_size[e] = set.clampDock(e, set.dock_size[e], 0);
        if (wire.idle_fade) |f| if (std.math.isFinite(f)) {
            set.idle_fade = @floatCast(std.math.clamp(f, 0.1, 1));
        };
        const entries: []const WireWindow = if (wire.windows) |*list| list.items[0..list.len] else &.{};
        for (entries) |entry| {
            const i = set.index(entry.name) orelse continue;
            const s = &set.items[i].state;
            if (entry.x) |v| s.rect.x = coordinate(v, s.rect.x);
            if (entry.y) |v| s.rect.y = coordinate(v, s.rect.y);
            if (entry.w) |v| s.rect.w = coordinate(v, s.rect.w);
            if (entry.h) |v| s.rect.h = coordinate(v, s.rect.h);
            if (entry.collapsed) |v| s.collapsed = v;
            if (entry.visible) |v| s.visible = v;
            if (entry.z) |v| s.z = @intFromFloat(std.math.clamp(@round(coordinate(v, 0)), 0, z_limit));
            if (entry.opacity) |v| s.opacity = std.math.clamp(coordinate(v, 1), 0.1, 1);
            if (docks) {
                if (entry.dock) |name| s.dock = std.meta.stringToEnum(Dock, name) orelse .float;
                if (entry.group) |v| s.group = @intFromFloat(std.math.clamp(@round(coordinate(v, 0)), 0, 255));
                if (entry.active) |v| s.active = v;
                if (entry.slot) |v| s.slot = @intFromFloat(std.math.clamp(@round(coordinate(v, 0)), 0, 255));
            }
            set.items[i].fold = if (s.collapsed) 1 else 0;
        }
        set.normalizeZ();
        set.normalizeGroups();
        set.fit();
        set.dirty = false;
    }

    fn coordinate(v: f64, fallback: f32) f32 {
        if (!std.math.isFinite(v)) return fallback;
        return @floatCast(std.math.clamp(v, -100000, 100000));
    }
};

// ── tests ───────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn near(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.01);
}

const test_configs = [_]Config{
    .{ .name = "alpha", .title = "Alpha", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 100, .y = 100, .w = 200, .h = 150 } } },
    .{ .name = "beta", .title = "Beta", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 150, .y = 130, .w = 200, .h = 150 } } },
    .{ .name = "gamma", .title = "Gamma", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 600, .y = 20, .w = 150, .h = 100 }, .visible = false } },
};

const test_skin: Skin = .{};
const bar_height = test_skin.bar_height;
const border = test_skin.border;

fn rig(buffer: *[3]Window) Set {
    var set = Set.init(buffer, &test_configs) catch unreachable;
    set.setBounds(.{ .x = 0, .y = 50, .w = 800, .h = 500 });
    return set;
}

test "window: dragging by the title bar waits for the slop, follows the grab point and stays inside the bounds" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    // Alpha's title bar at (120, 110), Beta is not there.
    const hit = set.press(120, 110).?;
    try testing.expectEqual(Part.title, hit.part);
    try testing.expectEqual(@as(usize, 0), hit.window);
    try testing.expect(set.move(122, 111));
    try testing.expect(!set.dragging());
    try near(100, set.items[0].state.rect.x);
    try testing.expect(set.move(220, 160));
    try testing.expect(set.dragging());
    try near(200, set.items[0].state.rect.x);
    try near(150, set.items[0].state.rect.y);
    try testing.expect(set.customized and set.dirty);
    // Far past the right and top edges: flush against the bounds.
    _ = set.move(5000, -500);
    try near(600, set.items[0].state.rect.x);
    try near(50, set.items[0].state.rect.y);
    try testing.expect(set.release());
    try testing.expect(!set.dragging());
    try testing.expect(!set.move(0, 0));
}

test "window: a cancelled drag keeps the window where it is and ends the press" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    _ = set.press(120, 110);
    _ = set.move(160, 150);
    set.cancel();
    try testing.expect(!set.dragging());
    try testing.expect(!set.move(300, 300));
    try near(140, set.items[0].state.rect.x);
    try testing.expect(!set.release());
}

test "window: resizing from edges and corners clamps to the minimum size and the bounds" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    // The right edge of Alpha is x = 300; grab it from outside by 2 px.
    var hit = set.press(302, 115).?;
    try testing.expectEqual(Part.edge, hit.part);
    try testing.expect(hit.edge.right and !hit.edge.left and !hit.edge.top and !hit.edge.bottom);
    _ = set.move(352, 180);
    try near(250, set.items[0].state.rect.w);
    try near(100, set.items[0].state.rect.x);
    _ = set.move(0, 180);
    try near(100, set.items[0].state.rect.w);
    _ = set.move(9000, 180);
    try near(700, set.items[0].state.rect.w);
    try testing.expect(set.release());
    // The top-left corner moves the origin and keeps the far corner fixed, down to the minimum size.
    hit = set.press(100, 100).?;
    try testing.expect(hit.edge.left and hit.edge.top);
    _ = set.move(5000, 5000);
    const r = set.items[0].state.rect;
    try near(800, r.x + r.w);
    try near(250, r.y + r.h);
    try near(100, r.w);
    try near(60, r.h);
    _ = set.move(-900, -900);
    try near(0, set.items[0].state.rect.x);
    try near(50, set.items[0].state.rect.y);
    try near(800, set.items[0].state.rect.x + set.items[0].state.rect.w);
    _ = set.release();
}

test "window: collapse folds to the title bar, hides the body and refuses resizing" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    set.toggleCollapse(0);
    try testing.expect(set.settling());
    var frames: usize = 0;
    while (set.step(0.016)) frames += 1;
    try testing.expect(frames >= 7 and frames <= 10);
    try near(bar_height, set.shown(0).h);
    try near(150, set.items[0].state.rect.h);
    try testing.expect(!set.bodyVisible(0));
    // Below the title bar is now nothing, and there is no resize band.
    try testing.expect(set.at(120, 200) == null);
    try testing.expect(set.at(302, 110) == null);
    set.toggleCollapse(0);
    while (set.step(0.016)) {}
    try near(150, set.shown(0).h);
    try near(150, set.bodyRect(0).h + bar_height + border);
    set.toggleCollapse(0);
    _ = set.step(0.05);
    try near(150, set.bodyRect(0).h + bar_height + border);
    set.toggleCollapse(0);
    while (set.step(0.016)) {}
    // A double click on the title bar folds it.
    _ = set.press(120, 110);
    _ = set.release();
    _ = set.step(0.1);
    _ = set.press(120, 110);
    _ = set.release();
    try testing.expect(set.items[0].state.collapsed);
    // A slow second click does not.
    set.toggleCollapse(0);
    _ = set.press(120, 110);
    _ = set.release();
    _ = set.step(0.5);
    _ = set.press(120, 110);
    _ = set.release();
    try testing.expect(!set.items[0].state.collapsed);
}

test "window: expanding a collapsed window at the bottom keeps it inside the bounds" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    set.setCollapsed(0, true);
    set.items[0].state.rect.y = 50 + 500 - bar_height;
    set.constrain(0);
    try near(50 + 500 - bar_height, set.items[0].state.rect.y);
    set.setCollapsed(0, false);
    try near(50 + 500 - 150, set.items[0].state.rect.y);
}

test "window: a press raises and focuses, and a press on nothing blurs" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    try testing.expect(set.items[1].state.z > set.items[0].state.z);
    // Alpha at the part not covered by Beta (x 150..350, y 130..280).
    const hit = set.press(120, 110).?;
    try testing.expectEqual(@as(usize, 0), hit.window);
    try testing.expect(set.items[0].state.z > set.items[1].state.z);
    try testing.expectEqual(@as(?usize, 0), set.focused);
    try testing.expect(set.order_dirty);
    _ = set.release();
    _ = set.press(500, 400);
    try testing.expectEqual(@as(?usize, null), set.focused);
    // Raising the top window again changes nothing.
    set.dirty = false;
    set.raise(0);
    try testing.expect(!set.dirty);
}

test "window: the hit test returns the topmost window through overlaps and nothing outside the rectangles" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    // (200, 150) is in both Alpha and Beta; Beta was created last, so it is in front.
    try testing.expectEqual(@as(usize, 1), set.at(200, 150).?.window);
    try testing.expectEqual(Part.body, set.at(200, 200).?.part);
    set.raise(0);
    try testing.expectEqual(@as(usize, 0), set.at(200, 200).?.window);
    // Beta's title bar is not covered by Alpha's body? It is: Alpha is in front now.
    try testing.expectEqual(@as(usize, 0), set.at(200, 150).?.window);
    // The hidden Gamma never hits; outside every rectangle (past the grip band) is the game.
    try testing.expect(set.at(650, 40) == null);
    try testing.expect(set.at(20, 20) == null);
    try testing.expect(set.at(90, 90) == null);
    set.show(2);
    try testing.expectEqual(@as(usize, 2), set.at(650, 40 + bar_height).?.window);
    set.hide(2);
    try testing.expect(set.at(650, 100) == null);
}

test "window: a wider resize band lets a finger grab an edge from further out and in" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    // Alpha spans x 100..300. A mouse's band is 3 outside and 2 inside; a finger's is wider.
    try testing.expect(set.at(92, 200) == null);
    try testing.expectEqual(Part.body, set.at(108, 200).?.part);
    set.grip_band_out = 10;
    set.grip_band_in = 10;
    try testing.expectEqual(Part.edge, set.at(92, 200).?.part);
    try testing.expect(set.at(92, 200).?.edge.left);
    try testing.expectEqual(Part.edge, set.at(108, 200).?.part);
}

test "window: title bar buttons are parts and the buttons' nodes map back to their window" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    // Alpha spans x 100..300, y 100..250; the close button is at its top right.
    const close = set.at(300 + test_skin.close.x + 5, 100 + test_skin.close.y + 5).?;
    try testing.expectEqual(Part.close, close.part);
    const collapse = set.at(300 + test_skin.collapse.x + 5, 100 + test_skin.collapse.y + 5).?;
    try testing.expectEqual(Part.collapse, collapse.part);
    try testing.expectEqual(Part.title, set.at(120, 110).?.part);
    set.items[0].binding = .{ .frame = 1, .title = 2, .collapse = 3, .close = 5, .focus = 6, .body = 7 };
    try testing.expectEqual(Part.close, set.partOfNode(5).?.part);
    try testing.expectEqual(@as(usize, 0), set.partOfNode(3).?.window);
    try testing.expect(set.partOfNode(99) == null);
    // A press on a button raises and focuses but starts no drag.
    _ = set.press(300 + test_skin.close.x + 5, 100 + test_skin.close.y + 5);
    try testing.expect(!set.move(500, 400));
}

test "window: init refuses more windows than the set or the buffer holds" {
    var small: [2]Window = undefined;
    try testing.expectError(error.TooManyWindows, Set.init(&small, &test_configs));
    var many: [max_windows + 1]Config = @splat(.{ .name = "w", .title = "W" });
    var big: [max_windows + 1]Window = undefined;
    try testing.expectError(error.TooManyWindows, Set.init(&big, &many));
}

test "window: a transient window shows and hits without opening in the saved layout" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    set.dirty = false;
    set.setTransient(2, true);
    try testing.expect(set.open(2));
    try testing.expectEqual(@as(?usize, 2), set.focused);
    // Raising and folding it are not layout changes: nothing is marked to save.
    set.setCollapsed(2, true);
    set.setCollapsed(2, false);
    try testing.expect(!set.dirty and !set.customized);
    set.raise(0);
    set.dirty = false;
    set.raise(2);
    try testing.expect(set.items[2].state.z > set.items[0].state.z and !set.dirty);
    try testing.expectEqual(@as(usize, 2), set.at(650, 40 + bar_height).?.window);
    try testing.expect(!set.items[2].state.visible);
    set.setTransient(2, false);
    try testing.expect(!set.open(2));
    try testing.expectEqual(@as(?usize, null), set.focused);
}

test "window: hiding the focused window blurs it and ends its drag; show brings it back in front and focused" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    _ = set.press(120, 110);
    _ = set.move(200, 200);
    set.hide(0);
    try testing.expectEqual(@as(?usize, null), set.focused);
    try testing.expect(!set.dragging());
    try testing.expect(set.at(120, 150) == null);
    set.show(0);
    try testing.expectEqual(@as(?usize, 0), set.focused);
    try testing.expectEqual(@as(usize, 0), set.at(200, 200).?.window);
}

test "window: bounds changes pull windows back and idle fade follows the pointer" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    set.setBounds(.{ .x = 0, .y = 50, .w = 320, .h = 200 });
    const r = set.items[1].state.rect;
    try testing.expect(r.x + r.w <= 320 and r.y + r.h <= 250 and r.x >= 0 and r.y >= 50);
    // Too small for the minimum size: flush top-left, title bar reachable.
    set.setBounds(.{ .x = 0, .y = 50, .w = 60, .h = 40 });
    try near(0, set.items[0].state.rect.x);
    try near(50, set.items[0].state.rect.y);
    try near(100, set.items[0].state.rect.w);
    try testing.expectEqual(@as(u8, 255), set.alphaByte(0));
    set.setIdleFade(0.5);
    try testing.expectEqual(@as(u8, 128), set.alphaByte(0));
    set.setBounds(.{ .x = 0, .y = 50, .w = 800, .h = 500 });
    set.items[1].state.rect.x = 400;
    set.hover(set.items[0].state.rect.x + 10, set.items[0].state.rect.y + 10);
    try testing.expectEqual(@as(?usize, 0), set.hovered);
    try testing.expectEqual(@as(u8, 255), set.alphaByte(0));
    try testing.expectEqual(@as(u8, 128), set.alphaByte(1));
    set.setOpacity(0, 0.5);
    try testing.expectEqual(@as(u8, 128), set.alphaByte(0));
    set.hoverLeave();
    try testing.expectEqual(@as(u8, 64), set.alphaByte(0));
}

test "window: a layout round-trips by name and unknown, missing or damaged input falls back to the defaults" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    _ = set.press(120, 110);
    _ = set.move(220, 200);
    _ = set.release();
    set.setCollapsed(1, true);
    set.setOpacity(1, 0.75);
    set.setIdleFade(0.6);
    set.show(2);
    var bytes: [Set.writeBound(3)]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try set.write(&w);
    var other_buffer: [3]Window = undefined;
    var other = rig(&other_buffer);
    try other.parse(w.buffered());
    for (set.items, other.items) |a, b| {
        try testing.expectEqualStrings(a.name, b.name);
        try near(a.state.rect.x, b.state.rect.x);
        try near(a.state.rect.y, b.state.rect.y);
        try near(a.state.rect.w, b.state.rect.w);
        try near(a.state.rect.h, b.state.rect.h);
        try testing.expectEqual(a.state.collapsed, b.state.collapsed);
        try testing.expectEqual(a.state.visible, b.state.visible);
        try near(a.state.opacity, b.state.opacity);
    }
    // The z values are ranks again after a read, so the order is what carries over.
    for (set.items, 0..) |a, i| for (set.items, 0..) |b, j| {
        try testing.expectEqual(a.state.z < b.state.z, other.items[i].state.z < other.items[j].state.z);
    };
    try testing.expect(other.customized);
    try near(0.6, other.idle_fade);
    try testing.expectEqual(@as(f32, 1), other.items[1].fold);

    // Bad input leaves the configured states alone.
    const defaults = [_]State{ test_configs[0].state, test_configs[1].state, test_configs[2].state };
    for ([_][]const u8{ "", "not json", "{", "[]", "{\"version\":1,\"windows\":[]}", "{\"version\":2,\"windows\":3}", "{\"version\":2,\"windows\":[{\"name\":5}]}" }) |bad| {
        var fresh_buffer: [3]Window = undefined;
        var fresh = rig(&fresh_buffer);
        try testing.expectError(error.NotALayout, fresh.parse(bad));
        for (fresh.items, defaults) |item, d| try near(d.rect.x, item.state.rect.x);
        try testing.expect(!fresh.customized);
    }
}

test "window: a file of max_file_bytes with more entries than max_windows is not a layout, not a scratch overflow" {
    var bytes: [Set.max_file_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try w.writeAll("{\"version\":2,\"windows\":[{}");
    while (w.end + 4 < bytes.len) try w.writeAll(",{}");
    try w.writeAll("]}");
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    try testing.expectError(error.NotALayout, set.parse(w.buffered()));
    // Exactly `max_windows` entries still read.
    var few: [512]u8 = undefined;
    var f: std.Io.Writer = .fixed(&few);
    try f.writeAll("{\"version\":2,\"windows\":[{\"name\":\"alpha\",\"x\":120}");
    for (1..max_windows) |_| try f.writeAll(",{\"name\":\"nobody\"}");
    try f.writeAll("]}");
    try set.parse(f.buffered());
    try near(120, set.items[0].state.rect.x);
}

test "window: odd values clamp, unknown names are skipped and missing fields keep their defaults" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    const odd =
        \\{"version":2,"windows":[
        \\ {"name":"alpha","x":-5000,"y":99999,"w":1,"h":999999,"opacity":9,"z":-4},
        \\ {"name":"nobody","x":1},
        \\ {"name":"beta","collapsed":true}
        \\]}
    ;
    try set.parse(odd);
    const a = set.items[0].state;
    try near(0, a.rect.x);
    try near(100, a.rect.w);
    try testing.expect(a.rect.h <= 500 and a.rect.y + a.rect.h <= 550);
    try near(1, a.opacity);
    const b = set.items[1].state;
    try testing.expect(b.collapsed);
    try near(150, b.rect.x);
    try near(200, b.rect.w);
    // The z values are ranks again: distinct and starting at one.
    var seen: [4]bool = @splat(false);
    for (set.items) |w| seen[w.state.z] = true;
    try testing.expect(seen[1] and seen[2] and seen[3]);
}

test "window: layout reset returns to the defaults and the draw order follows z" {
    var buffer: [3]Window = undefined;
    var set = rig(&buffer);
    _ = set.press(120, 110);
    _ = set.move(300, 300);
    _ = set.release();
    set.setCollapsed(1, true);
    try testing.expect(set.customized);
    set.resetLayout(null);
    try testing.expect(!set.customized);
    try near(100, set.items[0].state.rect.x);
    try testing.expect(!set.items[1].state.collapsed);
    try testing.expect(set.items[0].state.z < set.items[1].state.z);
    // States with a z stack in that order instead of the list's.
    var states = [_]State{ test_configs[0].state, test_configs[1].state, test_configs[2].state };
    states[0].z = 3;
    states[1].z = 1;
    states[2].z = 2;
    set.resetLayout(&states);
    try testing.expect(set.items[1].state.z < set.items[2].state.z and set.items[2].state.z < set.items[0].state.z);
}
