//! The saves plugin: writes the game's save when the app goes to the background, is terminated or quits, so a mobile
//! game keeps its run without a line of lifecycle code. A game opts in by declaring `pub const Save =
//! engine.save.WorldModule(World, .{})` in its module (the Loop then calls `autoWorld`), or by `useWorld` /
//! `setWriter` in its `plugins`. Nothing is saved otherwise. Loading stays the game's call, in `start`: catch the error of
//! `ctx.get(engine.saves).?.load(ctx)`, never `try` it (docs/engine.md "Saves").
//!
//! The save is synchronous inside the event callback, through `Store.save` of the serialized document (a temporary
//! file, fsync and rename: the previous save is intact whatever happens), under `host.watchdog.allowStall`. It has no
//! `frame` or `tick` hook and allocates only while saving. Skipped: no window, a driven run (script, recording, given
//! seed, `--gk-restore`), `App.live` (the dev watcher's image decides the start), `App.past` and `App.inHistory`
//! (replay and the past World), a failed tick, frame or event hook (`App.aborted`: the World may be half-mutated), a
//! save that failed to load (`load_failed`, until the game decides) and a document identical to the one last written
//! (World and clock, by hash). The quit save runs from `Loop.teardown`, before the game's `quit` and before any plugin
//! is torn down. Opt out with the `State` fields, set in the game's `plugins` after `add`, or leave the plugin out.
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
/// The freeze watchdog's grace for one write, asked after the unchanged check (`host.watchdog.allowStall`; the larger of
/// two graces in a frame wins).
const save_grace_ms = 10_000;

pub const State = struct {
    /// Off: nothing is saved or loaded by this plugin.
    enabled: bool = true,
    on_background: bool = true,
    on_terminating: bool = true,
    /// At shutdown, before the game's `quit` (`Loop.teardown`).
    on_quit: bool = true,
    slot: []const u8 = "run",
    /// The directory holding `saves/`; null is the per-user data directory (`SDL_GetPrefPath(org, app name)`). Tests
    /// and games with their own location set it; a set root also lets a run without a window save.
    root: ?[]const u8 = null,
    fill: ?Fill = null,
    userdata: ?*anyopaque = null,
    apply: ?Apply = null,
    /// A hash of the document last written, so a lifecycle event that changed nothing writes nothing. Events and
    /// `frame` hooks write the World without ticking, so the content is compared, not the tick.
    last_key: ?u64 = null,
    /// `load` failed with this error: the save on disk is newer than this build, does not apply, or could not be read.
    /// Automatic saves stop, so the next save does not push the player's file out (to `.bak`, then gone), until the
    /// game calls `clearLoadFailure` or `saveNow`. A corrupt file is not this: the store has already set it aside.
    load_failed: ?anyerror = null,
    /// Which refusals were already logged (bit 0: `App.aborted`, bit 1: `load_failed`), so a refused save says why once.
    refusal_logged: u2 = 0,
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

    /// A run whose start the game does not own: a script, a recording, a given seed or `--gk-restore`.
    fn driven(ctx: *const Ctx) bool {
        if (appOf(ctx).restored) return true;
        const hc = hostOf(ctx) orelse return false;
        return hc.agent.has_script or hc.agent.recording() or hc.agent_seed != null;
    }

    /// Whether a save could be written now, apart from a failed load.
    fn writable(s: *const State, ctx: *const Ctx) bool {
        if (!s.enabled or s.fill == null or ctx.world_ptr == null) return false;
        const app = appOf(ctx);
        if (app.past or app.inHistory() or app.aborted or app.live or app.failure != null) return false;
        if (hostOf(ctx) == null and s.root == null) return false;
        return !driven(ctx);
    }

    /// Whether an automatic save would be written now.
    pub fn active(s: *const State, ctx: *const Ctx) bool {
        return s.load_failed == null and s.writable(ctx);
    }

    /// The game has dealt with the save that failed to load (told the player, or copied the file aside) and accepts
    /// that the next save replaces it: automatic saves resume. The old file then survives one more save as `.bak`
    /// and is gone after that; a file from a newer build is set aside by the next save as `.newer-<n>`.
    pub fn clearLoadFailure(s: *State) void {
        s.load_failed = null;
    }

    /// Saves now, for a checkpoint. A successful `saveNow` also clears `load_failed`, since the game chose to write.
    /// False when nothing was written: the plugin is off, the run is driven, live, in the past or aborted. Errors are
    /// the store's and the writer's.
    pub fn saveNow(s: *State, ctx: *Ctx) !bool {
        if (!s.writable(ctx)) return false;
        try s.write(ctx, false);
        s.load_failed = null;
        return true;
    }

    /// Loads the slot into the World and the clock, for the game's `start`. False when nothing was loaded: disabled,
    /// a driven run, no `Save`, no save yet, or a corrupt one (the store moves a corrupt file aside as `.corrupt-<n>`
    /// and falls back to `.bak` first, so there is nothing left to protect: start fresh and save as usual). A save
    /// that is newer than this build, does not apply or cannot be read returns its error, leaves the new World as it
    /// is (all or nothing) and sets `load_failed`, which stops the automatic saves: catch the error, start fresh, tell
    /// the player or copy the file aside, then call `clearLoadFailure`. Do not `try` it in `start`: the game would
    /// fail to launch on every run.
    pub fn load(s: *State, ctx: *Ctx) !bool {
        const apply = s.apply orelse return false;
        if (!s.enabled) return false;
        const app = appOf(ctx);
        if (app.live or driven(ctx)) return false;
        if (hostOf(ctx) == null and s.root == null) return false;
        return s.loadSlot(ctx, apply) catch |err| {
            s.load_failed = err;
            return err;
        };
    }

    fn loadSlot(s: *State, ctx: *Ctx, apply: Apply) !bool {
        const rt = try s.openRuntime(appOf(ctx));
        defer rt.destroy();
        var store = save.Store.init(rt, save.store.default_dir);
        defer store.deinit();
        var loaded = store.loadDoc(s.slot) catch |err| switch (err) {
            error.NotFound, error.CorruptData => return false,
            else => return err,
        };
        defer loaded.doc.deinit();
        var report: gk_world.RestoreReport = .{};
        return apply(ctx, &loaded.doc, &report);
    }

    fn openRuntime(s: *const State, app: *app_mod.App) !*io.Runtime {
        // The process's own Io, like the host's other file code: no thread pool is made per save.
        const process_io = std.Io.Threaded.global_single_threaded.io();
        if (s.root) |root| return io.Runtime.createWithIo(app.gpa, process_io, root, .{});
        const pref = sdl.SDL_GetPrefPath(app.org.ptr, app.app_name.ptr) orelse return error.NoPrefPath;
        defer sdl.SDL_free(pref);
        return io.Runtime.createWithIo(app.gpa, process_io, std.mem.span(pref), .{});
    }

    /// `skip_same`: a lifecycle save skips a document identical to the last one written.
    fn write(s: *State, ctx: *Ctx, skip_same: bool) !void {
        const app = appOf(ctx);
        const started = sdl.SDL_GetTicksNS();
        var doc = save.Doc.init(app.gpa);
        defer doc.deinit();
        try s.fill.?(s.userdata, ctx, &doc);
        const bytes = try doc.write(app.gpa);
        defer app.gpa.free(bytes);
        // The slot and the root are part of the key: a document written elsewhere is not "the last one written".
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(s.slot);
        hasher.update(&.{0});
        hasher.update(s.root orelse "");
        hasher.update(&.{0});
        hasher.update(bytes);
        const key = hasher.final();
        if (skip_same and s.last_key == key) return;
        // Opening the directory and the fsync can outlast the freeze watchdog's threshold.
        host.watchdog.allowStall(save_grace_ms);
        const rt = try s.openRuntime(app);
        defer rt.destroy();
        var store = save.Store.init(rt, save.store.default_dir);
        defer store.deinit();
        try store.save(s.slot, bytes);
        s.last_key = key;
        s.written += 1;
        s.last_ms = @as(f32, @floatFromInt(sdl.SDL_GetTicksNS() - started)) / std.time.ns_per_ms;
        if (s.last_ms > slow_save_ms) sdl.SDL_Log("engine: the save took %.0f ms (slot %.*s)", @as(f64, s.last_ms), @as(c_int, @intCast(s.slot.len)), s.slot.ptr);
    }

    /// A lifecycle save: skipped when nothing changed, and a failure is logged and kept in `last_error` rather than
    /// ending the run (the game goes on with the previous save on disk).
    fn auto(s: *State, ctx: *Ctx, why: [:0]const u8) void {
        if (!s.active(ctx)) return s.noteRefusal(ctx, why);
        s.write(ctx, true) catch |err| {
            s.last_error = err;
            sdl.SDL_Log("engine: the %s save failed: %s", why.ptr, @errorName(err).ptr);
            return;
        };
        s.last_error = null;
    }

    /// Says once why an automatic save was refused for a failure the game should know about.
    fn noteRefusal(s: *State, ctx: *const Ctx, why: [:0]const u8) void {
        if (!s.enabled or s.fill == null or ctx.world_ptr == null or driven(ctx)) return;
        const app = appOf(ctx);
        if (app.live or app.past or app.inHistory()) return;
        if (app.aborted) {
            if (s.refusal_logged & 1 != 0) return;
            s.refusal_logged |= 1;
            sdl.SDL_Log("engine: the %s save is skipped: a tick, frame or event hook failed, so the World may be half-mutated", why.ptr);
        } else if (s.load_failed) |err| {
            if (s.refusal_logged & 2 != 0) return;
            s.refusal_logged |= 2;
            sdl.SDL_Log("engine: the %s save is skipped: the save failed to load (%s); the game decides with clearLoadFailure", why.ptr, @errorName(err).ptr);
        }
    }

    /// The quit save, called by `Loop.teardown` before the game's `quit` and before any plugin is torn down.
    pub fn quitSave(s: *State, ctx: *Ctx) void {
        if (s.on_quit) s.auto(ctx, "quit");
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
