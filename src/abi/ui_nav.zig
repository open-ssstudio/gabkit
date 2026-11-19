//! UI policy exports, part 2: view and popup navigation and the resource cache policies.
//!
//! These objects decide and the host performs. A navigator call changes the policy state and queues `gk_nav_op`s
//! (load, setup, show, hide, release, ...); the host drains them with `*_ops`, does the work in its UI toolkit, and
//! reports each step back (`loaded`, `step_done`, ...). Ops are queued in the order the host must perform them. The
//! queue lives in the handle until drained, so a host may ignore ops it does not care about only by draining them.
//!
//! The `time_type` callback tells the TTL policy how long an unreferenced view or resource lives: it returns a
//! `gk_time_type` for the key (0 immediate, 1 short, 2 medium, 3 long). Null means "short" for every key. The
//! callback is invoked synchronously from inside GabKit calls on the calling thread, and it must not call back into
//! GabKit for the handle that invoked it: every call on a handle that is inside a call (destroy included) returns
//! `pending` and does nothing, and `gk_runtime_destroy` is ignored while any call is open.
//!
//! Handle conventions are those of ui.zig: `u64` handles resolved through the runtime (`rt` first), `*_create`
//! writes the handle to `out_handle`, `*_destroy` and every call return `stale_handle` for a dead handle. The time
//! callback and its `user` pointer must stay valid until the handle is destroyed (or the runtime is).

const std = @import("std");
const ui = @import("gk_ui_policy");
const core = @import("core.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;
const nav = ui.navigation;
const resource = ui.resource;

pub const gk_time_type = resource.TimeType;
pub const gk_nav_op_kind = nav.OpKind;
pub const gk_nav_layer = nav.Layer;
pub const gk_view_interrupt_policy = enum(u8) { replace = 0, cancel = 1, busy = 2, _ };

/// One thing the host must do. `kind`: 0 load `id` then report `loaded`; 1 run Setup(`state`) on `id` then report
/// `step_done` (views) / `setup_done` (popups); 2 run GoBack(`state`) on `id` then `step_done`; 3 refresh `id` with
/// `state` in place then `step_done`; 4 play the hide animation of `id` and deactivate it; 5 activate `id` and play
/// its show animation; 6 undo a step that failed or was cancelled (keep `id` hidden, restore interactivity); 7 TTL
/// eviction: destroy `id` and release its resource reference; 8 retarget the incoming animation to `id` at
/// its current progress and drive the outgoing view toward hidden. If `id` is the original outgoing view, drive
/// it toward shown and the original incoming view toward hidden. 9 reverse the animation toward outgoing view
/// `id`. Retarget and reverse supersede the previous completion. Enable a non-busy policy only if the host
/// handles both ops. `state` is the host's opaque token, 0 for none.
pub const gk_nav_op = extern struct {
    kind: gk_nav_op_kind,
    layer: gk_nav_layer,
    reserved: [2]u8,
    id: u32,
    state: u64,
};

// ---- re-entrancy ----------------------------------------------------------------------------------------------------
//
// The policy objects call the host's `time_type` callback while they hold pointers into their own storage (the TTL
// table iterates its entries, a navigator mid-transition touches its TTL table). A host that calls back into GabKit
// from the callback could free or reallocate that storage. So every call on a view, popup or TTL handle marks the
// handle busy for its duration; any call on a busy handle, destroy included, returns `pending` and touches nothing.
// The runtime counts the open calls, and `gk_runtime_destroy` ignores a call made while any is open.

const Enter = error{ Stale, Reentered };

/// Resolves `h` and marks it busy; pair with `defer leave(rt, b)`.
fn enter(comptime B: type, rt: ?*gk_runtime, kind: core.HandleKind, h: u64) Enter!*B {
    const b = core.handleGet(B, rt, kind, h) orelse return error.Stale;
    if (b.in_call) return error.Reentered;
    b.in_call = true;
    core.runtimeOf(rt).?.in_callback += 1;
    return b;
}

fn leave(rt: ?*gk_runtime, b: anytype) void {
    b.in_call = false;
    core.runtimeOf(rt).?.in_callback -= 1;
}

fn enterFail(rt: ?*gk_runtime, e: Enter) gk_status {
    return switch (e) {
        error.Stale => .stale_handle,
        error.Reentered => core.fail(rt, .pending, "handle is inside a call: a host callback must not call back into GabKit for its own handle", .{}),
    };
}

/// Destroys a handle unless a call on it is running.
fn destroyBox(comptime B: type, rt: ?*gk_runtime, kind: core.HandleKind, h: u64) gk_status {
    const b = core.handleGet(B, rt, kind, h) orelse return .stale_handle;
    if (b.in_call) return enterFail(rt, error.Reentered);
    return core.handleDestroy(rt, kind, h);
}

fn opOut(o: nav.Op) gk_nav_op {
    return .{ .kind = o.kind, .layer = o.layer, .reserved = .{ 0, 0 }, .id = o.id, .state = o.state };
}

/// Callback type used by the navigators and the TTL table.
const TimeFn = *const fn (user: ?*anyopaque, key: u32) callconv(.c) u8;

const TimeCb = struct {
    f: ?TimeFn,
    user: ?*anyopaque,

    fn call(ctx: ?*anyopaque, key: u32) resource.TimeType {
        const cb: *TimeCb = @ptrCast(@alignCast(ctx.?));
        const f = cb.f orelse return .short;
        return @fromBackingInt(@intCast(f(cb.user, key)));
    }
};

fn drain(ops: *nav.Ops, out: ?[*]gk_nav_op, ids: ?[*]u64, max: usize) usize {
    const n = if (out == null) 0 else @min(ops.items.len, max);
    for (ops.items[0..n], 0..) |o, i| {
        out.?[i] = opOut(o);
        if (ids) |animation_ids| animation_ids[i] = o.animation_id;
    }
    const rest = ops.items.len - n;
    std.mem.copyForwards(nav.Op, ops.items[0..rest], ops.items[n..]);
    ops.shrinkRetainingCapacity(rest);
    return n;
}

fn navStatus(rt: ?*gk_runtime, e: nav.Error) gk_status {
    return switch (e) {
        error.Busy => core.fail(rt, .pending, "a transition is already in progress", .{}),
        error.InvalidState => core.fail(rt, .invalid_argument, "call does not fit the navigator state", .{}),
        error.NothingToGoBack => core.fail(rt, .not_found, "no previous view to go back to", .{}),
        error.OutOfMemory => core.fail(rt, .out_of_memory, "out of memory", .{}),
    };
}

fn oom(rt: ?*gk_runtime) gk_status {
    return core.fail(rt, .out_of_memory, "out of memory", .{});
}

// ---- views ----------------------------------------------------------------------------------------------------------

/// View navigation: one transition at a time, a back stack of (view, state), TTL for loaded views.
const ViewBox = struct {
    allocator: std.mem.Allocator,
    /// Set while a call on this handle runs; see `enter`.
    in_call: bool = false,
    cb: TimeCb,
    nav: nav.ViewNavigator,
    ops: nav.Ops = .empty,
};

fn viewOf(rt: ?*gk_runtime, h: u64) Enter!*ViewBox {
    return enter(ViewBox, rt, .view_nav, h);
}

fn destroyViewBox(a: std.mem.Allocator, p: *anyopaque) void {
    const box: *ViewBox = @ptrCast(@alignCast(p));
    box.nav.deinit(a);
    box.ops.deinit(a);
    a.destroy(box);
}

/// `out_handle` is 0 on failure.
pub export fn gk_view_nav_create(rt: ?*gk_runtime, time_type: ?TimeFn, user: ?*anyopaque, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(ViewBox) catch return core.oom(rt);
    box.* = .{ .allocator = r.allocator, .cb = .{ .f = time_type, .user = user }, .nav = undefined };
    box.nav = nav.ViewNavigator.init(TimeCb.call, &box.cb);
    return core.handlePublish(r, rt, .view_nav, box, destroyViewBox, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_view_nav_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return destroyBox(ViewBox, rt, .view_nav, h);
}

/// Moves up to `max` queued ops into `out` (oldest first) and returns how many; call again while it returns `max`.
pub export fn gk_view_nav_ops(rt: ?*gk_runtime, h: u64, out: ?[*]gk_nav_op, max: usize, out_count: ?*usize) gk_status {
    const out_count_p = out_count orelse return core.nullArg(rt, "out_count");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_count_p.* = drain(&b.ops, out, null, max);
    return .ok;
}

/// Like gk_view_nav_ops, with a parallel array of animation IDs for transition_done_for.
pub export fn gk_view_nav_ops_with_ids(rt: ?*gk_runtime, h: u64, out: ?[*]gk_nav_op, animation_ids: ?[*]u64, max: usize, out_count: ?*usize) gk_status {
    const out_count_p = out_count orelse return core.nullArg(rt, "out_count");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_count_p.* = drain(&b.ops, out, animation_ids, max);
    return .ok;
}

/// Asks for `view` to become current with `state`. `pending` while load, setup, or refresh is outstanding. Switching to the
/// current view only refreshes it when `can_transition_to_self` is non-zero.
pub export fn gk_view_nav_request_switch(rt: ?*gk_runtime, h: u64, view: u32, state: u64, can_transition_to_self: u8) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.requestSwitch(b.allocator, &b.ops, view, state, can_transition_to_self != 0) catch |e| return navStatus(rt, e);
    return .ok;
}

/// Pushes a view onto history, including an earlier view. Pushing the current view is a no-op while idle.
pub export fn gk_view_nav_request_push(rt: ?*gk_runtime, h: u64, view: u32, state: u64) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.requestPush(b.allocator, &b.ops, view, state) catch |e| return navStatus(rt, e);
    return .ok;
}

/// Selects replacement (0), cancellation (1), or busy (2, default) for animation interrupts.
pub export fn gk_view_nav_set_interrupt_policy(rt: ?*gk_runtime, h: u64, policy: gk_view_interrupt_policy) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.setInterruptPolicy(switch (policy) {
        .replace => .replace,
        .cancel => .cancel,
        .busy => .busy,
        _ => return core.fail(rt, .invalid_argument, "invalid view interrupt policy", .{}),
    });
    return .ok;
}

/// Returns to the previous view on the stack, with policy-dependent interruption behavior.
pub export fn gk_view_nav_request_back(rt: ?*gk_runtime, h: u64) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.requestBack(b.allocator, &b.ops) catch |e| return navStatus(rt, e);
    return .ok;
}

/// Queues a load of `view` ahead of time; no-op when loaded or loading.
pub export fn gk_view_nav_preload(rt: ?*gk_runtime, h: u64, view: u32) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.preload(b.allocator, &b.ops, view) catch return oom(rt);
    return .ok;
}

/// The host finished (`ok` non-zero) or failed loading `view`.
pub export fn gk_view_nav_loaded(rt: ?*gk_runtime, h: u64, view: u32, ok: u8) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.loaded(b.allocator, &b.ops, view, ok != 0) catch |e| return navStatus(rt, e);
    return .ok;
}

/// Reports setup / go_back / refresh. Success starts or retargets the animation. Failure abandons the request.
pub export fn gk_view_nav_step_done(rt: ?*gk_runtime, h: u64, ok: u8) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.stepDone(b.allocator, &b.ops, ok != 0) catch |e| return navStatus(rt, e);
    return .ok;
}

/// The host finished the current animation. Report only the completion that survived retarget/reverse.
pub export fn gk_view_nav_transition_done(rt: ?*gk_runtime, h: u64) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.transitionDone();
    return .ok;
}

pub export fn gk_view_nav_transition_done_for(rt: ?*gk_runtime, h: u64, animation_id: u64) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.transitionDoneFor(animation_id);
    return .ok;
}

pub export fn gk_view_nav_settled_view(rt: ?*gk_runtime, h: u64, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = b.nav.settledView() orelse return .not_found;
    return .ok;
}

/// Updates the stored state of `view`; `out_updated` is zero when nothing was updated.
pub export fn gk_view_nav_set_state(rt: ?*gk_runtime, h: u64, view: u32, state: u64, out_updated: ?*u8) gk_status {
    const out_updated_p = out_updated orelse return core.nullArg(rt, "out_updated");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_updated_p.* = @intFromBool(b.nav.setState(view, state));
    return .ok;
}

pub export fn gk_view_nav_reserve(rt: ?*gk_runtime, h: u64, view: u32) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.reserve(view);
    return .ok;
}

/// One TTL tick; call once per second of unscaled time. Never ages the current view; evictions queue `release` ops.
pub export fn gk_view_nav_tick(rt: ?*gk_runtime, h: u64) gk_status {
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.tick(b.allocator, &b.ops) catch return oom(rt);
    return .ok;
}

pub export fn gk_view_nav_is_busy(rt: ?*gk_runtime, h: u64, out: ?*u8) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = @intFromBool(b.nav.isBusy());
    return .ok;
}

pub export fn gk_view_nav_is_loaded(rt: ?*gk_runtime, h: u64, view: u32, out: ?*u8) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = @intFromBool(b.nav.isLoaded(view));
    return .ok;
}

/// `ok` and the current view in `out`, or `not_found` before the first switch completes.
pub export fn gk_view_nav_current(rt: ?*gk_runtime, h: u64, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = viewOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = b.nav.current orelse return .not_found;
    return .ok;
}

// ---- popups ---------------------------------------------------------------------------------------------------------

/// Popup stack with TTL for loaded popups.
const PopupBox = struct {
    allocator: std.mem.Allocator,
    /// Set while a call on this handle runs; see `enter`.
    in_call: bool = false,
    cb: TimeCb,
    nav: nav.PopupNavigator,
    ops: nav.Ops = .empty,
};

fn popupOf(rt: ?*gk_runtime, h: u64) Enter!*PopupBox {
    return enter(PopupBox, rt, .popup_nav, h);
}

fn destroyPopupBox(a: std.mem.Allocator, p: *anyopaque) void {
    const box: *PopupBox = @ptrCast(@alignCast(p));
    box.nav.deinit(a);
    box.ops.deinit(a);
    a.destroy(box);
}

/// `out_handle` is 0 on failure.
pub export fn gk_popup_nav_create(rt: ?*gk_runtime, time_type: ?TimeFn, user: ?*anyopaque, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(PopupBox) catch return core.oom(rt);
    box.* = .{ .allocator = r.allocator, .cb = .{ .f = time_type, .user = user }, .nav = undefined };
    box.nav = nav.PopupNavigator.init(TimeCb.call, &box.cb);
    return core.handlePublish(r, rt, .popup_nav, box, destroyPopupBox, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_popup_nav_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return destroyBox(PopupBox, rt, .popup_nav, h);
}

/// Moves up to `max` queued ops into `out` (oldest first) and returns how many.
pub export fn gk_popup_nav_ops(rt: ?*gk_runtime, h: u64, out: ?[*]gk_nav_op, max: usize, out_count: ?*usize) gk_status {
    const out_count_p = out_count orelse return core.nullArg(rt, "out_count");
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_count_p.* = drain(&b.ops, out, null, max);
    return .ok;
}

/// Opens popup `id` with `state`, loading it first when needed.
pub export fn gk_popup_nav_show(rt: ?*gk_runtime, h: u64, id: u32, state: u64) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.show(b.allocator, &b.ops, id, state) catch return oom(rt);
    return .ok;
}

/// A failed load drops every show that waited on `id`.
pub export fn gk_popup_nav_loaded(rt: ?*gk_runtime, h: u64, id: u32, ok: u8) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.loaded(b.allocator, &b.ops, id, ok != 0) catch return oom(rt);
    return .ok;
}

/// Setup finished; a popup hidden while setting up stays hidden, failure undoes the open.
pub export fn gk_popup_nav_setup_done(rt: ?*gk_runtime, h: u64, id: u32, ok: u8) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.setupDone(b.allocator, &b.ops, id, ok != 0) catch return oom(rt);
    return .ok;
}

/// Takes `id` off the stack and starts its TTL clock; the queued op tells the host to play the hide animation.
pub export fn gk_popup_nav_hide(rt: ?*gk_runtime, h: u64, id: u32) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.hide(b.allocator, &b.ops, id) catch return oom(rt);
    return .ok;
}

pub export fn gk_popup_nav_hide_top(rt: ?*gk_runtime, h: u64) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.hideTop(b.allocator, &b.ops) catch return oom(rt);
    return .ok;
}

/// Hides every open popup (bottom to top) and releases all reserves.
pub export fn gk_popup_nav_hide_all(rt: ?*gk_runtime, h: u64) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.hideAll(b.allocator, &b.ops) catch return oom(rt);
    return .ok;
}

pub export fn gk_popup_nav_reserve(rt: ?*gk_runtime, h: u64, id: u32) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.reserve(id);
    return .ok;
}

pub export fn gk_popup_nav_stop_reserve(rt: ?*gk_runtime, h: u64, id: u32) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.stopReserve(id);
    return .ok;
}

/// One TTL tick; call once per second of unscaled time. Evictions queue `release` ops.
pub export fn gk_popup_nav_tick(rt: ?*gk_runtime, h: u64) gk_status {
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.nav.tick(b.allocator, &b.ops) catch return oom(rt);
    return .ok;
}

/// `ok` and the topmost open popup in `out`, or `not_found` when none is open.
pub export fn gk_popup_nav_top(rt: ?*gk_runtime, h: u64, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = b.nav.top() orelse return .not_found;
    return .ok;
}

pub export fn gk_popup_nav_is_open(rt: ?*gk_runtime, h: u64, id: u32, out: ?*u8) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = @intFromBool(b.nav.isOpen(id));
    return .ok;
}

pub export fn gk_popup_nav_is_loaded(rt: ?*gk_runtime, h: u64, id: u32, out: ?*u8) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = popupOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = @intFromBool(b.nav.isLoaded(id));
    return .ok;
}

// ---- TTL table ------------------------------------------------------------------------------------------------------

/// Ticks (calls of `gk_ttl_update`) an unreferenced resource of the given type stays alive; unknown types use short.
pub export fn gk_time_type_ttl(time_type: u8) f32 {
    return @as(resource.TimeType, @fromBackingInt(@intCast(time_type))).ttl();
}

/// Reserve-counted TTL table over `u32` keys. Each `gk_ttl_update` is one tick: entries that are neither reserved
/// nor the key currently shown lose one tick and are evicted at zero.
const TtlBox = struct {
    allocator: std.mem.Allocator,
    /// Set while a call on this handle runs; see `enter`.
    in_call: bool = false,
    cb: TimeCb,
    table: resource.TtlTable(u32),
    released: std.ArrayList(u32) = .empty,
};

fn ttlOf(rt: ?*gk_runtime, h: u64) Enter!*TtlBox {
    return enter(TtlBox, rt, .ttl_table, h);
}

fn destroyTtlBox(a: std.mem.Allocator, p: *anyopaque) void {
    const box: *TtlBox = @ptrCast(@alignCast(p));
    box.table.deinit(a);
    box.released.deinit(a);
    a.destroy(box);
}

/// `out_handle` is 0 on failure.
pub export fn gk_ttl_create(rt: ?*gk_runtime, time_type: ?TimeFn, user: ?*anyopaque, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(TtlBox) catch return core.oom(rt);
    box.* = .{ .allocator = r.allocator, .cb = .{ .f = time_type, .user = user }, .table = undefined };
    box.table = resource.TtlTable(u32).init(TimeCb.call, &box.cb);
    return core.handlePublish(r, rt, .ttl_table, box, destroyTtlBox, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_ttl_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return destroyBox(TtlBox, rt, .ttl_table, h);
}

/// Starts tracking `key` with the given `gk_time_type`, or refreshes its time.
pub export fn gk_ttl_add(rt: ?*gk_runtime, h: u64, key: u32, time_type: u8) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.add(b.allocator, key, @fromBackingInt(@intCast(time_type))) catch return oom(rt);
    return .ok;
}

pub export fn gk_ttl_reserve(rt: ?*gk_runtime, h: u64, key: u32) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.reserve(key);
    return .ok;
}

/// Drops all reserves and restarts the clock with the type the callback reports for `key`.
pub export fn gk_ttl_stop_reserve(rt: ?*gk_runtime, h: u64, key: u32) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.stopReserve(key);
    return .ok;
}

pub export fn gk_ttl_free(rt: ?*gk_runtime, h: u64, key: u32) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.free(key);
    return .ok;
}

pub export fn gk_ttl_free_all(rt: ?*gk_runtime, h: u64) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.freeAll();
    return .ok;
}

pub export fn gk_ttl_clear(rt: ?*gk_runtime, h: u64) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.clear();
    return .ok;
}

/// Number of tracked keys.
pub export fn gk_ttl_count(rt: ?*gk_runtime, h: u64, out: ?*usize) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    out_p.* = b.table.count();
    return .ok;
}

/// One tick. `has_shower` non-zero protects `shower` (the key currently shown) from ageing. Evicted keys are held
/// by the table until `gk_ttl_take_released`.
pub export fn gk_ttl_update(rt: ?*gk_runtime, h: u64, shower: u32, has_shower: u8) gk_status {
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    b.table.update(b.allocator, if (has_shower != 0) shower else null, &b.released) catch return oom(rt);
    return .ok;
}

/// Moves up to `max` evicted keys into `out` (eviction order; a null `out` counts as `max` 0) and stores how many
/// in `out_count`; call again while it equals `max`.
pub export fn gk_ttl_take_released(rt: ?*gk_runtime, h: u64, out: ?[*]u32, max: usize, out_count: ?*usize) gk_status {
    const out_count_p = out_count orelse return core.nullArg(rt, "out_count");
    const b = ttlOf(rt, h) catch |e| return enterFail(rt, e);
    defer leave(rt, b);
    const n = if (out == null) 0 else @min(b.released.items.len, max);
    if (n != 0) @memcpy(out.?[0..n], b.released.items[0..n]);
    const rest = b.released.items.len - n;
    std.mem.copyForwards(u32, b.released.items[0..rest], b.released.items[n..]);
    b.released.shrinkRetainingCapacity(rest);
    out_count_p.* = n;
    return .ok;
}

// ---- asset cache ----------------------------------------------------------------------------------------------------

/// Keyed reference counts plus label -> key sets. Keys and labels are copied. They must not contain a newline.
const CacheBox = struct {
    allocator: std.mem.Allocator,
    cache: resource.AssetCache,
    /// Newline-joined keys freed by the last `gk_asset_cache_release_label`.
    released: std.ArrayList(u8) = .empty,
    label_removed: bool = false,
};

fn cacheOf(rt: ?*gk_runtime, h: u64) ?*CacheBox {
    return core.handleGet(CacheBox, rt, .asset_cache, h);
}

fn destroyCacheBox(a: std.mem.Allocator, p: *anyopaque) void {
    const box: *CacheBox = @ptrCast(@alignCast(p));
    box.cache.deinit(a);
    box.released.deinit(a);
    a.destroy(box);
}

/// `out_handle` is 0 on failure.
pub export fn gk_asset_cache_create(rt: ?*gk_runtime, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(CacheBox) catch return core.oom(rt);
    box.* = .{ .allocator = r.allocator, .cache = resource.AssetCache.init(r.allocator) };
    return core.handlePublish(r, rt, .asset_cache, box, destroyCacheBox, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_asset_cache_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return core.handleDestroy(rt, .asset_cache, h);
}

fn keyArg(rt: ?*gk_runtime, ptr: ?[*]const u8, len: usize) ?[]const u8 {
    const s = core.strOf(ptr, len) orelse {
        _ = core.fail(rt, .invalid_argument, "null text with length {d}", .{len});
        return null;
    };
    if (std.mem.findScalar(u8, s, '\n') != null) {
        _ = core.fail(rt, .invalid_argument, "keys and labels must not contain a newline", .{});
        return null;
    }
    return s;
}

fn cacheStatus(rt: ?*gk_runtime, e: resource.AssetCache.Error) gk_status {
    return switch (e) {
        error.OutOfMemory => core.fail(rt, .out_of_memory, "out of memory", .{}),
        error.NotFound => core.fail(rt, .not_found, "key or label not found", .{}),
    };
}

pub export fn gk_asset_cache_increase(rt: ?*gk_runtime, h: u64, key: ?[*]const u8, key_len: usize) gk_status {
    const k = keyArg(rt, key, key_len) orelse return .invalid_argument;
    const b = cacheOf(rt, h) orelse return .stale_handle;
    b.cache.increaseRef(b.allocator, k) catch |e| return cacheStatus(rt, e);
    return .ok;
}

/// Drops one reference and stores the remaining count in `out_left` (0 removes the key). `not_found` for an
/// unknown key.
pub export fn gk_asset_cache_decrease(rt: ?*gk_runtime, h: u64, key: ?[*]const u8, key_len: usize, out_left: ?*u32) gk_status {
    const out_left_p = out_left orelse return core.nullArg(rt, "out_left");
    const b = cacheOf(rt, h) orelse return .stale_handle;
    const k = keyArg(rt, key, key_len) orelse return .invalid_argument;
    out_left_p.* = b.cache.decreaseRef(k) catch |e| return cacheStatus(rt, e);
    return .ok;
}

pub export fn gk_asset_cache_ref_count(rt: ?*gk_runtime, h: u64, key: ?[*]const u8, key_len: usize, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = cacheOf(rt, h) orelse return .stale_handle;
    const k = core.strOf(key, key_len) orelse return core.fail(rt, .invalid_argument, "null key with length {d}", .{key_len});
    out_p.* = b.cache.refCount(k);
    return .ok;
}

/// Adds `key` to `label`, creating the label.
pub export fn gk_asset_cache_add_label(rt: ?*gk_runtime, h: u64, label: ?[*]const u8, label_len: usize, key: ?[*]const u8, key_len: usize) gk_status {
    const l = keyArg(rt, label, label_len) orelse return .invalid_argument;
    const k = keyArg(rt, key, key_len) orelse return .invalid_argument;
    const b = cacheOf(rt, h) orelse return .stale_handle;
    b.cache.addLabel(b.allocator, l, k) catch |e| return cacheStatus(rt, e);
    return .ok;
}

pub export fn gk_asset_cache_has_label(rt: ?*gk_runtime, h: u64, label: ?[*]const u8, label_len: usize, out: ?*u8) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = cacheOf(rt, h) orelse return .stale_handle;
    const l = core.strOf(label, label_len) orelse return core.fail(rt, .invalid_argument, "null label with length {d}", .{label_len});
    out_p.* = @intFromBool(b.cache.hasLabel(l));
    return .ok;
}

/// Drops one reference for every key in `label`. Keys that reach 0 are the ones the host must release: read them
/// with `gk_asset_cache_released`. `out_label_removed` is non-zero when the whole label went. `not_found` for an
/// unknown label.
pub export fn gk_asset_cache_release_label(rt: ?*gk_runtime, h: u64, label: ?[*]const u8, label_len: usize, out_label_removed: ?*u8) gk_status {
    const out_label_removed_p = out_label_removed orelse return core.nullArg(rt, "out_label_removed");
    out_label_removed_p.* = 0;
    const l = keyArg(rt, label, label_len) orelse return .invalid_argument;
    const b = cacheOf(rt, h) orelse return .stale_handle;
    // Everything that can run out of memory happens before the first state change: afterwards `releaseLabel` only
    // appends into reserved space, so a failure can never leave the counts decreased with the keys unreported.
    const set = b.cache.labels.getPtr(l) orelse return cacheStatus(rt, error.NotFound);
    var joined: usize = 0;
    for (set.keys()) |k| joined += k.len + 1;
    var out: resource.AssetCache.Released = .{};
    defer out.deinit(b.allocator);
    out.assets.ensureTotalCapacity(b.allocator, set.count()) catch return oom(rt);
    b.released.ensureTotalCapacity(b.allocator, joined) catch return oom(rt);
    b.cache.releaseLabel(b.allocator, l, &out) catch |e| return cacheStatus(rt, e);
    b.released.clearRetainingCapacity();
    for (out.assets.items, 0..) |k, i| {
        if (i != 0) b.released.appendAssumeCapacity('\n');
        b.released.appendSliceAssumeCapacity(k);
    }
    out_label_removed_p.* = @intFromBool(out.label_removed);
    return .ok;
}

/// Copies the keys freed by the last `gk_asset_cache_release_label` (newline-separated, UTF-8, no trailing newline)
/// into `buf` as far as it fits (a null `buf` counts as length 0) and stores the full length in `out_total`.
/// Valid until the next `release_label`.
pub export fn gk_asset_cache_released(rt: ?*gk_runtime, h: u64, buf: ?[*]u8, len: usize, out_total: ?*usize) gk_status {
    const out_total_p = out_total orelse return core.nullArg(rt, "out_total");
    const b = cacheOf(rt, h) orelse return .stale_handle;
    core.copyOut(b.released.items, buf, len);
    out_total_p.* = b.released.items.len;
    return .ok;
}

// ---- tests ----------------------------------------------------------------------------------------------------------

fn longTime(_: ?*anyopaque, key: u32) callconv(.c) u8 {
    return if (key == 9) 0 else 1;
}

fn expectOk(st: gk_status) !void {
    try std.testing.expectEqual(gk_status.ok, st);
}

test "view navigation flow through the ABI" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var v: u64 = 0;
    try expectOk(gk_view_nav_create(rt, longTime, null, &v));
    var ops: [8]gk_nav_op = undefined;
    var n: usize = 0;

    try expectOk(gk_view_nav_request_switch(rt, v, 1, 100, 0));
    try std.testing.expectEqual(gk_status.pending, gk_view_nav_request_switch(rt, v, 2, 0, 0));
    try expectOk(gk_view_nav_ops(rt, v, &ops, ops.len, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(gk_nav_op_kind.load, ops[0].kind);
    try std.testing.expectEqual(@as(u32, 1), ops[0].id);
    try expectOk(gk_view_nav_loaded(rt, v, 1, 1));
    try expectOk(gk_view_nav_ops(rt, v, &ops, ops.len, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(gk_nav_op_kind.setup, ops[0].kind);
    try std.testing.expectEqual(@as(u64, 100), ops[0].state);
    try expectOk(gk_view_nav_step_done(rt, v, 1));
    try expectOk(gk_view_nav_ops(rt, v, &ops, ops.len, &n));
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(gk_status.pending, gk_view_nav_request_back(rt, v));
    try std.testing.expectEqual(gk_status.pending, gk_view_nav_request_switch(rt, v, 1, 101, 1));
    var cur: u32 = 0;
    try expectOk(gk_view_nav_settled_view(rt, v, &cur));
    try std.testing.expectEqual(@as(u32, 1), cur);
    try expectOk(gk_view_nav_transition_done(rt, v));
    try expectOk(gk_view_nav_current(rt, v, &cur));
    try std.testing.expectEqual(@as(u32, 1), cur);
    try std.testing.expectEqual(gk_status.not_found, gk_view_nav_request_back(rt, v));

    try expectOk(gk_view_nav_set_interrupt_policy(rt, v, .cancel));
    try expectOk(gk_view_nav_request_push(rt, v, 2, 0));
    try expectOk(gk_view_nav_loaded(rt, v, 2, 1));
    try expectOk(gk_view_nav_step_done(rt, v, 1));
    try expectOk(gk_view_nav_request_switch(rt, v, 3, 0, 0));
    var ids: [8]u64 = undefined;
    try expectOk(gk_view_nav_ops_with_ids(rt, v, &ops, &ids, ops.len, &n));
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqual(gk_nav_op_kind.show, ops[3].kind);
    try std.testing.expectEqual(gk_nav_op_kind.reverse, ops[4].kind);
    try std.testing.expectEqual(@as(u64, 0), ids[1]);
    try std.testing.expectEqual(ids[2], ids[3]);
    try std.testing.expect(ids[3] != ids[4]);
    try expectOk(gk_view_nav_transition_done_for(rt, v, ids[3]));
    var busy: u8 = 0;
    try expectOk(gk_view_nav_is_busy(rt, v, &busy));
    try std.testing.expectEqual(@as(u8, 1), busy);
    try expectOk(gk_view_nav_transition_done_for(rt, v, ids[4]));
    try expectOk(gk_view_nav_settled_view(rt, v, &cur));
    try std.testing.expectEqual(@as(u32, 1), cur);

    // Wrong kind and double destroy.
    try std.testing.expectEqual(gk_status.stale_handle, gk_popup_nav_top(rt, v, &cur));
    try expectOk(gk_view_nav_destroy(rt, v));
    try std.testing.expectEqual(gk_status.stale_handle, gk_view_nav_destroy(rt, v));
    try std.testing.expectEqual(gk_status.stale_handle, gk_view_nav_current(rt, v, &cur));
}

test "popup navigation and ttl" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var p: u64 = 0;
    try expectOk(gk_popup_nav_create(rt, null, null, &p));
    var ops: [8]gk_nav_op = undefined;
    var n: usize = 0;
    try expectOk(gk_popup_nav_show(rt, p, 5, 0));
    try expectOk(gk_popup_nav_ops(rt, p, &ops, ops.len, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(gk_nav_op_kind.load, ops[0].kind);
    try expectOk(gk_popup_nav_loaded(rt, p, 5, 1));
    try expectOk(gk_popup_nav_ops(rt, p, &ops, ops.len, &n));
    try expectOk(gk_popup_nav_setup_done(rt, p, 5, 1));
    var top: u32 = 0;
    try expectOk(gk_popup_nav_top(rt, p, &top));
    try std.testing.expectEqual(@as(u32, 5), top);

    var t: u64 = 0;
    try expectOk(gk_ttl_create(rt, longTime, null, &t));
    try std.testing.expectEqual(@as(f32, 10), gk_time_type_ttl(0));
    try expectOk(gk_ttl_add(rt, t, 3, 0));
    try expectOk(gk_ttl_add(rt, t, 4, 1));
    for (0..10) |_| try expectOk(gk_ttl_update(rt, t, 0, 0));
    var keys: [4]u32 = undefined;
    try expectOk(gk_ttl_take_released(rt, t, &keys, keys.len, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u32, 3), keys[0]);
    try expectOk(gk_ttl_count(rt, t, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try expectOk(gk_ttl_destroy(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_ttl_destroy(rt, t));
    // `p` is freed by gk_runtime_destroy.
}

test "asset cache labels" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var c: u64 = 0;
    try expectOk(gk_asset_cache_create(rt, &c));
    try expectOk(gk_asset_cache_increase(rt, c, "a", 1));
    try expectOk(gk_asset_cache_increase(rt, c, "b", 1));
    try expectOk(gk_asset_cache_increase(rt, c, "b", 1));
    try expectOk(gk_asset_cache_add_label(rt, c, "lvl", 3, "a", 1));
    try expectOk(gk_asset_cache_add_label(rt, c, "lvl", 3, "b", 1));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_asset_cache_increase(rt, c, "x\ny", 3));
    var removed: u8 = 9;
    try expectOk(gk_asset_cache_release_label(rt, c, "lvl", 3, &removed));
    try std.testing.expectEqual(@as(u8, 0), removed);
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    try expectOk(gk_asset_cache_released(rt, c, &buf, buf.len, &n));
    try std.testing.expectEqualStrings("a", buf[0..n]);
    // A null buffer counts as length 0 whatever `len` says.
    try expectOk(gk_asset_cache_released(rt, c, null, 64, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    var count: u32 = 0;
    try expectOk(gk_asset_cache_ref_count(rt, c, "b", 1, &count));
    try std.testing.expectEqual(@as(u32, 1), count);
    var left: u32 = 0;
    try std.testing.expectEqual(gk_status.not_found, gk_asset_cache_decrease(rt, c, "zz", 2, &left));
    try expectOk(gk_asset_cache_destroy(rt, c));
    try std.testing.expectEqual(gk_status.stale_handle, gk_asset_cache_increase(rt, c, "a", 1));
}

const Reenter = struct {
    rt: *gk_runtime,
    handle: u64 = 0,
    calls: u32 = 0,
    mutate: gk_status = .ok,
    destroy: gk_status = .ok,
    read: gk_status = .ok,
};

/// A hostile `time_type` callback: tries to mutate, destroy and read its own handle and to destroy the runtime.
fn reenterTtl(user: ?*anyopaque, _: u32) callconv(.c) u8 {
    const me: *Reenter = @ptrCast(@alignCast(user.?));
    me.calls += 1;
    var n: usize = 0;
    me.mutate = gk_ttl_add(me.rt, me.handle, 77, 1);
    me.destroy = gk_ttl_destroy(me.rt, me.handle);
    me.read = gk_ttl_count(me.rt, me.handle, &n);
    core.gk_runtime_destroy(me.rt);
    return 1;
}

fn reenterPopup(user: ?*anyopaque, _: u32) callconv(.c) u8 {
    const me: *Reenter = @ptrCast(@alignCast(user.?));
    me.calls += 1;
    var top: u32 = 0;
    me.mutate = gk_popup_nav_show(me.rt, me.handle, 8, 0);
    me.destroy = gk_popup_nav_destroy(me.rt, me.handle);
    me.read = gk_popup_nav_top(me.rt, me.handle, &top);
    core.gk_runtime_destroy(me.rt);
    return 1;
}

test "a callback that re-enters its own handle or destroys the runtime gets pending and corrupts nothing" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var me: Reenter = .{ .rt = rt };

    try expectOk(gk_ttl_create(rt, reenterTtl, &me, &me.handle));
    try expectOk(gk_ttl_add(rt, me.handle, 1, 1)); // the host's own add: no callback involved
    try std.testing.expectEqual(@as(u32, 0), me.calls);
    try expectOk(gk_ttl_stop_reserve(rt, me.handle, 1)); // calls the callback
    try std.testing.expectEqual(@as(u32, 1), me.calls);
    try std.testing.expectEqual(gk_status.pending, me.mutate);
    try std.testing.expectEqual(gk_status.pending, me.destroy);
    try std.testing.expectEqual(gk_status.pending, me.read);
    try expectOk(gk_ttl_free_all(rt, me.handle)); // calls it for every entry
    var n: usize = 0;
    try expectOk(gk_ttl_count(rt, me.handle, &n));
    try std.testing.expectEqual(@as(usize, 1), n); // the callback's add never happened
    try expectOk(gk_ttl_add(rt, me.handle, 2, 1)); // handle and runtime are intact, and not left busy
    try expectOk(gk_ttl_destroy(rt, me.handle));

    var p: Reenter = .{ .rt = rt };
    try expectOk(gk_popup_nav_create(rt, reenterPopup, &p, &p.handle));
    try expectOk(gk_popup_nav_show(rt, p.handle, 5, 0));
    try expectOk(gk_popup_nav_loaded(rt, p.handle, 5, 1)); // the load report asks the callback
    try std.testing.expect(p.calls >= 1);
    try std.testing.expectEqual(gk_status.pending, p.mutate);
    try std.testing.expectEqual(gk_status.pending, p.destroy);
    try std.testing.expectEqual(gk_status.pending, p.read);
    var open: u8 = 9;
    try expectOk(gk_popup_nav_is_open(rt, p.handle, 8, &open)); // the callback's show(8) never happened
    try std.testing.expectEqual(@as(u8, 0), open);
    try expectOk(gk_popup_nav_destroy(rt, p.handle));
}

pub const meta = struct {
    pub const params = .{
        .gk_view_nav_create = .{"rt", "time_type", "user", "out_handle"},
        .gk_view_nav_destroy = .{"rt", "h"},
        .gk_view_nav_ops = .{"rt", "h", "out", "max", "out_count"},
        .gk_view_nav_request_switch = .{"rt", "h", "view", "state", "can_transition_to_self"},
        .gk_view_nav_request_push = .{ "rt", "h", "view", "state" },
        .gk_view_nav_set_interrupt_policy = .{ "rt", "h", "policy" },
        .gk_view_nav_ops_with_ids = .{ "rt", "h", "out", "animation_ids", "max", "out_count" },
        .gk_view_nav_transition_done_for = .{ "rt", "h", "animation_id" },
        .gk_view_nav_settled_view = .{ "rt", "h", "out" },
        .gk_view_nav_request_back = .{"rt", "h"},
        .gk_view_nav_preload = .{"rt", "h", "view"},
        .gk_view_nav_loaded = .{"rt", "h", "view", "ok"},
        .gk_view_nav_step_done = .{"rt", "h", "ok"},
        .gk_view_nav_transition_done = .{"rt", "h"},
        .gk_view_nav_set_state = .{"rt", "h", "view", "state", "out_updated"},
        .gk_view_nav_reserve = .{"rt", "h", "view"},
        .gk_view_nav_tick = .{"rt", "h"},
        .gk_view_nav_is_busy = .{"rt", "h", "out"},
        .gk_view_nav_is_loaded = .{"rt", "h", "view", "out"},
        .gk_view_nav_current = .{"rt", "h", "out"},
        .gk_popup_nav_create = .{"rt", "time_type", "user", "out_handle"},
        .gk_popup_nav_destroy = .{"rt", "h"},
        .gk_popup_nav_ops = .{"rt", "h", "out", "max", "out_count"},
        .gk_popup_nav_show = .{"rt", "h", "id", "state"},
        .gk_popup_nav_loaded = .{"rt", "h", "id", "ok"},
        .gk_popup_nav_setup_done = .{"rt", "h", "id", "ok"},
        .gk_popup_nav_hide = .{"rt", "h", "id"},
        .gk_popup_nav_hide_top = .{"rt", "h"},
        .gk_popup_nav_hide_all = .{"rt", "h"},
        .gk_popup_nav_reserve = .{"rt", "h", "id"},
        .gk_popup_nav_stop_reserve = .{"rt", "h", "id"},
        .gk_popup_nav_tick = .{"rt", "h"},
        .gk_popup_nav_top = .{"rt", "h", "out"},
        .gk_popup_nav_is_open = .{"rt", "h", "id", "out"},
        .gk_popup_nav_is_loaded = .{"rt", "h", "id", "out"},
        .gk_time_type_ttl = .{"time_type"},
        .gk_ttl_create = .{"rt", "time_type", "user", "out_handle"},
        .gk_ttl_destroy = .{"rt", "h"},
        .gk_ttl_add = .{"rt", "h", "key", "time_type"},
        .gk_ttl_reserve = .{"rt", "h", "key"},
        .gk_ttl_stop_reserve = .{"rt", "h", "key"},
        .gk_ttl_free = .{"rt", "h", "key"},
        .gk_ttl_free_all = .{"rt", "h"},
        .gk_ttl_clear = .{"rt", "h"},
        .gk_ttl_count = .{"rt", "h", "out"},
        .gk_ttl_update = .{"rt", "h", "shower", "has_shower"},
        .gk_ttl_take_released = .{"rt", "h", "out", "max", "out_count"},
        .gk_asset_cache_create = .{"rt", "out_handle"},
        .gk_asset_cache_destroy = .{"rt", "h"},
        .gk_asset_cache_increase = .{"rt", "h", "key", "key_len"},
        .gk_asset_cache_decrease = .{"rt", "h", "key", "key_len", "out_left"},
        .gk_asset_cache_ref_count = .{"rt", "h", "key", "key_len", "out"},
        .gk_asset_cache_add_label = .{"rt", "h", "label", "label_len", "key", "key_len"},
        .gk_asset_cache_has_label = .{"rt", "h", "label", "label_len", "out"},
        .gk_asset_cache_release_label = .{"rt", "h", "label", "label_len", "out_label_removed"},
        .gk_asset_cache_released = .{"rt", "h", "buf", "len", "out_total"},
    };
    pub const docs = .{
        .gk_view_nav_create = "`out_handle` is 0 on failure.",
        .gk_view_nav_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_view_nav_ops = "Moves up to `max` queued ops into `out` (oldest first) and returns how many; call again while it returns `max`.",
        .gk_view_nav_request_switch = "Asks for `view` to become current with `state`. Interrupting an active animation requires opting in. Switching to the current view only refreshes it when `can_transition_to_self` is non-zero.",
        .gk_view_nav_request_push = "Pushes a view onto history, including an earlier view. Pushing the current view is a no-op while idle.",
        .gk_view_nav_set_interrupt_policy = "Defaults to busy. Enable replacement or cancellation only when the host handles ops 8 and 9.",
        .gk_view_nav_ops_with_ids = "Drains ops and their parallel animation IDs. Non-animation ops have ID zero.",
        .gk_view_nav_transition_done_for = "Reports completion for the given animation. Superseded completions are ignored.",
        .gk_view_nav_settled_view = "Returns the last settled view for lifecycle callbacks, or not_found.",
        .gk_view_nav_request_back = "Returns to the previous view. During animation, behavior depends on the interrupt policy.",
        .gk_view_nav_preload = "Queues a load of `view` ahead of time; no-op when loaded or loading.",
        .gk_view_nav_loaded = "The host finished (`ok` non-zero) or failed loading `view`.",
        .gk_view_nav_step_done = "Reports setup / go_back / refresh. Success starts or retargets the animation. Failure abandons the request.",
        .gk_view_nav_transition_done = "Reports synchronous completion of the current animation. Use transition_done_for for across-tick completions.",
        .gk_view_nav_set_state = "Updates the stored state of `view`; `out_updated` is zero when nothing was updated.",
        .gk_view_nav_tick = "One TTL tick; call once per second of unscaled time. Never ages the current view; evictions queue `release` ops.",
        .gk_view_nav_current = "`ok` and the current view in `out`, or `not_found` before the first switch completes.",
        .gk_popup_nav_create = "`out_handle` is 0 on failure.",
        .gk_popup_nav_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_popup_nav_ops = "Moves up to `max` queued ops into `out` (oldest first) and returns how many.",
        .gk_popup_nav_show = "Opens popup `id` with `state`, loading it first when needed.",
        .gk_popup_nav_loaded = "A failed load drops every show that waited on `id`.",
        .gk_popup_nav_setup_done = "Setup finished; a popup hidden while setting up stays hidden, failure undoes the open.",
        .gk_popup_nav_hide = "Takes `id` off the stack and starts its TTL clock; the queued op tells the host to play the hide animation.",
        .gk_popup_nav_hide_all = "Hides every open popup (bottom to top) and releases all reserves.",
        .gk_popup_nav_tick = "One TTL tick; call once per second of unscaled time. Evictions queue `release` ops.",
        .gk_popup_nav_top = "`ok` and the topmost open popup in `out`, or `not_found` when none is open.",
        .gk_time_type_ttl = "Ticks (calls of `gk_ttl_update`) an unreferenced resource of the given type stays alive; unknown types use short.",
        .gk_ttl_create = "`out_handle` is 0 on failure.",
        .gk_ttl_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_ttl_add = "Starts tracking `key` with the given `gk_time_type`, or refreshes its time.",
        .gk_ttl_stop_reserve = "Drops all reserves and restarts the clock with the type the callback reports for `key`.",
        .gk_ttl_count = "Number of tracked keys.",
        .gk_ttl_update = "One tick. `has_shower` non-zero protects `shower` (the key currently shown) from ageing. Evicted keys are held by the table until `gk_ttl_take_released`.",
        .gk_ttl_take_released = "Moves up to `max` evicted keys into `out` (eviction order; a null `out` counts as `max` 0) and stores how many in `out_count`; call again while it equals `max`.",
        .gk_asset_cache_create = "`out_handle` is 0 on failure.",
        .gk_asset_cache_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_asset_cache_decrease = "Drops one reference and stores the remaining count in `out_left` (0 removes the key). `not_found` for an unknown key.",
        .gk_asset_cache_add_label = "Adds `key` to `label`, creating the label.",
        .gk_asset_cache_release_label = "Drops one reference for every key in `label`. Keys that reach 0 are the ones the host must release: read them with `gk_asset_cache_released`. `out_label_removed` is non-zero when the whole label went. `not_found` for an unknown label.",
        .gk_asset_cache_released = "Copies the keys freed by the last `gk_asset_cache_release_label` (newline-separated, UTF-8, no trailing newline) into `buf` as far as it fits (a null `buf` counts as length 0) and stores the full length in `out_total`. Valid until the next `release_label`.",
    };
};
