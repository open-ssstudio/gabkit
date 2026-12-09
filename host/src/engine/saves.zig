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
//!
//! Signing (`State.sign`, off by default) makes the store write signed envelopes and report a `Trust` on every load
//! (`State.trust`). The key lives in the platform's secure storage (`host.credentials`, a separate entry from the
//! session's). Order matters: the key is made, and the saves already on disk are signed (`Store.adopt`), only in `load`
//! (or `prepareSigning`), before the game's own saves start; a save only uses a key that already exists, and writes plain v1
//! without one. A game that never calls `load` (it starts a new run every launch, or uses `setWriter`) must call
//! `prepareSigning(ctx)` in `start`. With no key on the device `load` makes one in memory, signs every save on disk and stores
//! the key last, so a crash in between repeats the work. A key that cannot be read right now never becomes a new key: that
//! launch saves plain v1 and loads report `unchecked`. Desktop has no key storage, so nothing changes there. On Android the
//! game needs `.maven.glue.credentials = true` (docs/host.md), or there is no key storage either. On iOS the plugin uses no key
//! storage until the game sets `key_backend = host.credentials.nativeKeyBackend()` (it needs GkCredentials.swift). The key is kept in the
//! `signer` field only: not logged, not in a snapshot, and its Zig copy is zeroed in `deinit` (Java and the OS may still
//! hold copies until they are collected).

const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const save = @import("gk_save");
const io = @import("gk_io");
const gk_world = @import("gk_world");
const credentials = host.credentials;
const app_mod = @import("app.zig");
const hostlog = @import("../log.zig");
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
    /// Sign saves (envelope v2, docs/formats/save.md "Signed saves") and report `trust` on a load. Off by default: a
    /// build that only reads v1 answers `VersionMismatch` to a signed file and leaves it alone, so turn this on one
    /// release after the release that can read v2. Set it in the game's `plugins`. It only detects edits and never
    /// blocks a load. Honest players can be `suspect` (a session that could not read its key saves plain v1), so do not
    /// punish on `suspect` alone. The key is made in `load` or `prepareSigning`, never in a save. On Android the game
    /// needs `.maven.glue.credentials = true`; on iOS set `key_backend` (below). Without a key store, saves stay v1.
    sign: bool = false,
    /// How far the save the last `load` read can be trusted: `unchecked` when `sign` is off, there is no key store (desktop) or
    /// the key could not be read, `first_seen` while this launch made the key, otherwise `verified` or `suspect`.
    trust: save.Trust = .unchecked,
    /// Where the signing key lives. Null is automatic: the Android Keystore on Android, none on desktop and none on iOS. An iOS
    /// game that ships GkCredentials.swift sets `host.credentials.nativeKeyBackend()` here (the plugin never references the
    /// iOS symbols otherwise, so a game without that file still links). Tests pass `.{ .memory = &credentials.Memory }`.
    key_backend: ?credentials.Backend = null,
    /// This launch's signing key, resolved on the first load or save. Never part of a snapshot (the plugin is transient).
    signer: ?save.Signer = null,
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
    pub fn driven(ctx: *const Ctx) bool {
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
    /// With `sign` on it also makes the signing key and signs the saves on disk first (`prepareSigning`), so no other save
    /// may be in flight: call it in `start`, before anything saves.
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
        s.trust = .unchecked;
        store.signer = s.signerFor(rt, true);
        var loaded = store.loadDoc(s.slot) catch |err| switch (err) {
            error.NotFound, error.CorruptData => return false,
            else => return err,
        };
        defer loaded.doc.deinit();
        s.trust = loaded.trust;
        var report: gk_world.RestoreReport = .{};
        return apply(ctx, &loaded.doc, &report);
    }

    /// Makes the signing key now if the device has none, and signs the saves already on disk, so the game's saves are
    /// signed from the first one. `load` does this itself; call it in `start` in a game that does not load (a new run
    /// every launch, or `setWriter`). It does nothing when `sign` is off, in the runs that do not save (driven, live,
    /// no window and no `root`) or without key storage. A key that cannot be read right now is retried by the next call.
    /// It signs files in place, so no other save may be in flight: call it in `start`, before anything saves.
    pub fn prepareSigning(s: *State, ctx: *Ctx) void {
        if (!s.sign or !s.enabled) return;
        const app = appOf(ctx);
        if (app.live or driven(ctx)) return;
        if (hostOf(ctx) == null and s.root == null) return;
        const rt = s.openRuntime(app) catch return;
        defer rt.destroy();
        _ = s.signerFor(rt, true);
    }

    /// The signing key for this launch, or null (signing is off, no key storage, the key cannot be read now, there is
    /// no entropy, or `create` is false and the device has no key yet). Resolved once; a key that was unavailable is asked
    /// again on the next call. Only `create` makes a key and runs `adopt`.
    fn signerFor(s: *State, rt: *io.Runtime, create: bool) ?*const save.Signer {
        if (!s.sign) return null;
        if (s.signer) |*sg| return sg;
        const backend = s.key_backend orelse credentials.automaticKeyBackend() orelse return null;
        var creds = credentials.Credentials.init(backend);
        var found = creds.loadSaveKey();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&found));
        switch (found) {
            .unavailable => return null,
            .key => |k| s.signer = .{ .key = k },
            .none => {
                if (!create) return null;
                var key: [credentials.save_key_len]u8 = undefined;
                defer std.crypto.secureZero(u8, &key);
                std.Io.randomSecure(std.Io.Threaded.global_single_threaded.io(), &key) catch return null;
                s.signer = .{ .key = key, .fresh = true };
                var store = save.Store.init(rt, save.store.default_dir);
                defer store.deinit();
                store.signer = &s.signer.?;
                finishAdopt(rt, &creds, &key, store.adopt());
            },
        }
        return &s.signer.?;
    }

    /// Zeroes the key. `deinit` calls it.
    pub fn wipeKey(s: *State) void {
        if (s.signer) |*sg| std.crypto.secureZero(u8, &sg.key);
        s.signer = null;
    }

    fn openRuntime(s: *const State, app: *app_mod.App) !*io.Runtime {
        return openRuntimeAt(app, s.root);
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
        store.signer = s.signerFor(rt, false);
        try store.save(s.slot, bytes);
        s.last_key = key;
        s.written += 1;
        s.last_ms = @as(f32, @floatFromInt(sdl.SDL_GetTicksNS() - started)) / std.time.ns_per_ms;
        if (s.last_ms > slow_save_ms) hostlog.line(.info, "engine: the save took %.0f ms (slot %.*s)", .{ @as(f64, s.last_ms), @as(c_int, @intCast(s.slot.len)), s.slot.ptr });
    }

    /// A lifecycle save: skipped when nothing changed, and a failure is logged and kept in `last_error` rather than
    /// ending the run (the game goes on with the previous save on disk).
    fn auto(s: *State, ctx: *Ctx, why: [:0]const u8) void {
        if (!s.active(ctx)) return s.noteRefusal(ctx, why);
        s.write(ctx, true) catch |err| {
            s.last_error = err;
            hostlog.line(.warn, "engine: the %s save failed: %s", .{ why.ptr, hostlog.errorText(err).ptr });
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
            hostlog.line(.warn, "engine: the %s save is skipped: a tick, frame or event hook failed, so the World may be half-mutated", .{why.ptr});
        } else if (s.load_failed) |err| {
            if (s.refusal_logged & 2 != 0) return;
            s.refusal_logged |= 2;
            hostlog.line(.warn, "engine: the %s save is skipped: the save failed to load (%s); the game decides with clearLoadFailure", .{ why.ptr, hostlog.errorText(err).ptr });
        }
    }

    /// The quit save, called by `Loop.teardown` before the game's `quit` and before any plugin is torn down.
    pub fn quitSave(s: *State, ctx: *Ctx) void {
        if (s.on_quit) s.auto(ctx, "quit");
    }
};

/// The runtime over the saves root: `root`, or the per-user data directory (`SDL_GetPrefPath(org, app name)`) when null. It
/// uses the process's own Io, like the host's other file code, so no thread pool is made per call.
pub fn openRuntimeAt(app: *app_mod.App, root: ?[]const u8) !*io.Runtime {
    const process_io = std.Io.Threaded.global_single_threaded.io();
    if (root) |r| return io.Runtime.createWithIo(app.gpa, process_io, r, .{});
    const pref = sdl.SDL_GetPrefPath(app.org.ptr, app.app_name.ptr) orelse return error.NoPrefPath;
    defer sdl.SDL_free(pref);
    return io.Runtime.createWithIo(app.gpa, process_io, std.mem.span(pref), .{});
}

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

/// Failed `adopt` runs after which the key is stored anyway. A file `adopt` can never read or write would otherwise stop the
/// key from ever being stored. The files it could not sign load as `suspect`, which blocks nothing.
const max_adopt_failures = 2;
const adopt_tries_file = save.store.default_dir ++ "/adopt-tries";

/// The key is stored only after `adopt` finished. When it failed, the count of failed launches is kept in a marker file in
/// the saves directory (a decimal number: not a save, and `adopt` never looks at it); the key is stored with the
/// `max_adopt_failures`th failure. A failed key store is not retried: the next launch repeats it all.
fn finishAdopt(rt: *io.Runtime, creds: *credentials.Credentials, key: *const [credentials.save_key_len]u8, adopted: anyerror!void) void {
    if (adopted) |_| {} else |err| {
        const tries = failedAdopts(rt) +| 1;
        hostlog.line(.warn, "engine: signing the existing saves failed (%s), failed launch %u of %u", .{ hostlog.errorText(err).ptr, @as(c_uint, tries), @as(c_uint, max_adopt_failures) });
        if (tries < max_adopt_failures) {
            var buf: [12]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{tries}) catch return;
            rt.writeFileAtomic(adopt_tries_file, text) catch {};
            return;
        }
    }
    if (creds.storeSaveKey(key)) rt.deleteFile(adopt_tries_file) catch {};
}

fn failedAdopts(rt: *io.Runtime) u8 {
    const raw = rt.readFile(adopt_tries_file) catch return 0;
    defer rt.gpa.free(raw);
    return std.fmt.parseInt(u8, std.mem.trim(u8, raw, " \n"), 10) catch 0;
}

/// Wipes the signing key from memory.
pub fn deinit(s: *State, _: *Ctx) void {
    s.wipeKey();
}

pub fn after_event(s: *State, ctx: *Ctx, ev: host.app.Event) !void {
    switch (ev) {
        .background => if (s.on_background) s.auto(ctx, "background"),
        .terminating => if (s.on_terminating) s.auto(ctx, "terminating"),
        else => {},
    }
}

// ---- signing tests ---------------------------------------------------------------------------------------------

const testing = std.testing;

const SignFixture = struct {
    tmp: testing.TmpDir,
    rt: *io.Runtime,
    mem: credentials.Memory = .{},

    fn init(f: *SignFixture) !void {
        f.* = .{ .tmp = testing.tmpDir(.{}), .rt = undefined };
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try f.tmp.dir.realPath(testing.io, &buf);
        f.rt = try io.Runtime.create(testing.allocator, buf[0..n], .{});
    }

    fn deinit(f: *SignFixture) void {
        f.rt.destroy();
        f.tmp.cleanup();
    }

    fn state(f: *SignFixture) State {
        return .{ .sign = true, .key_backend = .{ .memory = &f.mem } };
    }

    /// A v1 save of slot `run` holding `n`, as a build without signing wrote it.
    fn writePlain(f: *SignFixture, n: u32) !void {
        var doc = save.Doc.init(testing.allocator);
        defer doc.deinit();
        var text: [32]u8 = undefined;
        try doc.putText("counter", 1, try std.fmt.bufPrint(&text, "{{\"n\":{d}}}", .{n}));
        var store = save.Store.init(f.rt, save.store.default_dir);
        defer store.deinit();
        try store.saveDoc("run", &doc);
    }

    fn trust(f: *SignFixture, s: *State) !save.Trust {
        var store = save.Store.init(f.rt, save.store.default_dir);
        defer store.deinit();
        store.signer = s.signerFor(f.rt, true);
        var l = try store.loadDoc("run");
        defer l.doc.deinit();
        return l.trust;
    }

    fn fileIsSigned(f: *SignFixture) !bool {
        const raw = try f.rt.readFile("saves/run.json");
        defer f.rt.gpa.free(raw);
        return save.sign.isSigned(raw);
    }
};

test "engine saves signing: the first launch makes a key, signs the saves already there, stores the key last" {
    var f: SignFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writePlain(4);

    var s1 = f.state();
    defer s1.wipeKey();
    try testing.expectEqual(save.Trust.first_seen, try f.trust(&s1));
    try testing.expect(s1.signer.?.fresh);
    try testing.expect(f.mem.key != null);
    try testing.expect(try f.fileIsSigned());
    try testing.expect(!f.rt.fileExists("saves/adopt-tries"));

    var s2 = f.state(); // the next launch
    defer s2.wipeKey();
    try testing.expectEqual(save.Trust.verified, try f.trust(&s2));
    try testing.expect(!s2.signer.?.fresh);

    try f.writePlain(5); // a v1 file after a key exists is an edit
    try testing.expectEqual(save.Trust.suspect, try f.trust(&s2));
}

test "engine saves signing: off by default, and never a key while the store cannot be read" {
    var f: SignFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writePlain(1);

    var off: State = .{ .key_backend = .{ .memory = &f.mem } };
    try testing.expectEqual(save.Trust.unchecked, try f.trust(&off));
    try testing.expect(f.mem.key == null);

    var s = f.state();
    defer s.wipeKey();
    f.mem.fail_key_loads = 1;
    try testing.expectEqual(save.Trust.unchecked, try f.trust(&s));
    try testing.expect(f.mem.key == null);
    try testing.expect(s.signer == null);
    try testing.expect(!try f.fileIsSigned());
}

test "engine saves signing: a key that could not be stored costs nothing, the next launch signs again" {
    var f: SignFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writePlain(8);

    var s1 = f.state();
    defer s1.wipeKey();
    f.mem.fail_key_stores = 1;
    try testing.expectEqual(save.Trust.first_seen, try f.trust(&s1));
    try testing.expect(f.mem.key == null);

    var s2 = f.state();
    defer s2.wipeKey();
    try testing.expectEqual(save.Trust.first_seen, try f.trust(&s2));
    try testing.expect(f.mem.key != null);
    var s3 = f.state();
    defer s3.wipeKey();
    try testing.expectEqual(save.Trust.verified, try f.trust(&s3));
}

test "engine saves signing: after two launches that could not sign every file the key is stored anyway" {
    var f: SignFixture = undefined;
    try f.init();
    defer f.deinit();
    var creds = credentials.Credentials.init(.{ .memory = &f.mem });
    const key: [credentials.save_key_len]u8 = @splat(9);

    finishAdopt(f.rt, &creds, &key, error.IoError);
    try testing.expect(f.mem.key == null);
    try testing.expectEqual(@as(u8, 1), failedAdopts(f.rt));

    finishAdopt(f.rt, &creds, &key, error.IoError);
    try testing.expectEqualSlices(u8, &key, &f.mem.key.?);
    try testing.expect(!f.rt.fileExists(adopt_tries_file));

    f.mem.key = null;
    finishAdopt(f.rt, &creds, &key, {});
    try testing.expect(f.mem.key != null);
}

test "engine saves signing: a save never makes a key or signs old files, load does" {
    var f: SignFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.writePlain(2);

    var s = f.state();
    defer s.wipeKey();
    try testing.expect(s.signerFor(f.rt, false) == null);
    try testing.expect(f.mem.key == null);
    try testing.expect(!try f.fileIsSigned());

    try testing.expect(s.signerFor(f.rt, true) != null);
    try testing.expect(f.mem.key != null);
    try testing.expect(try f.fileIsSigned());

    var s2 = f.state(); // the next launch: a save uses the stored key
    defer s2.wipeKey();
    try testing.expect(s2.signerFor(f.rt, false) != null);
}
