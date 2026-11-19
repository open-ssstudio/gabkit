//! View/popup navigation as synchronous state machines. They decide; the host performs the returned `Op`s (load,
//! setup, show, hide, release) and reports each step back (`loaded`, `stepDone`, `transitionDoneFor`).
//! Interruptible view history and lifecycle settle when an animation completes. Preparing a replacement leaves the
//! current animation in place until the target is ready.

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
    /// Replace the incoming view at sampled progress. If `id` is the outgoing view, drive it toward shown.
    retarget = 8,
    /// Reverse the current animation from its current progress, returning to the outgoing view.
    reverse = 9,
};

pub const Op = extern struct {
    kind: OpKind,
    layer: Layer,
    _pad: [2]u8 = .{ 0, 0 },
    id: u32,
    /// Opaque host state token (IViewState / IPopupState), 0 for none.
    state: u64 = 0,
    /// Shared by hide/show or set on retarget/reverse. Zero for non-animation work.
    animation_id: u64 = 0,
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

const ReleaseOps = struct {
    allocator: std.mem.Allocator,
    ops: *Ops,
    layer: Layer,

    fn append(out: ReleaseOps, id: u32) std.mem.Allocator.Error!void {
        try out.ops.append(out.allocator, .{ .kind = .release, .layer = out.layer, .id = id });
    }
};

// ---- views ------------------------------------------------------------------------------------------------------

pub const ViewNavigator = struct {
    const Phase = enum(u8) { idle, loading, stepping, refreshing, transitioning };
    const PendingKind = enum(u8) { switch_to, push, back };
    pub const InterruptPolicy = enum(u8) { replace = 0, cancel = 1, busy = 2 };
    const SourceReturn = struct { index: usize, kind: PendingKind, state: u64 };
    const Transition = struct {
        source: ?u32,
        target: StackEntry,
        kind: PendingKind,
        back_index: usize,
        committed: bool = false,
        reversing: bool = false,
        source_return: ?SourceReturn = null,
        finished: bool = false,
    };

    stack: std.ArrayList(StackEntry) = .empty,
    ttl: Ttl,
    current: ?u32 = null,
    interrupt_policy: InterruptPolicy = .busy,
    animation_id: u64 = 0,
    transition: ?Transition = null,

    phase: Phase = .idle,
    pending_kind: PendingKind = .switch_to,
    pending_view: u32 = 0,
    pending_state: u64 = 0,
    pending_back_index: usize = 0,
    /// Views with an outstanding `load` op (a Preload or the pending transition's target).
    in_flight: std.ArrayList(u32) = .empty,

    pub fn init(time_type_fn: Ttl.TimeTypeFn, ctx: ?*anyopaque) ViewNavigator {
        return .{ .ttl = Ttl.init(time_type_fn, ctx) };
    }

    pub fn setInterruptPolicy(self: *ViewNavigator, policy: InterruptPolicy) void {
        self.interrupt_policy = policy;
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

    /// Switch adds a new history entry or rewinds history to a matching view.
    pub fn requestSwitch(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32, state: u64, can_transition_to_self: bool) Error!void {
        try self.request(gpa, ops, .switch_to, view, state, can_transition_to_self);
    }

    /// Push adds a history entry even if the view occurs earlier in history.
    pub fn requestPush(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32, state: u64) Error!void {
        try self.request(gpa, ops, .push, view, state, false);
    }

    fn request(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, kind: PendingKind, view: u32, state: u64, refresh: bool) Error!void {
        if (self.phase != .idle and self.interrupt_policy == .busy) return error.Busy;
        switch (self.phase) {
            .idle => if (kind != .back and self.isSameView(view)) {
                if (!refresh) return;
                try ops.append(gpa, .{ .kind = .refresh, .layer = .view, .id = view, .state = state });
                self.stack.items[self.stack.items.len - 1].state = state;
                self.phase = .refreshing;
                return;
            },
            .stepping => {
                if (self.pending_view == view and self.pending_kind == kind and self.pending_state == state) return;
                return error.Busy;
            },
            .transitioning, .loading => {
                if (self.phase == .loading and self.pending_view == view and
                    self.pending_kind == kind and self.pending_state == state) return;
                const active = self.transition orelse return error.Busy;
                if (active.committed) return error.Busy;
                if (active.source == view and kind != .back) {
                    if (self.transition.?.source_return) |*target| {
                        if (kind == .push or refresh or target.kind != kind) target.state = state;
                        target.kind = kind;
                        target.index = if (kind == .push) self.stack.items.len - 1 else findStateIndex(self.stack.items, view).?;
                        self.resumeTransition();
                        return;
                    }
                }
                if (active.target.view == view and !active.reversing) {
                    if (kind == .push) try self.stack.ensureUnusedCapacity(gpa, 1);
                    if (active.kind == .back and kind != .back) self.ttl.free(view);
                    if (kind == .push or refresh or active.kind != kind) self.transition.?.target.state = state;
                    self.transition.?.kind = kind;
                    self.resumeTransition();
                    return;
                }
                if (kind != .back and (active.source == view or (active.source != null and self.interrupt_policy == .cancel)))
                    return self.returnToSource(gpa, ops, null);
            },
            else => return error.Busy,
        }
        // A successful step can append a history entry when the animation settles.
        if (kind == .push or (kind == .switch_to and findStateIndex(self.stack.items, view) == null))
            try self.stack.ensureUnusedCapacity(gpa, 1);
        const previous = .{ self.pending_kind, self.pending_view, self.pending_state };
        self.pending_kind = kind;
        self.pending_view = view;
        self.pending_state = state;
        errdefer self.pending_kind, self.pending_view, self.pending_state = previous;
        try self.loadOrProceed(gpa, ops);
    }

    fn returnToSource(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, rewind_index: ?usize) Error!void {
        const active = &self.transition.?;
        if (active.reversing and rewind_index == null) {
            active.source_return = null;
            self.resumeTransition();
            return;
        }
        const source = active.source.?;
        const id = nextAnimationId(self.animation_id);
        const state = if (rewind_index) |_| self.pending_state else 0;
        try ops.append(gpa, .{
            .kind = if (rewind_index != null) .retarget else .reverse,
            .layer = .view,
            .id = source,
            .state = state,
            .animation_id = id,
        });
        active.reversing = true;
        active.source_return = if (rewind_index) |index| .{ .index = index, .kind = .back, .state = state } else null;
        active.finished = false;
        self.animation_id = id;
        self.phase = .transitioning;
        self.current = source;
    }

    /// Under replacement, Back during a forward Back animation moves one entry deeper if possible.
    pub fn requestBack(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        if (self.phase != .idle and self.interrupt_policy == .busy) return error.Busy;
        var depth = self.stack.items.len;
        switch (self.phase) {
            .transitioning, .loading => {
                const active = self.transition orelse {
                    if (self.phase == .loading and self.pending_kind == .back) return;
                    return error.Busy;
                };
                if (active.committed) return error.Busy;
                if (active.source == null) return error.NothingToGoBack;
                const kind = if (active.source_return) |target| target.kind else active.kind;
                if (kind != .back or self.interrupt_policy == .cancel or
                    (active.reversing and active.source_return == null))
                    return self.returnToSource(gpa, ops, null);
                const target_index = if (active.source_return) |target| target.index else active.back_index;
                if (target_index == 0) return;
                depth = target_index + 1;
            },
            .idle => {},
            .stepping => if (self.pending_kind == .back) return else return error.Busy,
            else => return error.Busy,
        }
        if (depth < 2) return error.NothingToGoBack;
        const index = depth - 2;
        const prior = self.stack.items[index];
        const previous = self.pending_back_index;
        self.pending_back_index = index;
        errdefer self.pending_back_index = previous;
        try self.request(gpa, ops, .back, prior.view, prior.state, false);
    }

    /// Starts loading `view` ahead of time. No-op when loaded or already loading.
    pub fn preload(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32) std.mem.Allocator.Error!void {
        if (self.isLoaded(view) or self.inFlight(view) != null) return;
        try ops.ensureUnusedCapacity(gpa, 1);
        try self.in_flight.append(gpa, view);
        ops.appendAssumeCapacity(.{ .kind = .load, .layer = .view, .id = view });
    }

    fn inFlight(self: ViewNavigator, view: u32) ?usize {
        for (self.in_flight.items, 0..) |v, i| if (v == view) return i;
        return null;
    }

    fn loadOrProceed(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        if (!self.isLoaded(self.pending_view)) {
            try self.preload(gpa, ops, self.pending_view);
            self.phase = .loading;
            return;
        }
        try self.beginStep(gpa, ops);
    }

    fn beginStep(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) Error!void {
        const back = self.pending_kind == .back;
        try ops.append(gpa, .{
            .kind = if (back) .go_back else .setup,
            .layer = .view,
            .id = self.pending_view,
            .state = self.pending_state,
        });
        if (back) self.ttl.reserve(self.pending_view);
        self.phase = .stepping;
    }

    /// The host finished (or failed) loading `view`. A failed load abandons the pending request.
    pub fn loaded(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, view: u32, ok: bool) Error!void {
        if (ok and !self.isLoaded(view)) try self.ttl.add(gpa, view, self.ttl.time_type_fn(self.ttl.ctx, view));
        if (self.phase == .loading and self.pending_view == view) {
            if (ok) try self.beginStep(gpa, ops) else self.resumeTransition();
        }
        if (self.inFlight(view)) |i| _ = self.in_flight.swapRemove(i);
    }

    fn resumeTransition(self: *ViewNavigator) void {
        self.phase = if (self.transition == null) .idle else .transitioning;
        if (self.transition) |active| {
            if (active.finished) self.transitionDone();
        }
    }

    /// Reports setup / go_back / refresh. On success, the host starts or retargets the animation.
    pub fn stepDone(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops, ok: bool) Error!void {
        switch (self.phase) {
            .refreshing => self.phase = .idle,
            .stepping => {
                const view = self.pending_view;
                if (!ok) {
                    try ops.append(gpa, .{ .kind = .abort, .layer = .view, .id = view });
                    if (self.pending_kind == .back) self.ttl.free(view);
                    self.resumeTransition();
                    return;
                }
                try ops.ensureUnusedCapacity(gpa, 2);
                const target: StackEntry = .{ .view = view, .state = self.pending_state };
                if (self.transition == null and self.isSameView(view)) {
                    self.stack.shrinkRetainingCapacity(self.pending_back_index + 1);
                    self.ttl.free(view);
                    self.phase = .idle;
                    return;
                }
                const id = nextAnimationId(self.animation_id);
                if (self.transition) |*active| {
                    if (self.pending_kind == .back and active.source == view) {
                        // GoBack restored the earlier entry on the outgoing instance itself.
                        try self.returnToSource(gpa, ops, self.pending_back_index);
                        self.stack.items[self.stack.items.len - 1].state = target.state;
                        self.ttl.free(view);
                        return;
                    }
                    ops.appendAssumeCapacity(.{ .kind = .retarget, .layer = .view, .id = view, .state = target.state, .animation_id = id });
                    if (active.kind == .back) self.ttl.free(active.target.view);
                    active.target = target;
                    active.kind = self.pending_kind;
                    active.back_index = self.pending_back_index;
                    active.source_return = null;
                    active.reversing = false;
                    active.finished = false;
                } else {
                    if (self.current) |source| ops.appendAssumeCapacity(.{ .kind = .hide, .layer = .view, .id = source, .animation_id = id });
                    ops.appendAssumeCapacity(.{ .kind = .show, .layer = .view, .id = view, .state = target.state, .animation_id = id });
                    self.transition = .{
                        .source = self.current,
                        .target = target,
                        .kind = self.pending_kind,
                        .back_index = self.pending_back_index,
                        .committed = self.interrupt_policy == .busy,
                    };
                    if (self.transition.?.committed) self.commit(self.transition.?);
                }
                self.current = view;
                self.animation_id = id;
                self.phase = .transitioning;
            },
            else => return error.InvalidState,
        }
    }

    fn nextAnimationId(current: u64) u64 {
        const next = current +% 1;
        return if (next == 0) 1 else next;
    }

    /// The owner of the visible view lifecycle. This can change on animation completion or a failed replacement.
    pub fn settledView(self: ViewNavigator) ?u32 {
        return if (self.stack.items.len == 0) null else self.stack.items[self.stack.items.len - 1].view;
    }

    /// For hosts that report an animation completion synchronously.
    pub fn transitionDone(self: *ViewNavigator) void {
        self.transitionDoneFor(self.animation_id);
    }

    pub fn transitionDoneFor(self: *ViewNavigator, id: u64) void {
        if (self.animation_id != id) return;
        const active = self.transition orelse return;
        if (self.phase != .transitioning) {
            self.transition.?.finished = true;
            return;
        }
        if (active.reversing and active.kind == .back) self.ttl.free(active.target.view);
        if (active.source_return) |target| {
            self.stack.shrinkRetainingCapacity(target.index + 1);
            self.stack.items[target.index].state = target.state;
        }
        if (!active.reversing and !active.committed) self.commit(active);
        self.transition = null;
        self.phase = .idle;
    }

    fn commit(self: *ViewNavigator, active: Transition) void {
        switch (active.kind) {
            .switch_to => if (findStateIndex(self.stack.items, active.target.view)) |found| {
                self.stack.shrinkRetainingCapacity(found + 1);
                self.stack.items[found] = active.target;
            } else self.stack.appendAssumeCapacity(active.target),
            .push => self.stack.appendAssumeCapacity(active.target),
            .back => {
                self.stack.shrinkRetainingCapacity(active.back_index + 1);
                self.stack.items[self.stack.items.len - 1] = active.target;
                self.ttl.stopReserve(active.source.?);
            },
        }
    }

    /// Updates the current view or the topmost other history entry, as in NavigationHistory.
    pub fn setState(self: *ViewNavigator, view: u32, state: u64) bool {
        const cur = self.current orelse return false;
        if (self.transition) |*active| {
            if (!active.reversing and !active.committed and cur == view) {
                active.target.state = state;
                return true;
            }
            if (!active.committed and active.source == view) {
                self.stack.items[self.stack.items.len - 1].state = state;
                if (active.source_return) |*target| target.state = state;
                return true;
            }
        }
        if (cur != view) return setNonCurrentState(self.stack.items, view, state);
        if (self.stack.items.len == 0) return false;
        self.stack.items[self.stack.items.len - 1].state = state;
        return true;
    }

    pub fn reserve(self: *ViewNavigator, view: u32) void {
        self.ttl.reserve(view);
    }

    /// One TTL tick (the host calls it once per second of unscaled time). Never ages the current view.
    pub fn tick(self: *ViewNavigator, gpa: std.mem.Allocator, ops: *Ops) std.mem.Allocator.Error!void {
        const cur = self.current orelse return;
        var storage: [4]u32 = undefined;
        var pinned: std.ArrayList(u32) = .initBuffer(&storage);
        pinned.appendAssumeCapacity(cur);
        if (self.transition) |active| {
            if (active.source) |source| pinned.appendAssumeCapacity(source);
            pinned.appendAssumeCapacity(active.target.view);
        }
        if (self.phase == .stepping) pinned.appendAssumeCapacity(self.pending_view);
        try self.ttl.updatePinned(pinned.items, ReleaseOps{ .allocator = gpa, .ops = ops, .layer = .view }, ReleaseOps.append);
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
        try self.ttl.updatePinned(&.{}, ReleaseOps{ .allocator = gpa, .ops = ops, .layer = .popup }, ReleaseOps.append);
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
test "view animation can be retargeted or reversed across ticks without allocating" {
    const gpa = t.allocator;
    const warm = std.mem.Allocator.failing;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    nav.setInterruptPolicy(.replace);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);
    try nav.stack.ensureTotalCapacity(gpa, 8);
    try ops.ensureTotalCapacity(gpa, 8);
    for (1..5) |id| try nav.loaded(gpa, &ops, @intCast(id), true);

    try nav.requestSwitch(warm, &ops, 1, 10, false);
    try nav.stepDone(warm, &ops, true);
    nav.transitionDone();
    ops.clearRetainingCapacity();

    try nav.requestSwitch(warm, &ops, 2, 20, false);
    try nav.stepDone(warm, &ops, true);
    try expectOps(ops, &.{ .{ .setup, 2 }, .{ .hide, 1 }, .{ .show, 2 } });
    ops.clearRetainingCapacity();
    try nav.tick(warm, &ops);
    try nav.requestSwitch(warm, &ops, 3, 30, false);
    try nav.stepDone(warm, &ops, true);
    for (0..10) |_| try nav.requestSwitch(warm, &ops, 3, 30, false);
    try expectOps(ops, &.{ .{ .setup, 3 }, .{ .retarget, 3 } });
    nav.transitionDone();
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 10 }, .{ .view = 3, .state = 30 } }, nav.stack.items);
    ops.clearRetainingCapacity();

    try nav.requestPush(warm, &ops, 2, 20);
    try nav.stepDone(warm, &ops, true);
    try nav.tick(warm, &ops);
    for (0..10) |_| try nav.requestBack(warm, &ops);
    try expectOps(ops, &.{ .{ .setup, 2 }, .{ .hide, 3 }, .{ .show, 2 }, .{ .reverse, 3 } });
    nav.transitionDone();
    try t.expectEqual(@as(?u32, 3), nav.current);
    try t.expectEqual(@as(usize, 2), nav.stack.items.len);
    ops.clearRetainingCapacity();

    try nav.requestBack(warm, &ops);
    try nav.stepDone(warm, &ops, true);
    try nav.tick(warm, &ops);
    try nav.requestPush(warm, &ops, 4, 40);
    try nav.stepDone(warm, &ops, true);
    try expectOps(ops, &.{ .{ .go_back, 1 }, .{ .hide, 3 }, .{ .show, 1 }, .{ .setup, 4 }, .{ .retarget, 4 } });
    nav.transitionDone();
    try t.expectEqualSlices(StackEntry, &.{ .{ .view = 1, .state = 10 }, .{ .view = 3, .state = 30 }, .{ .view = 4, .state = 40 } }, nav.stack.items);
    try t.expectEqual(@as(?u32, 4), nav.current);
    ops.clearRetainingCapacity();

    nav.interrupt_policy = .cancel;
    try nav.requestBack(warm, &ops);
    try nav.stepDone(warm, &ops, true);
    for (0..10) |_| try nav.requestPush(warm, &ops, 2, 20);
    try expectOps(ops, &.{ .{ .go_back, 3 }, .{ .hide, 4 }, .{ .show, 3 }, .{ .reverse, 4 } });
    nav.transitionDone();
    try t.expectEqual(@as(?u32, 4), nav.current);
    try t.expectEqual(@as(usize, 3), nav.stack.items.len);
    try t.expect(!nav.isBusy());
}

test "settled lifecycle ignores discarded views, reversals and stale completions" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    nav.setInterruptPolicy(.replace);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);
    for (1..5) |id| try nav.loaded(gpa, &ops, @intCast(id), true);

    const Lifecycle = struct {
        current: ?u32 = null,
        entered: [5]u8 = @splat(0),
        exited: [5]u8 = @splat(0),

        fn sync(lifecycle: *@This(), navigator: ViewNavigator) void {
            const next = navigator.settledView();
            if (next == lifecycle.current) return;
            if (lifecycle.current) |old| lifecycle.exited[old] += 1;
            if (next) |id| lifecycle.entered[id] += 1;
            lifecycle.current = next;
        }
    };
    var lifecycle: Lifecycle = .{};

    try nav.requestSwitch(gpa, &ops, 1, 0, false);
    try nav.stepDone(gpa, &ops, true);
    nav.transitionDoneFor(ops.items[ops.items.len - 1].animation_id);
    lifecycle.sync(nav);
    ops.clearRetainingCapacity();

    try nav.requestPush(gpa, &ops, 2, 0);
    try nav.stepDone(gpa, &ops, true);
    const original = ops.items[ops.items.len - 1].animation_id;
    try t.expectEqual(original, ops.items[ops.items.len - 2].animation_id);
    try nav.requestSwitch(gpa, &ops, 9, 0, false);
    try nav.requestSwitch(gpa, &ops, 3, 0, false);
    try nav.loaded(gpa, &ops, 9, true); // Late completion becomes a preload.
    try nav.stepDone(gpa, &ops, true);
    const replacement = ops.items[ops.items.len - 1].animation_id;
    try t.expect(original != replacement);
    nav.transitionDoneFor(original);
    lifecycle.sync(nav);
    try t.expectEqual(@as(?u32, 1), lifecycle.current);
    try nav.requestBack(gpa, &ops);
    const reversal = ops.items[ops.items.len - 1].animation_id;
    nav.transitionDoneFor(replacement);
    nav.transitionDoneFor(reversal);
    lifecycle.sync(nav);
    try t.expectEqual(@as(?u32, 1), lifecycle.current);

    try nav.requestPush(gpa, &ops, 3, 0);
    try nav.stepDone(gpa, &ops, true);
    const remaining = ops.items[ops.items.len - 1].animation_id;
    try nav.requestPush(gpa, &ops, 4, 0);
    try t.expectError(error.Busy, nav.requestBack(gpa, &ops));
    nav.transitionDoneFor(remaining);
    lifecycle.sync(nav);
    try t.expectEqual(@as(?u32, 1), lifecycle.current);
    try nav.stepDone(gpa, &ops, false);
    lifecycle.sync(nav);
    nav.transitionDoneFor(remaining);
    lifecycle.sync(nav);

    try t.expectEqual(@as(?u32, 3), lifecycle.current);
    try t.expectEqual([5]u8{ 0, 1, 0, 1, 0 }, lifecycle.entered);
    try t.expectEqual([5]u8{ 0, 1, 0, 0, 0 }, lifecycle.exited);
}

test "back during back rewinds deeper, coalesces at the bottom, or reverses under cancel" {
    const gpa = t.allocator;
    for ([_]ViewNavigator.InterruptPolicy{ .busy, .replace, .cancel }) |policy| {
        var nav = ViewNavigator.init(defaultTimeType, null);
        defer nav.deinit(gpa);
        nav.setInterruptPolicy(policy);
        var ops: Ops = .empty;
        defer ops.deinit(gpa);
        for (1..4) |id| {
            try nav.loaded(gpa, &ops, @intCast(id), true);
            try nav.requestPush(gpa, &ops, @intCast(id), id * 10);
            try nav.stepDone(gpa, &ops, true);
            nav.transitionDone();
        }
        ops.clearRetainingCapacity();

        try nav.requestBack(gpa, &ops);
        try nav.stepDone(gpa, &ops, true);
        switch (policy) {
            .busy => {
                try t.expectError(error.Busy, nav.requestBack(gpa, &ops));
                try t.expectEqual(@as(?u32, 2), nav.settledView());
            },
            .replace => {
                // Force the deeper destination to load, and coalesce duplicate requests while it loads.
                nav.ttl.stopReserve(1);
                for (0..60) |_| try nav.tick(gpa, &ops);
                try t.expect(!nav.isLoaded(1));
                ops.clearRetainingCapacity();
                try nav.requestBack(gpa, &ops);
                try nav.requestBack(gpa, &ops);
                try expectOps(ops, &.{.{ .load, 1 }});
                try nav.loaded(gpa, &ops, 1, true);
                try nav.stepDone(gpa, &ops, true);
                try nav.requestBack(gpa, &ops);
                try expectOps(ops, &.{ .{ .load, 1 }, .{ .go_back, 1 }, .{ .retarget, 1 } });
            },
            .cancel => {
                try nav.requestBack(gpa, &ops);
                try nav.requestBack(gpa, &ops);
                try expectOps(ops, &.{ .{ .go_back, 2 }, .{ .hide, 3 }, .{ .show, 2 }, .{ .reverse, 3 } });
            },
        }
        nav.transitionDone();
        const want: u32 = switch (policy) {
            .replace => 1,
            .busy => 2,
            .cancel => 3,
        };
        try t.expectEqual(want, nav.stack.items.len);
        try t.expectEqual(@as(?u32, want), nav.current);
    }
}

test "back can rewind to an earlier entry of the outgoing instance" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    nav.setInterruptPolicy(.replace);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);
    try nav.loaded(gpa, &ops, 1, true);
    try nav.loaded(gpa, &ops, 2, true);
    try nav.loaded(gpa, &ops, 3, true);
    for ([_]StackEntry{ .{ .view = 3, .state = 5 }, .{ .view = 1, .state = 10 }, .{ .view = 2, .state = 20 }, .{ .view = 1, .state = 30 } }) |entry| {
        try nav.requestPush(gpa, &ops, entry.view, entry.state);
        try nav.stepDone(gpa, &ops, true);
        nav.transitionDone();
    }
    try nav.requestBack(gpa, &ops);
    try nav.stepDone(gpa, &ops, true);
    ops.clearRetainingCapacity();
    try nav.requestBack(gpa, &ops);
    try t.expectEqual(@as(u64, 10), ops.items[0].state);
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{ .{ .go_back, 1 }, .{ .retarget, 1 } });
    try t.expect(nav.setState(1, 11));
    try t.expectEqual(@as(u64, 11), nav.transition.?.source_return.?.state);
    try nav.requestBack(gpa, &ops);
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{ .{ .go_back, 1 }, .{ .retarget, 1 }, .{ .go_back, 3 }, .{ .retarget, 3 } });
    nav.transitionDone();
    try t.expectEqualSlices(StackEntry, &.{.{ .view = 3, .state = 5 }}, nav.stack.items);
}

test "retarget after reversal and apply the latest history kind and opt-in state" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    nav.setInterruptPolicy(.replace);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);
    for (1..3) |id| {
        try nav.loaded(gpa, &ops, @intCast(id), true);
        try nav.requestPush(gpa, &ops, @intCast(id), id * 10);
        try nav.stepDone(gpa, &ops, true);
        nav.transitionDone();
    }

    try nav.loaded(gpa, &ops, 3, true);
    try nav.requestPush(gpa, &ops, 3, 30);
    try nav.stepDone(gpa, &ops, true);
    ops.clearRetainingCapacity();
    try nav.requestBack(gpa, &ops);
    const reversal = nav.animation_id;
    try nav.requestSwitch(gpa, &ops, 1, 11, false);
    try nav.stepDone(gpa, &ops, true);
    try expectOps(ops, &.{ .{ .reverse, 2 }, .{ .setup, 1 }, .{ .retarget, 1 } });
    try t.expect(!nav.transition.?.reversing);
    nav.transitionDoneFor(reversal);

    try nav.requestPush(gpa, &ops, 1, 12);
    try nav.requestPush(gpa, &ops, 1, 16);
    try t.expectEqual(@as(u64, 16), nav.transition.?.target.state);
    try nav.requestSwitch(gpa, &ops, 1, 13, false);
    try nav.requestSwitch(gpa, &ops, 1, 14, false);
    try t.expectEqual(@as(u64, 13), nav.transition.?.target.state);
    try nav.requestSwitch(gpa, &ops, 1, 15, true);
    nav.transitionDone();
    try t.expectEqualSlices(StackEntry, &.{.{ .view = 1, .state = 15 }}, nav.stack.items);
}

test "push supersedes an in-flight rewind to the outgoing instance without duplicating it" {
    const gpa = t.allocator;
    var nav = ViewNavigator.init(defaultTimeType, null);
    defer nav.deinit(gpa);
    nav.setInterruptPolicy(.replace);
    var ops: Ops = .empty;
    defer ops.deinit(gpa);
    for ([_]u32{ 1, 2, 1 }) |view| {
        try nav.loaded(gpa, &ops, view, true);
        try nav.requestPush(gpa, &ops, view, 0);
        try nav.stepDone(gpa, &ops, true);
        nav.transitionDone();
    }
    for (0..2) |_| {
        try nav.requestBack(gpa, &ops);
        try nav.stepDone(gpa, &ops, true);
    }
    ops.clearRetainingCapacity();
    try nav.requestSwitch(gpa, &ops, 1, 10, true);
    try nav.requestPush(gpa, &ops, 1, 20);
    try t.expectEqual(@as(usize, 0), ops.items.len);
    nav.transitionDone();
    try t.expectEqual(@as(usize, 3), nav.stack.items.len);
    try t.expectEqual(StackEntry{ .view = 1, .state = 20 }, nav.stack.items[2]);
}
