//! The saves plugin: writes the game's save when the app goes to the background, is terminated or quits, so a mobile
//! game keeps its run without a line of lifecycle code. A game opts in by declaring `pub const Save =
//! engine.save.WorldModule(World, .{})` in its module (the Loop then calls `autoWorld`), or by `useWorld` /
//! `setWriter` in its `plugins`. Nothing is saved otherwise. Loading stays the game's call, in `start`:
//! `_ = try ctx.get(engine.saves).?.load(ctx)`.
//!
//! The save is synchronous inside the event callback, through `Store.saveDoc` (a temporary file, fsync and rename: the
//! previous save is intact whatever happens). It has no `frame` or `tick` hook and allocates only while saving.
//! Skipped: no window, a driven run (script, recording, given seed), `App.live` (the dev watcher's image decides the
//! start), `App.past` (history and replay), a held hook failure (the World is part-way through a tick) and a tick that
//! was already saved. Opt out with the `State` fields, set in the game's `plugins` after `add`, or leave the plugin out.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const save = @import("gk_save");
const io = @import("gk_io");
const gk_world = @import("gk_world");
const app_mod = @import("app.zig");
const Ctx = app_mod.Ctx;
const appOf = app_mod.appOf;
const hostOf = app_mod.hostOf;

pub const name = "saves";
/// Holds function pointers and the game's writer: rebuilt by the game's `plugins`, never part of a snapshot.
pub const transient = true;

/// Fills the document for a game that writes its own envelope: `setWriter`.
pub const Fill = *const fn (userdata: ?*anyopaque, ctx: *Ctx, doc: *save.Doc) anyerror!void;
const Apply = *const fn (ctx: *Ctx, doc: *save.Doc, report: *gk_world.RestoreReport) anyerror!bool;

/// A save slower than this is logged: it holds the callback the OS gives the app before it freezes it.
pub const slow_save_ms = 250;

pub const State = struct {
    /// Off: nothing is saved or loaded by this plugin.
    enabled: bool = true,
    on_background: bool = true,
    on_terminating: bool = true,
    /// At shutdown, after the game's `quit`.
    on_quit: bool = true,
    slot: []const u8 = "run",
    /// The directory holding `saves/`; null is the per-user data directory (`SDL_GetPrefPath(org, app name)`). Tests
    /// and games with their own location set it; a set root also lets a run without a window save.
    root: ?[]const u8 = null,
    fill: ?Fill = null,
    userdata: ?*anyopaque = null,
    apply: ?Apply = null,
    /// The tick of the latest save, so a second lifecycle event with no tick between writes nothing.
    last_tick: ?u64 = null,
    /// Saves written, and the latest save's error and duration, for tools and tests.
    written: u32 = 0,
    last_error: ?anyerror = null,
    last_ms: f32 = 0,

    /// Saves and loads the game's `World` module (`engine.save.WorldModule`), with the App clock. `slot` renames the
    /// slot. Replaces an earlier writer.
    pub fn useWorld(s: *State, comptime Module: type, options: struct { slot: ?[]const u8 = null }) void {
        if (options.slot) |slot| s.slot = slot;
        s.fill = WorldWire(Module).fill;
        s.apply = WorldWire(Module).apply;
    }

    /// `useWorld` for the module the game declared as `Save`: keeps a writer the game's `plugins` already set.
    pub fn autoWorld(s: *State, comptime Module: type) void {
        if (s.fill == null) s.useWorld(Module, .{});
    }

    /// Writes the document yourself (several modules, another shape). `fill` adds modules to the empty document; `load`
    /// does nothing for it.
    pub fn setWriter(s: *State, userdata: ?*anyopaque, fill: Fill) void {
        s.fill = fill;
        s.userdata = userdata;
        s.apply = null;
    }

    /// Whether a save would be written now.
    pub fn active(s: *const State, ctx: *const Ctx) bool {
        if (!s.enabled or s.fill == null or ctx.world_ptr == null) return false;
        const app = appOf(ctx);
        if (app.past or app.live or app.failure != null) return false;
        const hc = hostOf(ctx) orelse return s.root != null;
        return !(hc.agent.has_script or hc.agent.recording() or hc.agent_seed != null);
    }

    /// Saves now, for a checkpoint. False when `active` is false. Errors are the store's and the writer's.
    pub fn saveNow(s: *State, ctx: *Ctx) !bool {
        if (!s.active(ctx)) return false;
        try s.write(ctx);
        return true;
    }

    /// Loads the slot into the World and the clock, for the game's `start`. False when nothing was loaded: disabled,
    /// a driven run, no `Save`, or no save yet. A save that does not apply fails with its error and leaves the new
    /// World as it is (all or nothing); a game that wants to go on without it catches it.
    pub fn load(s: *State, ctx: *Ctx) !bool {
        const apply = s.apply orelse return false;
        if (!s.enabled) return false;
        const app = appOf(ctx);
        if (app.live) return false;
        if (hostOf(ctx)) |hc| {
            if (hc.agent.has_script or hc.agent.recording() or hc.agent_seed != null) return false;
        } else if (s.root == null) return false;
        const rt = try s.openRuntime(app);
        defer rt.destroy();
        var store = save.Store.init(rt, save.store.default_dir);
        defer store.deinit();
        var loaded = store.loadDoc(s.slot) catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        defer loaded.doc.deinit();
        var report: gk_world.RestoreReport = .{};
        return apply(ctx, &loaded.doc, &report);
    }

    fn openRuntime(s: *const State, app: *app_mod.App) !*io.Runtime {
        if (s.root) |root| return io.Runtime.create(app.gpa, root, .{});
        const pref = sdl.SDL_GetPrefPath(app.org.ptr, app.app_name.ptr) orelse return error.NoPrefPath;
        defer sdl.SDL_free(pref);
        return io.Runtime.create(app.gpa, std.mem.span(pref), .{});
    }

    fn write(s: *State, ctx: *Ctx) !void {
        const app = appOf(ctx);
        const started = sdl.SDL_GetTicksNS();
        const rt = try s.openRuntime(app);
        defer rt.destroy();
        var store = save.Store.init(rt, save.store.default_dir);
        defer store.deinit();
        var doc = save.Doc.init(app.gpa);
        defer doc.deinit();
        try s.fill.?(s.userdata, ctx, &doc);
        try store.saveDoc(s.slot, &doc);
        s.last_tick = ctx.ticks;
        s.written += 1;
        s.last_ms = @as(f32, @floatFromInt(sdl.SDL_GetTicksNS() - started)) / std.time.ns_per_ms;
        if (s.last_ms > slow_save_ms) sdl.SDL_Log("engine: the save took %.0f ms (slot %.*s)", @as(f64, s.last_ms), @as(c_int, @intCast(s.slot.len)), s.slot.ptr);
    }

    /// A lifecycle save: skipped when the tick was already saved, and a failure is logged and kept in `last_error`
    /// rather than ending the run (the game goes on with the previous save on disk).
    fn auto(s: *State, ctx: *Ctx, why: [:0]const u8) void {
        if (!s.active(ctx)) return;
        if (s.last_tick == ctx.ticks) return;
        s.write(ctx) catch |err| {
            s.last_error = err;
            sdl.SDL_Log("engine: the %s save failed: %s", why.ptr, @errorName(err).ptr);
            return;
        };
        s.last_error = null;
    }
};

fn WorldWire(comptime Module: type) type {
    return struct {
        fn fill(_: ?*anyopaque, ctx: *Ctx, doc: *save.Doc) anyerror!void {
            try doc.putApp(Module, ctx);
        }
        fn apply(ctx: *Ctx, doc: *save.Doc, report: *gk_world.RestoreReport) anyerror!bool {
            return doc.applyApp(Module, ctx, report, .{ .on_field_error = .default });
        }
    };
}

pub fn after_event(s: *State, ctx: *Ctx, ev: host.app.Event) !void {
    switch (ev) {
        .background => if (s.on_background) s.auto(ctx, "background"),
        .terminating => if (s.on_terminating) s.auto(ctx, "terminating"),
        else => {},
    }
}

pub fn deinit(s: *State, ctx: *Ctx) void {
    if (s.on_quit) s.auto(ctx, "quit");
}
