//! View/popup navigation as synchronous state machines. They decide; the host performs the returned `Op`s (load,
//! setup, show, hide, release) and reports each step back (`loaded`, `stepDone`, `transitionDone`). Replaces
//! ViewController / PopupController's async flow: a step that fails or is cancelled before its commit point is
//! reported with `ok = false` and rolls back without touching the stack or the current view.

const std = @import("std");
const resource = @import("resource.zig");

pub const TimeType = resource.TimeType;

pub const Layer = enum(u8) { view = 0, popup = 1 };

pub const OpKind = enum(u8) {
    /// Load/instantiate `id`, then call `loaded(id, ok)`.
    load = 0,
    /// Run Setup(`state`) on `id`, then call `stepDone(ok)` (views) / `popupSetupDone(id, ok)` (popups).
    setup = 1,
    /// Run GoBack(`state`) on `id` (the view being returned to), then call `stepDone(ok)`.
    go_back = 2,
    /// Refresh `id` with `state` in place, then call `stepDone(true)` (views); popups need no report.
    refresh = 3,
    /// Play the hide animation of `id` and deactivate it.
    hide = 4,
    /// Activate `id` and play its show animation.
    show = 5,
    /// Undo a step that failed or was cancelled before commit: keep `id` hidden, restore interactivity.
    abort = 6,
    /// TTL eviction: destroy `id` and release its resource reference.
    release = 7,
};

pub const Op = extern struct {
    kind: OpKind,
    layer: Layer,
    _pad: [2]u8 = .{ 0, 0 },
    id: u32,
    /// Opaque host state token (IViewState / IPopupState), 0 for none.
    state: u64 = 0,
};

pub const Ops = std.ArrayList(Op);

pub const Error = error{ Busy, InvalidState, NothingToGoBack, OutOfMemory };

// ---- history helpers (NavigationHistory; goldens in navigation-golden.json) -------------------------------------

pub const StackEntry = struct { view: u32, state: u64 };

pub fn findStateIndex(views: []const StackEntry, view: u32) ?usize {
    for (views, 0..) |e, i| if (e.view == view) return i;
    return null;
}

/// Unknown view: push. Known view (first match): drop everything above it and replace its state.
pub fn addViewState(gpa: std.mem.Allocator, views: *std.ArrayList(StackEntry), view: u32, state: u64) std.mem.Allocator.Error!void {
    if (findStateIndex(views.items, view)) |found| {
        views.shrinkRetainingCapacity(found + 1);
        views.items[found].state = state;
    } else {
        try views.append(gpa, .{ .view = view, .state = state });
    }
}

/// Sets the state of the topmost entry that is not `view`. False when every entry is `view`.
pub fn setNonCurrentState(views: []StackEntry, view: u32, state: u64) bool {
    var i = views.len;
    while (i > 0) {
        i -= 1;
        if (views[i].view == view) continue;
        views[i].state = state;
        return true;
    }
    return false;
}

/// Removes the first item equal to `item` (if any) and appends it.
pub fn movePopupToTop(comptime T: type, gpa: std.mem.Allocator, list: *std.ArrayList(T), item: T, comptime eql: fn (T, T) bool) std.mem.Allocator.Error!void {
    for (list.items, 0..) |e, i| if (eql(e, item)) {
        _ = list.orderedRemove(i);
        break;
    };
    try list.append(gpa, item);
}

fn idEql(a: u32, b: u32) bool {
    return a == b;
}

pub fn defaultTimeType(_: ?*anyopaque, _: u32) TimeType {
    return .short;
}

const Ttl = resource.TtlTable(u32);

fn emitReleases(gpa: std.mem.Allocator, ttl: *Ttl, shower: ?u32, layer: Layer, ops: *Ops) std.mem.Allocator.Error!void {
    var released: std.ArrayList(u32) = .empty;
    defer released.deinit(gpa);
    try ttl.update(gpa, shower, &released);
    for (released.items) |id| try ops.append(gpa, .{ .kind = .release, .layer = layer, .id = id });
}

// ---- views ------------------------------------------------------------------------------------------------------

pub const ViewNavigator = struct {
    const Phase = enum(u8) { idle, loading, stepping, refreshing, transitioning };
    const PendingKind = enum(u8) { switch_to, back };

    stack: std.ArrayList(StackEntry) = .empty,
    ttl: Ttl,
    current: ?u32 = null,

    phase: Phase = .idle,
    pending_kind: PendingKind = .switch_to,
    pending_view: u32 = 0,
    pending_state: u64 = 0,
    /// Views with an outstanding `load` op (a Preload or the pending transition's target).
    in_flight: std.ArrayList(u32) = .empty,

    pub fn init(time_type_fn: Ttl.TimeTypeFn, ctx: ?*anyopaque) ViewNavigator {
        return .{ .ttl = Ttl.init(time_type_fn, ctx) };
    }

    pub fn deinit(self: *ViewNavigator, gpa: std.mem.Allocator) void {
        self.stack.deinit(gpa);
        self.ttl.deinit(gpa);
        self.in_flight.deinit(gpa);
    }

    pub fn isLoaded(self: ViewNavigator, view: u32) bool {
        return self.ttl.get(view) != null;
    }

    pub fn isSameView(self: ViewNavigator, view: u32) bool {
        return self.current != null and self.current.? == view;
    }

    pub fn isBusy(self: ViewNavigator) bool {
        return self.phase != .idle;
    }

    /// Asks for `view` to become current. At most one transition at a time (`error.Busy` otherwise). Switching to the
    /// current view refreshes it only when `can_transition_to_self`.
    pub fn requestSwitch(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32, state: u64, can_transition_to_self: bool) Error!void {
        if (self.phase != .idle) return error.Busy;
        if (self.isSameView(view)) {
            if (!can_transition_to_self) return;
            self.stack.items[self.stack.items.len - 1].state = state;
            self.phase = .refreshing;
            try ops.append(gpa, .{ .kind = .refresh, .layer = .view, .id = view, .state = state });
            return;
        }
        self.pending_kind = .switch_to;
        self.pending_view = view;
        self.pending_state = state;
        try self.loadOrProceed(gpa, ops);
    }

    /// Returns to the previous view on the stack (`error.NothingToGoBack` when there is none).
    pub fn requestBack(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        if (self.phase != .idle) return error.Busy;
        if (self.stack.items.len < 2) return error.NothingToGoBack;
        const top = self.stack.items[self.stack.items.len - 2];
        self.pending_kind = .back;
        self.pending_view = top.view;
        self.pending_state = top.state;
        try self.loadOrProceed(gpa, ops);
    }

    /// Starts loading `view` ahead of time. No-op when loaded or already loading.
    pub fn preload(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32) std.mem.Allocator.Error!void {
        if (self.isLoaded(view) or self.inFlight(view) != null) return;
        try self.in_flight.append(gpa, view);
        try ops.append(gpa, .{ .kind = .load, .layer = .view, .id = view });
    }

    fn inFlight(self: ViewNavigator, view: u32) ?usize {
        for (self.in_flight.items, 0..) |v, i| if (v == view) return i;
        return null;
    }

    fn loadOrProceed(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        const view = self.pending_view;
        if (!self.isLoaded(view)) {
            self.phase = .loading;
            if (self.inFlight(view) == null) {
                try self.in_flight.append(gpa, view);
                try ops.append(gpa, .{ .kind = .load, .layer = .view, .id = view });
            }
            return;
        }
        try self.beginStep(gpa, ops);
    }

    fn beginStep(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        self.phase = .stepping;
        switch (self.pending_kind) {
            .switch_to => try ops.append(gpa, .{ .kind = .setup, .layer = .view, .id = self.pending_view, .state = self.pending_state }),
            .back => {
                self.ttl.reserve(self.pending_view);
                try ops.append(gpa, .{ .kind = .go_back, .layer = .view, .id = self.pending_view, .state = self.pending_state });
            },
        }
    }

    /// The host finished (or failed) loading `view`. A failed load abandons the pending transition, if it waited.
    pub fn loaded(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32, ok: bool) Error!void {
        if (self.inFlight(view)) |i| _ = self.in_flight.swapRemove(i);
        if (ok and !self.isLoaded(view)) try self.ttl.add(gpa, view, self.ttl.time_type_fn(self.ttl.ctx, view));
        if (self.phase != .loading or self.pending_view != view) return;
        if (!ok) {
            self.phase = .idle;
            return;
        }
        try self.beginStep(gpa, ops);
    }

    /// Reports the outcome of the `setup` / `go_back` / `refresh` op. `ok` commits (stack and current view change,
    /// hide + show ops follow); `!ok` rolls back and leaves the previous view current.
    pub fn stepDone(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, ok: bool) Error!void {
        switch (self.phase) {
            .refreshing => {
                self.phase = .idle;
            },
            .stepping => switch (self.pending_kind) {
                .switch_to => {
                    const view = self.pending_view;
                    if (!ok) {
                        try ops.append(gpa, .{ .kind = .abort, .layer = .view, .id = view });
                        self.phase = .idle;
                        return;
                    }
                    try addViewState(gpa, &self.stack, view, self.pending_state);
                    const prev = self.current;
                    self.current = view;
                    self.phase = .transitioning;
                    if (prev) |p| try ops.append(gpa, .{ .kind = .hide, .layer = .view, .id = p });
                    try ops.append(gpa, .{ .kind = .show, .layer = .view, .id = view, .state = self.pending_state });
                },
                .back => {
                    const view = self.pending_view;
                    if (!ok) {
                        // The reserve was taken when GoBack started; balance it so the target can age out again.
                        self.ttl.free(view);
                        try ops.append(gpa, .{ .kind = .abort, .layer = .view, .id = view });
                        self.phase = .idle;
                        return;
                    }
                    const leaving = self.current.?;
                    _ = self.stack.pop();
                    self.ttl.stopReserve(leaving);
                    self.current = view;
                    self.phase = .transitioning;
                    try ops.append(gpa, .{ .kind = .hide, .layer = .view, .id = leaving });
                    try ops.append(gpa, .{ .kind = .show, .layer = .view, .id = view, .state = self.pending_state });
                },
            },
            else => return error.InvalidState,
        }
    }

    /// The host finished the hide/show ops of a committed transition.
    pub fn transitionDone(self: *ViewNavigator) void {
        if (self.phase == .transitioning) self.phase = .idle;
    }

    /// Updates the stored state of `view` (current view or the topmost other entry). False if nothing was updated.
    pub fn setState(self: *ViewNavigator, view: u32, state: u64) bool {
        const cur = self.current orelse return false;
        if (cur == view) {
            std.debug.assert(self.stack.items[self.stack.items.len - 1].view == cur);
            self.stack.items[self.stack.items.len - 1].state = state;
            return true;
        }
        return setNonCurrentState(self.stack.items, view, state);
    }

    pub fn reserve(self: *ViewNavigator, view: u32) void {
        self.ttl.reserve(view);
    }

    /// One TTL tick (the host calls it once per second of unscaled time). Never ages the current view.
    pub fn tick(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) std.mem.Allocator.Error!void {
        const cur = self.current orelse return;
        try emitReleases(gpa, &self.ttl, cur, .view, ops);
    }
};

// ---- popups -----------------------------------------------------------------------------------------------------

pub const PopupNavigator = struct {
    const Pending = struct { id: u32, state: u64 };

    stack: std.ArrayList(u32) = .empty,
    ttl: Ttl,
    waiting: std.ArrayList(Pending) = .empty,
    in_flight: std.ArrayList(u32) = .empty,

    pub fn init(time_type_fn: Ttl.TimeTypeFn, ctx: ?*anyopaque) PopupNavigator {
        return .{ .ttl = Ttl.init(time_type_fn, ctx) };
    }

    pub fn deinit(self: *PopupNavigator, gpa: std.mem.Allocator) void {
        self.stack.deinit(gpa);
        self.ttl.deinit(gpa);
        self.waiting.deinit(gpa);
        self.in_flight.deinit(gpa);
    }

    pub fn top(self: PopupNavigator) ?u32 {
        return if (self.stack.items.len > 0) self.stack.items[self.stack.items.len - 1] else null;
    }

    pub fn isOpen(self: PopupNavigator, id: u32) bool {
        return std.mem.indexOfScalar(u32, self.stack.items, id) != null;
    }

    pub fn isLoaded(self: PopupNavigator, id: u32) bool {
        return self.ttl.get(id) != null;
    }

    pub fn show(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops, id: u32, state: u64) std.mem.Allocator.Error!void {
        if (self.isLoaded(id)) return self.proceed(gpa, ops, id, state);
        try self.waiting.append(gpa, .{ .id = id, .state = state });
        if (std.mem.indexOfScalar(u32, self.in_flight.items, id) == null) {
            try self.in_flight.append(gpa, id);
            try ops.append(gpa, .{ .kind = .load, .layer = .popup, .id = id });
        }
    }

    fn proceed(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops, id: u32, state: u64) std.mem.Allocator.Error!void {
        if (self.top()) |tp| if (tp == id) {
            try ops.append(gpa, .{ .kind = .refresh, .layer = .popup, .id = id, .state = state });
            return;
        };
        try movePopupToTop(u32, gpa, &self.stack, id, idEql);
        self.ttl.reserve(id);
        try ops.append(gpa, .{ .kind = .setup, .layer = .popup, .id = id, .state = state });
    }

    /// Load finished. A failed load drops every `show` that waited on `id`.
    pub fn loaded(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops, id: u32, ok: bool) std.mem.Allocator.Error!void {
        if (std.mem.indexOfScalar(u32, self.in_flight.items, id)) |i| _ = self.in_flight.swapRemove(i);
        if (ok and !self.isLoaded(id)) try self.ttl.add(gpa, id, self.ttl.time_type_fn(self.ttl.ctx, id));
        var i: usize = 0;
        while (i < self.waiting.items.len) {
            const w = self.waiting.items[i];
            if (w.id != id) {
                i += 1;
                continue;
            }
            _ = self.waiting.orderedRemove(i);
            if (ok) try self.proceed(gpa, ops, w.id, w.state);
        }
    }

    /// Setup finished. If the popup was hidden while setting up it stays hidden; `!ok` (cancelled open) undoes the
    /// registration.
    pub fn setupDone(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops, id: u32, ok: bool) std.mem.Allocator.Error!void {
        const idx = std.mem.indexOfScalar(u32, self.stack.items, id) orelse return;
        if (ok) {
            try ops.append(gpa, .{ .kind = .show, .layer = .popup, .id = id });
            return;
        }
        _ = self.stack.orderedRemove(idx);
        try self.ttl.add(gpa, id, self.ttl.time_type_fn(self.ttl.ctx, id));
        try ops.append(gpa, .{ .kind = .abort, .layer = .popup, .id = id });
    }

    /// Takes `id` off the stack and starts its TTL clock; the host plays the hide animation.
    pub fn hide(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops, id: u32) std.mem.Allocator.Error!void {
        const idx = std.mem.indexOfScalar(u32, self.stack.items, id) orelse return;
        _ = self.stack.orderedRemove(idx);
        try self.ttl.add(gpa, id, self.ttl.time_type_fn(self.ttl.ctx, id));
        try ops.append(gpa, .{ .kind = .hide, .layer = .popup, .id = id });
    }

    pub fn hideTop(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops) std.mem.Allocator.Error!void {
        if (self.top()) |tp| try self.hide(gpa, ops, tp);
    }

    /// Hides every open popup (bottom to top order of the ops) and releases all reserves.
    pub fn hideAll(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops) std.mem.Allocator.Error!void {
        for (self.stack.items) |id| try ops.append(gpa, .{ .kind = .hide, .layer = .popup, .id = id });
        self.stack.clearRetainingCapacity();
        self.ttl.freeAll();
    }

    pub fn reserve(self: *PopupNavigator, id: u32) void {
        self.ttl.reserve(id);
    }

    pub fn stopReserve(self: *PopupNavigator, id: u32) void {
        self.ttl.stopReserve(id);
    }

    pub fn tick(self: *PopupNavigator, gpa: std.mem.Allocator, ops: *Ops) std.mem.Allocator.Error!void {
        try emitReleases(gpa, &self.ttl, null, .popup, ops);
    }
};

// ---- tests ------------------------------------------------------------------------------------------------------

const t = std.testing;

fn expectOps(ops: Ops, expected: []const struct { OpKind, u32 }) !void {
    try t.expectEqual(expected.len, ops.items.len);
    for (expected, ops.items) |e, o| {
        try t.expectEqual(e[0], o.kind);
        try t.expectEqual(e[1], o.id);
    }
}

// Golden: navigation-golden.json (NavigationTrace). State tokens: a=1 b=2 c=3 return=4 duplicate=5 different=6.
test "history golden" {
    const gpa = t.allocator;
    var views: std.ArrayList(StackEntry) = .empty;
    defer views.deinit(gpa);
    try t.expectEqual(@as(?usize, null), findStateIndex(views.items, 1));
    try addViewState(gpa, &views, 1, 1);
    try addViewState(gpa, &views, 2, 2);
    try addViewState(gpa, &views, 3, 3);
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 1 }, .{ .view = 2, .state = 2 }, .{ .view = 3, .state = 3 } }, views.items);
    // history-truncate
    try addViewState(gpa, &views, 2, 4);
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 1 }, .{ .view = 2, .state = 4 } }, views.items);
    // history-first-match: a duplicate of view 2 is dropped by the next add, which nulls the first match.
    try views.append(gpa, .{ .view = 2, .state = 5 });
    try addViewState(gpa, &views, 2, 0);
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 1 }, .{ .view = 2, .state = 0 } }, views.items);
    // history-set-other
    try t.expect(setNonCurrentState(views.items, 2, 6));
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 6 }, .{ .view = 2, .state = 0 } }, views.items);
    var only: [1]StackEntry = .{.{ .view = 2, .state = 0 }};
    try t.expect(!setNonCurrentState(&only, 2, 0));
}

test "popup move-to-top golden" {
    const gpa = t.allocator;
    const P = struct { id: u32, name: u8 };
    const eql = struct {
        fn f(a: P, b: P) bool {
            return a.id == b.id;
        }
    }.f;
    var list: std.ArrayList(P) = .empty;
    defer list.deinit(gpa);
    const a: P = .{ .id = 1, .name = 'a' };
    const b: P = .{ .id = 2, .name = 'b' };
    const dup: P = .{ .id = 1, .name = 'D' };
    try list.appendSlice(gpa, &.{ a, b, a });
    try movePopupToTop(P, gpa, &list, dup, eql);
    try t.expectEqualSlices(u8, "baD", &.{ list.items[0].name, list.items[1].name, list.items[2].name });
    try movePopupToTop(P, gpa, &list, b, eql);
    try t.expectEqualSlices(u8, "aDb", &.{ list.items[0].name, list.items[1].name, list.items[2].name });
    var empty: std.ArrayList(P) = .empty;
    defer empty.deinit(gpa);
    try movePopupToTop(P, gpa, &empty, a, eql);
    try t.expectEqual(@as(usize, 1), empty.items.len);
}

test "view switch, back, rollback and refresh" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);

    // First view: load -> setup -> commit -> show (no previous view to hide).
    try nav.requestSwitch(gpa, &ops, 1, 10, false);
    try expectOps(ops, &.{.{ .load, 1 }});
    try t.expectError(error.Busy, nav.requestSwitch(gpa, &ops, 2, 0, false));
    ops.clearRetainingCapacity();
    try nav.loaded(gpa, &ops, 1, true);
    try expectOps(ops, &.{.{ .setup, 1 }});
    ops.clearRetainingCapacity();
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{.{ .show, 1 }});
    try t.expectEqual(@as(?u32, 1), nav.current);
    nav.transitionDone();

    // Second view: setup fails -> abort, view 1 stays current and the stack is untouched.
    ops.clearRetainingCapacity();
    try nav.requestSwitch(gpa, &ops, 2, 20, false);
    try nav.loaded(gpa, &ops, 2, true);
    ops.clearRetainingCapacity();
    try nav.stepDone(gpa, &ops, false);
    try expectOps(ops, &.{.{ .abort, 2 }});
    try t.expectEqual(@as(?u32, 1), nav.current);
    try t.expectEqual(@as(usize, 1), nav.stack.items.len);
    try t.expect(!nav.isBusy());

    // Retry succeeds: hide previous, show new.
    ops.clearRetainingCapacity();
    try nav.requestSwitch(gpa, &ops, 2, 20, false);
    try expectOps(ops, &.{.{ .setup, 2 }}); // already loaded
    ops.clearRetainingCapacity();
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{ .{ .hide, 1 }, .{ .show, 2 } });
    nav.transitionDone();

    // Same view without self-transition: nothing. With it: refresh.
    ops.clearRetainingCapacity();
    try nav.requestSwitch(gpa, &ops, 2, 21, false);
    try t.expectEqual(@as(usize, 0), ops.items.len);
    try nav.requestSwitch(gpa, &ops, 2, 21, true);
    try expectOps(ops, &.{.{ .refresh, 2 }});
    try nav.stepDone(gpa, &ops, true);
    try t.expectEqual(@as(u64, 21), nav.stack.items[1].state);

    // Back: go_back on view 1 with its stored state, then pop and swap.
    ops.clearRetainingCapacity();
    try nav.requestBack(gpa, &ops);
    try t.expectEqual(OpKind.go_back, ops.items[0].kind);
    try t.expectEqual(@as(u64, 10), ops.items[0].state);
    ops.clearRetainingCapacity();
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{ .{ .hide, 2 }, .{ .show, 1 } });
    try t.expectEqual(@as(usize, 1), nav.stack.items.len);
    nav.transitionDone();
    try t.expectError(error.NothingToGoBack, nav.requestBack(gpa, &ops));
}

test "view failed load abandons the transition; ttl evicts non-current views" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);

    try nav.requestSwitch(gpa, &ops, 1, 0, false);
    try nav.loaded(gpa, &ops, 1, false);
    try t.expect(!nav.isBusy());
    try t.expect(!nav.isLoaded(1));

    try nav.requestSwitch(gpa, &ops, 1, 0, false);
    try nav.loaded(gpa, &ops, 1, true);
    try nav.stepDone(gpa, &ops, true);
    nav.transitionDone();
    try nav.preload(gpa, &ops, 5);
    try nav.preload(gpa, &ops, 5); // already in flight
    try nav.loaded(gpa, &ops, 5, true);

    ops.clearRetainingCapacity();
    for (0..59) |_| try nav.tick(gpa, &ops);
    try t.expectEqual(@as(usize, 0), ops.items.len);
    try nav.tick(gpa, &ops); // short = 60 ticks; the current view is never aged
    try expectOps(ops, &.{.{ .release, 5 }});
    try t.expect(nav.isLoaded(1));
    try t.expect(!nav.isLoaded(5));
}

test "popup stack ordering, refresh, cancel and ttl" {
    const gpa = t.allocator;
    var pop = PopupNavigator.init(defaultTimeType, null);
    defer pop.deinit(gpa);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);

    try pop.show(gpa, &ops, 1, 0);
    try pop.show(gpa, &ops, 1, 0); // coalesces the load
    try expectOps(ops, &.{.{ .load, 1 }});
    ops.clearRetainingCapacity();
    try pop.loaded(gpa, &ops, 1, true);
    // Two waiting shows of the same popup: the first sets up, the second refreshes the (now top) popup.
    try expectOps(ops, &.{ .{ .setup, 1 }, .{ .refresh, 1 } });
    ops.clearRetainingCapacity();
    try pop.setupDone(gpa, &ops, 1, true);
    try expectOps(ops, &.{.{ .show, 1 }});

    for ([_]u32{ 2, 3 }) |id| {
        try pop.show(gpa, &ops, id, 0);
        try pop.loaded(gpa, &ops, id, true);
        try pop.setupDone(gpa, &ops, id, true);
    }
    try t.expectEqualSlices(u32, &.{ 1, 2, 3 }, pop.stack.items);
    ops.clearRetainingCapacity();
    try pop.show(gpa, &ops, 1, 0); // back to top
    try t.expectEqualSlices(u32, &.{ 2, 3, 1 }, pop.stack.items);

    // Hidden while setting up: stays hidden.
    ops.clearRetainingCapacity();
    try pop.hide(gpa, &ops, 1);
    try pop.setupDone(gpa, &ops, 1, true);
    try expectOps(ops, &.{.{ .hide, 1 }});

    // Cancelled open rolls back.
    ops.clearRetainingCapacity();
    try pop.show(gpa, &ops, 1, 0);
    try pop.setupDone(gpa, &ops, 1, false);
    try t.expect(!pop.isOpen(1));
    try t.expectEqual(OpKind.abort, ops.items[ops.items.len - 1].kind);

    // hideAll then ttl: popup 2 and 3 were reserved by show; freeAll clears them and restarts the clock.
    ops.clearRetainingCapacity();
    try pop.hideAll(gpa, &ops);
    try t.expectEqual(@as(usize, 2), ops.items.len);
    try t.expect(pop.top() == null);
    ops.clearRetainingCapacity();
    for (0..60) |_| try pop.tick(gpa, &ops);
    // Popup 1 was reserved more often than it was freed (add keeps counts above 1, as the original), so it stays.
    try t.expectEqual(@as(usize, 2), ops.items.len);
    for (ops.items) |o| try t.expectEqual(OpKind.release, o.kind);
    try t.expect(pop.isLoaded(1));
    pop.stopReserve(1);
    ops.clearRetainingCapacity();
    for (0..60) |_| try pop.tick(gpa, &ops);
    try expectOps(ops, &.{.{ .release, 1 }});
}
