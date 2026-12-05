//! Asset hot reload for SDL hosts (docs/assets.md "Hot reload (A3)", docs/host.md "Asset hot reload"). A desktop watcher
//! reruns the incremental `gk-asset-bake` when a source file changes; a device is sent a changed pack with `gk-ctl push`.
//! Either way the new pack is diffed against the loaded one by id and content hash, and only the assets that changed are
//! reloaded: textures and sprite sheets in place (same handle), audio clips and music, and blob assets (config, loc,
//! sprite sets) as slots the game reads.
//!
//! Compiled in only when the host is built with `-Dasset-hot-reload` (default on for Debug, off otherwise). Guard the use
//! with `if (comptime host.asset_reload.enabled)`; naming `Reload` in a build without the option is a compile error.
//!
//! Threading and lifetime (all on the game thread, in `tick`, outside the frame's compose window):
//! - A reload applies at most once per `tick`, and never while a texture swap of the previous one is still landing.
//! - A texture or sprite sheet swaps at the next frame boundary (`Drawer.adoptReload`); it draws the old pixels until then.
//! - A blob slot (`watchBlob`) is re-pointed at the new pack on every reload, changed or not. The pack it was read from is
//!   kept for one more reload, so a view read this frame is valid through the next reload; re-read slots each frame.
//! - A reload that fails (bake error, bad pack, a blob that no longer loads, a watched asset gone) changes nothing: the
//!   old assets keep running and `diagnostic()` says why.
const std = @import("std");
const Io = std.Io;
const gk_assets = @import("gk_assets");
const host = @import("../root.zig");
const drawer_mod = @import("gpu/drawer.zig");
const dev = @import("gpu/device.zig");
const asset_pack = @import("asset_pack.zig");
const audio = @import("audio.zig");
const agent_mod = @import("agent/agent.zig");
const ui_reload = @import("ui_reload.zig");
const profiler = @import("profiler.zig");

pub const enabled = @import("host_options").asset_hot_reload;

pub const Id = gk_assets.Id;

pub const Reload = if (enabled) Impl else @compileError("Asset hot reload is disabled; build the host with -Dasset-hot-reload=true (the default for Debug)");

/// What a reload did, valid during `Options.on_reload` only.
pub const Report = struct {
    generation: u32,
    /// Every id that differs between the old and the new pack.
    changes: []const gk_assets.Change,
    /// Watched assets that were reloaded, and ones whose reload failed or is retrying.
    reloaded: u32,
    failed: u32,
};

pub const Callback = *const fn (userdata: ?*anyopaque, report: *const Report) void;

pub const Options = struct {
    io: Io,
    /// The asset root `gk-asset-bake` bakes. Null: no watcher and no bake; packs arrive by `push` or `reloadPack`.
    source: ?[]const u8 = null,
    /// The `gk-asset-bake` executable (or a game's own baker); needed with `source`.
    baker: ?[]const u8 = null,
    /// The `ui-bake` executable, for roots with `*.ui` folders.
    ui_bake: ?[]const u8 = null,
    /// The bake's output folder, where `<pack>.gkpack` is written; needed with `source`.
    out: ?[]const u8 = null,
    /// The incremental cache folder (`--cache`); default is the baker's own (`OUT/.asset-cache`).
    cache: ?[]const u8 = null,
    /// The seal key of a pack with sealed entries (docs/assets.md "Sealing"): every pack the watcher reads, baked, pushed or
    /// `initial`, is verified and unsealed in place with it. The watcher keeps its own copy until `deinit`, which wipes it;
    /// wipe yours. Null: a pack with sealed entries is an error. A key needs `expect_sealed` (`init` fails without it).
    key: ?*const gk_assets.Key = null,
    /// The entry ids the bake sealed (`assets.sealed.<pack>`). Every pack the watcher takes, `initial` and
    /// `initial_unsealed` included, must hold all of them as sealed entries: a missing one is `NotFound`, a plain one is
    /// `NotSealed` (a forged pack). The slice must outlive the watcher, and it must not be empty when `key` is set.
    expect_sealed: []const Id = &.{},
    /// The key file the baker needs (`--seal-key`) when the asset root seals assets and the watcher runs it.
    seal_key_file: ?[]const u8 = null,
    /// The pack name: `<pack>.gkpack` in `out`, and the file name a `push` must announce.
    pack: []const u8 = "main",
    /// The pack to start from instead of reading `out/<pack>.gkpack` (copied). Needed without `source`. These are bytes as
    /// a file has them, so they come from outside however you got them: they are checked and unsealed like a file, and a
    /// pack that carries the unsealed marker is refused (`BadSealedPayload`).
    initial: ?[]const u8 = null,
    /// Instead of `initial`: a pack this process already unsealed (`asset_pack.Pack.view` from `openKeyed`, or the `Pack`
    /// `unseal` was called on). Its bytes are copied and used as they are, without the key. A pack that has sealed entries
    /// and is not unsealed is `NotUnsealed`.
    initial_unsealed: ?gk_assets.Pack = null,
    drawer: ?*drawer_mod.Drawer = null,
    mixer: ?*audio.Mixer = null,
    /// Seconds between looks at the source folder.
    poll_seconds: f32 = 1,
    /// Crossfade of a reloaded music stream. The old stream keeps its slot until the fade ends, and a reload needs a free
    /// slot (it retries each tick), so keep it short against how often a game reloads music.
    music_fade: f32 = 0.25,
    on_reload: ?Callback = null,
    userdata: ?*anyopaque = null,
};

pub const Outcome = struct {
    /// A reload of the assets landed in this call.
    reloaded: bool = false,
    /// A reload was tried and failed in this call (`diagnostic()` has the text).
    failed: bool = false,
    /// What the attached UI reload did (null without `attachUi`).
    ui: ?ui_reload.Outcome = null,
};

/// A texture the reloader keeps current. The handle never changes; read the rest each frame.
pub const TextureSlot = struct {
    texture: asset_pack.Texture,
    pending: ?asset_pack.Texture = null,
    base_generation: u32 = 0,
};

pub const MusicSlot = struct {
    /// The stream to use now: a reload crossfades into a new stream, so read this each time.
    stream: audio.StreamId,
    loop_start: ?u32 = null,
};

pub fn SheetSlot(comptime Set: type) type {
    return struct {
        sheet: drawer_mod.SpriteSheet,
        set: Set,
        astc: bool,
        options: drawer_mod.TextureOptions,
        staged_set: Set = undefined,
        staged_sheet: ?drawer_mod.SpriteSheet = null,
        base_generation: u32 = 0,
        landing: bool = false,
    };
}

const Impl = struct {
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    /// A copy of `Options.key`, wiped by `deinit`.
    key: ?gk_assets.Key = null,
    owned: std.ArrayList([]u8) = .empty,
    current: ?PackBuf = null,
    previous: ?PackBuf = null,
    entries: std.ArrayList(Entry) = .empty,
    /// Counts the reloads that landed.
    generation: u32 = 0,
    failures: u32 = 0,
    fingerprint: u64 = 0,
    timer: f32 = 0,
    last_error: ?[]u8 = null,
    ui: UiPtr = null,
    queued: ?PackBuf = null,
    force_poll: bool = false,
    /// Folders of the source tree the poll ignores: the bake's output and cache when they sit inside it (else every
    /// bake would change the fingerprint and the watcher would bake once a second for ever).
    skip: [2]?[]const u8 = .{ null, null },
    /// The directory walk's scratch memory, kept between polls so a poll allocates nothing after the first.
    walk_arena: ?*std.heap.ArenaAllocator = null,
    agent: ?*agent_mod.Agent = null,
    upload: ?Upload = null,
    uploads_done: u32 = 0,

    const UiReload = if (ui_reload.enabled) ui_reload.Reload else void;
    const UiPtr = ?*UiReload;

    const PackBuf = struct {
        bytes: []align(gk_assets.alignment) u8,
        view: gk_assets.Pack,

        fn free(p: PackBuf, gpa: std.mem.Allocator) void {
            gpa.free(p.bytes);
        }
    };

    const Upload = struct {
        bytes: []align(gk_assets.alignment) u8,
        received: usize = 0,
    };

    const Entry = struct {
        id: Id,
        kind: gk_assets.Kind,
        what: What,
        changed: bool = false,
        retry: bool = false,

        const What = union(enum) {
            texture: *TextureSlot,
            sheet: ErasedSheet,
            blob: ErasedBlob,
            clip: audio.ClipId,
            music: *MusicSlot,
        };
    };

    const ErasedBlob = struct {
        slot: *anyopaque,
        tmp: *anyopaque,
        load: *const fn (tmp: *anyopaque, bytes: []const u8) anyerror!void,
        commit: *const fn (slot: *anyopaque, tmp: *anyopaque) void,
        destroy: *const fn (gpa: std.mem.Allocator, slot: *anyopaque, tmp: *anyopaque) void,
    };

    const ErasedSheet = struct {
        slot: *anyopaque,
        /// Loads the set from `view` and, when `changed`, the new sheet. Nothing is visible until `commit`.
        stage: *const fn (slot: *anyopaque, d: *drawer_mod.Drawer, view: gk_assets.Pack, id: Id, changed: bool) anyerror!void,
        abort: *const fn (slot: *anyopaque, d: *drawer_mod.Drawer) void,
        commit: *const fn (slot: *anyopaque, d: *drawer_mod.Drawer) void,
        /// Called each tick while landing; returns true once the swap landed or failed.
        landed: *const fn (slot: *anyopaque, d: *drawer_mod.Drawer) bool,
        destroy: *const fn (gpa: std.mem.Allocator, slot: *anyopaque) void,
    };

    // --- life -----------------------------------------------------------------------------------------------------

    /// Bakes the source folder once (when `source` is set), reads the pack and starts empty of watches: register assets
    /// with the `watch*` functions, which load them from the pack. A failed first bake returns `error.BakeFailed` after
    /// printing its diagnostics.
    pub fn init(gpa: std.mem.Allocator, options: Options) !Impl {
        var r: Impl = .{ .gpa = gpa, .io = options.io, .opts = options };
        errdefer r.deinit();
        if (options.source != null and (options.baker == null or options.out == null)) return error.MissingBaker;
        r.opts.source = try r.own(options.source);
        r.opts.baker = try r.own(options.baker);
        r.opts.ui_bake = try r.own(options.ui_bake);
        r.opts.out = try r.own(options.out);
        r.opts.cache = try r.own(options.cache);
        r.opts.seal_key_file = try r.own(options.seal_key_file);
        r.opts.key = null;
        r.opts.initial_unsealed = null;
        if (options.key != null and options.expect_sealed.len == 0) return error.ExpectSealedMissing;
        if (options.initial != null and options.initial_unsealed != null) return error.AmbiguousInitial;
        if (options.key) |key| r.key = key.*;
        r.opts.pack = try r.own(options.pack) orelse unreachable;
        if (r.opts.source != null) {
            r.skip = .{ try r.insideSource(r.opts.out), try r.insideSource(r.opts.cache) };
            // On the heap: an arena must not move once it has handed out memory, and `init` returns `Impl` by value.
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            r.walk_arena = arena;
        }
        // The fingerprint comes first: an edit during the first bake is then seen by the first poll.
        if (r.opts.source != null) r.fingerprint = r.sourceFingerprint() catch 0;
        if (options.initial_unsealed) |view| {
            r.current = try r.copyUnsealed(view);
        } else if (options.initial) |bytes| {
            r.current = try r.copyPack(bytes);
        } else {
            if (r.opts.source != null) try r.bake();
            r.current = try r.readPackFile();
        }
        return r;
    }

    pub fn deinit(r: *Impl) void {
        // The agent may outlive the reloader (it is torn down after): it must not call back into freed memory.
        // Only its own sink: a later reloader may have replaced it.
        if (r.agent) |a| if (a.push_sink) |sink| if (sink.userdata == @as(?*anyopaque, r)) a.setPushSink(null);
        r.agent = null;
        if (r.upload) |u| r.gpa.free(u.bytes);
        r.upload = null;
        if (r.queued) |q| q.free(r.gpa);
        if (r.walk_arena) |a| {
            a.deinit();
            r.gpa.destroy(a);
        }
        for (r.entries.items) |e| switch (e.what) {
            .texture => |s| r.gpa.destroy(s),
            .music => |s| r.gpa.destroy(s),
            .sheet => |s| s.destroy(r.gpa, s.slot),
            .blob => |b| b.destroy(r.gpa, b.slot, b.tmp),
            .clip => {},
        };
        r.entries.deinit(r.gpa);
        if (r.current) |p| p.free(r.gpa);
        if (r.previous) |p| p.free(r.gpa);
        if (r.key) |*key| std.crypto.secureZero(u8, key);
        if (r.last_error) |e| r.gpa.free(e);
        for (r.owned.items) |s| r.gpa.free(s);
        r.owned.deinit(r.gpa);
    }

    fn own(r: *Impl, text: ?[]const u8) !?[]const u8 {
        const t = text orelse return null;
        const copy = try r.gpa.dupe(u8, t);
        errdefer r.gpa.free(copy);
        try r.owned.append(r.gpa, copy);
        return copy;
    }

    /// `path` relative to the source folder when it lies inside it, else null. Both are resolved against the working
    /// directory (so a relative and an absolute spelling of the same place agree), compared component-wise, and the
    /// result uses the native separator.
    fn insideSource(r: *Impl, path: ?[]const u8) !?[]const u8 {
        const p = path orelse return null;
        const cwd = try std.process.currentPathAlloc(r.io, r.gpa);
        defer r.gpa.free(cwd);
        const src = try std.fs.path.resolveAlloc(r.gpa, &.{ cwd, r.opts.source.? });
        defer r.gpa.free(src);
        const full = try std.fs.path.resolveAlloc(r.gpa, &.{ cwd, p });
        defer r.gpa.free(full);
        return insidePath(r, src, full);
    }

    fn insidePath(r: *Impl, src: []const u8, full: []const u8) !?[]const u8 {
        var a = std.fs.path.componentIterator(src);
        var b = std.fs.path.componentIterator(full);
        while (a.next()) |part| {
            const other = b.next() orelse return null;
            if (!std.mem.eql(u8, part.name, other.name)) return null;
        }
        const rest = b.next() orelse return null; // the source folder itself is not "inside"
        return try r.own(full[rest.path.len - rest.name.len ..]);
    }

    fn isSkipped(r: *const Impl, path: []const u8) bool {
        for (r.skip) |maybe| {
            const prefix = maybe orelse continue;
            if (std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/')) return true;
        }
        return false;
    }

    fn copyPack(r: *Impl, bytes: []const u8) !PackBuf {
        const copy = try r.gpa.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), bytes.len);
        errdefer r.gpa.free(copy);
        @memcpy(copy, bytes);
        return .{ .bytes = copy, .view = try r.parsePack(copy) };
    }

    /// Copies a pack this process unsealed. The proof is the `unsealed` flag of the `Pack` value the caller holds, which
    /// only `unseal` sets: the copied bytes are never trusted for it. The expected-sealed list still applies.
    fn copyUnsealed(r: *Impl, source: gk_assets.Pack) !PackBuf {
        if (source.has_sealed and !source.unsealed) return error.NotUnsealed;
        const copy = try r.gpa.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), source.bytes.len);
        errdefer r.gpa.free(copy);
        @memcpy(copy, source.bytes);
        const view = try gk_assets.Pack.parseTrusted(copy);
        // The proof is the caller's `Pack` value: marked bytes behind a `has_sealed = false` value are not a pack we unsealed.
        if (view.unsealed != source.unsealed or view.has_sealed != source.has_sealed) return error.NotUnsealed;
        try view.expectSealed(r.opts.expect_sealed);
        return .{ .bytes = copy, .view = view };
    }

    fn packPath(r: *Impl, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}.gkpack", .{ r.opts.out.?, r.opts.pack });
    }

    fn readPackFile(r: *Impl) !PackBuf {
        const zone = profiler.zone("host.assets.reload.read_pack");
        defer zone.end();
        var buf: [1024]u8 = undefined;
        const path = try r.packPath(&buf);
        const file = try Io.Dir.cwd().openFile(r.io, path, .{});
        defer file.close(r.io);
        const len = std.math.cast(usize, try file.length(r.io)) orelse return error.TooLarge;
        const bytes = try r.gpa.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), len);
        errdefer r.gpa.free(bytes);
        if (try file.readPositionalAll(r.io, bytes, 0) != len) return error.ShortRead;
        return .{ .bytes = bytes, .view = try r.parsePack(bytes) };
    }

    /// Parses `bytes` (the pack's own memory), which always come from outside: a file, a push, `reloadPack` or `initial`.
    /// The pack must hold the entries of `Options.expect_sealed` as sealed, its sealed entries are checked against their
    /// content hashes and unsealed in place with `Options.key`, and without a key that is `error.SealKeyMissing`. A pack
    /// that carries the unsealed marker is refused by `parse` (`BadSealedPayload`): a file cannot fake one.
    fn parsePack(r: *const Impl, bytes: []align(gk_assets.alignment) u8) !gk_assets.Pack {
        var view = try gk_assets.Pack.parse(bytes);
        try view.expectSealed(r.opts.expect_sealed);
        if (view.has_sealed) {
            const key = if (r.key) |*k| k else return error.SealKeyMissing;
            try view.verify();
            try view.unseal(bytes, key);
        }
        return view;
    }

    /// Hooks UI reloading into the same watcher: `tick` ticks it too.
    pub fn attachUi(r: *Impl, ui: *UiReload) void {
        r.ui = ui;
    }

    /// Makes `get assets` and live `push` work (agent control). `name` of the query is "assets".
    pub fn attachAgent(r: *Impl, a: *agent_mod.Agent) !void {
        try a.registerQuery("assets", r, queryAssets);
        r.agent = a;
        a.setPushSink(.{ .userdata = r, .begin = pushBegin, .chunk = pushChunk, .end = pushEnd, .abort = pushAbort });
    }

    /// Text of the last failed reload, or null. Cleared by the next reload that lands.
    pub fn diagnostic(r: *const Impl) ?[]const u8 {
        return r.last_error;
    }

    pub fn viewOfCurrent(r: *const Impl) ?gk_assets.Pack {
        return if (r.current) |c| c.view else null;
    }

    // --- registering assets ------------------------------------------------------------------------------------------

    fn requireView(r: *Impl) !gk_assets.Pack {
        return (r.current orelse return error.NoPack).view;
    }

    /// Loads texture `id` (as a reloadable token) and keeps it current. The slot is stable until `deinit`.
    pub fn watchTexture(r: *Impl, id: Id) !*TextureSlot {
        const d = r.opts.drawer orelse return error.NoDrawer;
        const view = try r.requireView();
        const slot = try r.gpa.create(TextureSlot);
        errdefer r.gpa.destroy(slot);
        slot.* = .{ .texture = try asset_pack.loadTextureFrom(view, d, id, true) };
        errdefer d.releaseTexture(slot.texture.texture);
        try r.entries.append(r.gpa, .{ .id = id, .kind = .texture, .what = .{ .texture = slot } });
        return slot;
    }

    /// Loads sprite set `id` (type `Set`, `gk_anim.SpriteSet` or any type with `load(bytes)`, `regions` and `pages`) and its
    /// sheet, and keeps both current. The new regions and the new set become visible together, one frame after the
    /// texture swap was submitted.
    pub fn watchSpriteSheet(r: *Impl, comptime Set: type, id: Id, astc: bool, options: drawer_mod.TextureOptions) !*SheetSlot(Set) {
        const d = r.opts.drawer orelse return error.NoDrawer;
        const view = try r.requireView();
        const Slot = SheetSlot(Set);
        const asset = try view.get(id, .sprite_set);
        var opts = options;
        opts.reloadable = true;
        const set = try Set.load(asset.payload);
        var pages_buf: [32][]const u8 = undefined;
        const pages = try asset_pack.spritePagesFrom(view, id, astc, &pages_buf);
        const slot = try r.gpa.create(Slot);
        errdefer r.gpa.destroy(slot);
        slot.* = .{ .sheet = try d.loadSpriteSheet(set, pages, opts), .set = set, .astc = astc, .options = opts };
        errdefer d.releaseSpriteSheet(slot.sheet);
        try r.entries.append(r.gpa, .{ .id = id, .kind = .sprite_set, .what = .{ .sheet = SheetOps(Set).erased(slot) } });
        return slot;
    }

    /// Keeps `slot.*` equal to `T.load` of asset `id` (of `kind`: loc_blob for a locale, config_constants, config_table,
    /// sprite_set...), re-pointed at the newest pack on every reload. The value is returned as a stable pointer.
    pub fn watchBlob(r: *Impl, comptime T: type, id: Id, kind: gk_assets.Kind) !*T {
        const view = try r.requireView();
        const asset = try view.get(id, kind);
        const slot = try r.gpa.create(T);
        errdefer r.gpa.destroy(slot);
        slot.* = try T.load(asset.payload);
        const tmp = try r.gpa.create(T);
        errdefer r.gpa.destroy(tmp);
        try r.entries.append(r.gpa, .{ .id = id, .kind = kind, .what = .{ .blob = BlobOps(T).erased(slot, tmp) } });
        return slot;
    }

    /// Decodes audio asset `id` (Ogg or WAV) into a mixer clip and keeps it current. A reload replaces the PCM for
    /// future plays and swaps it under voices that are playing, with a short crossfade and at the same position; a voice
    /// past the end of a shorter clip finishes.
    pub fn watchClip(r: *Impl, id: Id, options: audio.ClipOptions) !audio.ClipId {
        const m = r.opts.mixer orelse return error.NoMixer;
        const view = try r.requireView();
        const asset = try view.get(id, .audio);
        const clip = if (isWav(asset.payload)) try m.loadWav(asset.payload, options) else try m.loadOgg(asset.payload, options);
        try r.entries.append(r.gpa, .{ .id = id, .kind = .audio, .what = .{ .clip = clip } });
        return clip;
    }

    /// Opens audio asset `id` (Ogg) as a stream (copied, so it never depends on the pack) and keeps it current. A
    /// reload crossfades into the new file at the same source frame; read `slot.stream` for the live id. Starting it is
    /// the game's job (`mixer.playStream(slot.stream, ...)`).
    pub fn watchMusic(r: *Impl, id: Id, options: audio.StreamOptions) !*MusicSlot {
        const m = r.opts.mixer orelse return error.NoMixer;
        const view = try r.requireView();
        const asset = try view.get(id, .audio);
        var opts = options;
        opts.copy = true;
        const slot = try r.gpa.create(MusicSlot);
        errdefer r.gpa.destroy(slot);
        slot.* = .{ .stream = try m.openStream(asset.payload, opts), .loop_start = if (options.loop) options.loop_start else null };
        try r.entries.append(r.gpa, .{ .id = id, .kind = .audio, .what = .{ .music = slot } });
        return slot;
    }

    fn isWav(bytes: []const u8) bool {
        return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "RIFF");
    }

    // --- the per-frame step ------------------------------------------------------------------------------------------

    /// Call from the game's `tick` (before it reads slots), outside the compose window, with its `dt` in seconds.
    pub fn tick(r: *Impl, dt: f32) Outcome {
        std.debug.assert(!dev.Guard.composing());
        const zone = profiler.zone("host.assets.reload.tick");
        defer zone.end();
        var out: Outcome = .{};
        if (r.opts.mixer) |m| _ = m.reclaimClips();
        const busy = r.stepLanding();
        r.retries();
        if (comptime ui_reload.enabled) if (r.ui) |u| {
            out.ui = u.tick(dt);
        };
        if (busy) return out;
        if (r.queued) |q| {
            r.queued = null;
            out.reloaded = r.adopt(q);
            out.failed = !out.reloaded and r.last_error != null;
        } else if (r.opts.source != null) {
            r.timer += dt;
            if (r.timer >= r.opts.poll_seconds or r.force_poll) {
                r.timer = 0;
                const forced = r.force_poll;
                r.force_poll = false;
                const fp = r.sourceFingerprint() catch r.fingerprint;
                if (fp != r.fingerprint or forced) {
                    r.fingerprint = fp;
                    out.reloaded = r.bakeAndAdopt();
                    out.failed = !out.reloaded and r.last_error != null;
                }
            }
        }
        return out;
    }

    /// Queues a reload from `bytes` (a pack made elsewhere; the bytes are copied) for the next `tick`, like a push: it
    /// never applies directly, so it cannot overlap a sprite sheet that is still landing or a second reload in the same
    /// tick. A pack queued over an unapplied one replaces it. Returns false when the copy failed (see `diagnostic()`).
    pub fn reloadPack(r: *Impl, bytes: []const u8) bool {
        const copy = r.copyPack(bytes) catch |err| return r.fail("pack: {s}", .{@errorName(err)});
        if (r.queued) |old| old.free(r.gpa);
        r.queued = copy;
        return true;
    }

    /// Makes the next `tick` check the sources and bake, ignoring the poll timer. Returns false without a source.
    pub fn reloadNow(r: *Impl) bool {
        if (r.opts.source == null) return false;
        r.force_poll = true;
        return true;
    }

    fn stepLanding(r: *Impl) bool {
        const d = r.opts.drawer orelse return false;
        var any = false;
        for (r.entries.items) |*e| switch (e.what) {
            .texture => |s| if (s.pending) |p| {
                if (d.reloadPending(s.texture.texture)) {
                    any = true;
                    continue;
                }
                if (d.textureGeneration(s.texture.texture) != s.base_generation) {
                    const info = d.textureInfo(s.texture.texture);
                    s.texture.texture = info;
                    s.texture.filter = p.filter;
                    s.texture.premultiplied = p.premultiplied;
                    s.texture.width = std.math.cast(u16, info.width) orelse 0;
                    s.texture.height = std.math.cast(u16, info.height) orelse 0;
                } else r.failures += 1;
                s.pending = null;
            },
            .sheet => |s| if (!s.landed(s.slot, d)) {
                any = true;
            },
            else => {},
        };
        return any;
    }

    /// Clips and music whose command ring or stream table was full when they reloaded try again.
    fn retries(r: *Impl) void {
        const view = (r.current orelse return).view;
        for (r.entries.items) |*e| {
            if (!e.retry) continue;
            e.retry = false;
            const asset = view.findKind(e.id, .audio) orelse continue;
            _ = r.applyAudio(e, asset.payload);
        }
    }

    // --- bake and diff -----------------------------------------------------------------------------------------------

    fn bakeAndAdopt(r: *Impl) bool {
        {
            const zone = profiler.zone("host.assets.reload.bake");
            defer zone.end();
            r.bake() catch return false;
        }
        const pack = r.readPackFile() catch |err| return r.fail("cannot read the baked pack: {s}", .{@errorName(err)});
        // An unchanged bake rewrites nothing; a rewritten pack with the same bytes is not a reload either.
        if (r.current) |c| if (std.mem.eql(u8, c.bytes, pack.bytes)) {
            pack.free(r.gpa);
            return false;
        };
        return r.adopt(pack);
    }

    /// Runs the incremental baker. A failure keeps the old assets, stores `diagnostic()` and logs.
    fn bake(r: *Impl) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(r.gpa);
        argv.appendSlice(r.gpa, &.{ r.opts.baker.?, r.opts.source.?, r.opts.out.? }) catch return error.OutOfMemory;
        if (r.opts.cache) |c| argv.appendSlice(r.gpa, &.{ "--cache", c }) catch return error.OutOfMemory;
        if (r.opts.ui_bake) |u| argv.appendSlice(r.gpa, &.{ "--ui-bake", u }) catch return error.OutOfMemory;
        if (r.opts.seal_key_file) |f| argv.appendSlice(r.gpa, &.{ "--seal-key", f }) catch return error.OutOfMemory;
        const result = std.process.run(r.gpa, r.io, .{ .argv = argv.items }) catch |err| {
            _ = r.fail("cannot run the baker {s}: {s}", .{ r.opts.baker.?, @errorName(err) });
            return error.BakeFailed;
        };
        defer r.gpa.free(result.stdout);
        defer r.gpa.free(result.stderr);
        if (result.term == .exited and result.term.exited == 0) return;
        const text = std.mem.trim(u8, if (result.stderr.len != 0) result.stderr else result.stdout, " \r\n");
        _ = r.fail("bake failed, the previous assets keep running:\n{s}", .{text[0..@min(text.len, 2000)]});
        return error.BakeFailed;
    }

    fn fail(r: *Impl, comptime fmt: []const u8, args: anytype) bool {
        r.failures += 1;
        const text = std.fmt.allocPrint(r.gpa, fmt, args) catch return false;
        if (r.last_error) |old| r.gpa.free(old);
        r.last_error = text;
        std.log.scoped(.asset_reload).warn("{s}", .{text});
        return false;
    }

    /// Applies `next` (takes ownership: it is kept on success and freed otherwise). Returns whether a reload landed.
    fn adopt(r: *Impl, next: PackBuf) bool {
        const zone = profiler.zone("host.assets.reload.adopt");
        defer zone.end();
        var keep = false;
        defer if (!keep) next.free(r.gpa);
        if (!next.view.unsealed) next.view.verify() catch |err| return r.fail("the pack does not verify ({s}); the previous assets keep running", .{@errorName(err)});
        var changes: std.ArrayList(gk_assets.Change) = .empty;
        defer changes.deinit(r.gpa);
        gk_assets.diff(r.gpa, if (r.current) |c| c.view else null, next.view, &changes) catch return r.fail("out of memory", .{});
        if (changes.items.len == 0) return false;

        // Every watched asset must still be there, of the kind it was: a reload never leaves a slot without its data.
        for (r.entries.items) |*e| {
            if (next.view.findKind(e.id, e.kind) == null)
                return r.fail("asset {x} ({s}) is missing or changed kind in the new pack; the previous assets keep running", .{ e.id, @tagName(e.kind) });
            e.changed = isChanged(e, changes.items);
        }

        // Stage everything that can fail without showing anything.
        var staged: usize = 0;
        for (r.entries.items) |*e| {
            const asset = next.view.findKind(e.id, e.kind).?;
            switch (e.what) {
                .blob => |b| b.load(b.tmp, asset.payload) catch |err| {
                    r.abortStaged(staged);
                    return r.fail("asset {x} ({s}) does not load: {s}; the previous assets keep running", .{ e.id, @tagName(e.kind), @errorName(err) });
                },
                .sheet => |s| s.stage(s.slot, r.opts.drawer.?, next.view, e.id, e.changed) catch |err| {
                    r.abortStaged(staged);
                    return r.fail("sprite sheet {x} does not load: {s}; the previous assets keep running", .{ e.id, @errorName(err) });
                },
                else => {},
            }
            staged += 1;
        }

        // Commit. From here on nothing fails the reload as a whole; a watched asset that fails to commit leaves its own
        // diagnostic, so the previous one is cleared first.
        keep = true;
        if (r.last_error) |old| {
            r.gpa.free(old);
            r.last_error = null;
        }
        if (r.previous) |p| p.free(r.gpa);
        r.previous = r.current;
        r.current = next;
        var reloaded: u32 = 0;
        var failed: u32 = 0;
        for (r.entries.items) |*e| {
            const asset = next.view.findKind(e.id, e.kind).?;
            switch (e.what) {
                .blob => |b| {
                    b.commit(b.slot, b.tmp);
                    if (e.changed) reloaded += 1;
                },
                .sheet => |s| {
                    s.commit(s.slot, r.opts.drawer.?);
                    if (e.changed) reloaded += 1;
                },
                .texture => |s| if (e.changed) {
                    if (r.reloadTexture(s, e.id, next.view)) reloaded += 1 else failed += 1;
                },
                .clip, .music => if (e.changed) {
                    if (r.applyAudio(e, asset.payload)) reloaded += 1 else failed += 1;
                },
            }
        }
        r.generation += 1;
        std.log.scoped(.asset_reload).info("reload {d}: {d} ids changed, {d} watched assets reloaded, {d} failed", .{ r.generation, changes.items.len, reloaded, failed });
        if (r.opts.on_reload) |cb| cb(r.opts.userdata, &.{ .generation = r.generation, .changes = changes.items, .reloaded = reloaded, .failed = failed });
        return true;
    }

    fn abortStaged(r: *Impl, count: usize) void {
        for (r.entries.items[0..count]) |e| switch (e.what) {
            .sheet => |s| s.abort(s.slot, r.opts.drawer.?),
            else => {},
        };
    }

    fn isChanged(e: *const Entry, changes: []const gk_assets.Change) bool {
        for (changes) |c| {
            if (c.id == e.id) return true;
            if (e.kind == .sprite_set) {
                var i: u32 = 0;
                while (i < 64) : (i += 1) {
                    if (c.id == gk_assets.pageId(e.id, i, false) or c.id == gk_assets.pageId(e.id, i, true)) return true;
                }
            }
        }
        return false;
    }

    fn reloadTexture(r: *Impl, s: *TextureSlot, id: Id, view: gk_assets.Pack) bool {
        const d = r.opts.drawer.?;
        const fresh = asset_pack.loadTextureFrom(view, d, id, true) catch |err| {
            _ = r.fail("texture {x} does not load: {s}; the old one stays", .{ id, @errorName(err) });
            return false;
        };
        d.adoptReload(s.texture.texture, fresh.texture);
        s.pending = fresh;
        s.base_generation = d.textureGeneration(s.texture.texture);
        return true;
    }

    /// Hands an audio payload to the mixer. False when it failed to decode (`diagnostic()` says why) or must be retried
    /// at a later `tick` (the command ring or stream table was full).
    fn applyAudio(r: *Impl, e: *Entry, payload: []const u8) bool {
        const m = r.opts.mixer orelse return true;
        switch (e.what) {
            .clip => |clip| {
                // A full ring is known before the decode, which is the costly part.
                if (!m.commandsHaveRoom()) {
                    e.retry = true;
                    return false;
                }
                const queued = (if (isWav(payload)) m.reloadWav(clip, payload) else m.reloadOgg(clip, payload)) catch |err| {
                    _ = r.fail("clip {x} does not load: {s}; the old one stays", .{ e.id, @errorName(err) });
                    return false;
                };
                e.retry = !queued;
                return queued;
            },
            .music => |slot| {
                const next = m.reloadStream(slot.stream, payload, slot.loop_start, r.opts.music_fade) catch |err| switch (err) {
                    error.CommandsFull, error.StreamCapacity => {
                        e.retry = true;
                        return false;
                    },
                    else => {
                        _ = r.fail("music {x} does not load: {s}; the old one stays", .{ e.id, @errorName(err) });
                        return false;
                    },
                };
                if (next) |id| slot.stream = id;
                return true;
            },
            else => unreachable,
        }
    }

    // --- the source watcher ------------------------------------------------------------------------------------------

    /// A hash of every file's path, size and modification time under the source folder (dot files skipped). Cheap enough
    /// to run once a second; a change in it means "bake again", and the baker decides what really changed.
    fn sourceFingerprint(r: *Impl) !u64 {
        const zone = profiler.zone("host.assets.reload.fingerprint");
        defer zone.end();
        var dir = try Io.Dir.cwd().openDir(r.io, r.opts.source.?, .{ .iterate = true });
        defer dir.close(r.io);
        const arena = r.walk_arena.?;
        defer _ = arena.reset(.retain_capacity);
        var walker = try dir.walk(arena.allocator());
        defer walker.deinit();
        var sum: u64 = 0;
        while (try walker.next(r.io)) |e| {
            if (e.kind != .file and e.kind != .sym_link) continue;
            if (hasDotComponent(e.path) or r.isSkipped(e.path)) continue;
            const stat = dir.statFile(r.io, e.path, .{}) catch continue;
            var h = std.hash.Wyhash.init(0);
            h.update(e.path);
            h.update(std.mem.asBytes(&stat.size));
            h.update(std.mem.asBytes(&stat.mtime.nanoseconds));
            sum +%= h.final();
        }
        return sum;
    }

    fn hasDotComponent(path: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, path, "/\\");
        while (it.next()) |part| if (part.len != 0 and part[0] == '.') return true;
        return false;
    }

    // --- push --------------------------------------------------------------------------------------------------------

    fn pushBegin(userdata: ?*anyopaque, name: []const u8, size: u64) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        var want: [256]u8 = undefined;
        const expected = std.fmt.bufPrint(&want, "{s}.gkpack", .{r.opts.pack}) catch return error.NameTooLong;
        if (!std.mem.eql(u8, name, expected)) return error.WrongPack;
        pushAbort(userdata);
        const len = std.math.cast(usize, size) orelse return error.TooLarge;
        r.upload = .{ .bytes = try r.gpa.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), len) };
    }

    fn pushChunk(userdata: ?*anyopaque, offset: u64, bytes: []const u8) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        const up = &(r.upload orelse return error.NoUpload);
        if (offset != up.received) return error.OutOfOrder;
        if (up.received + bytes.len > up.bytes.len) return error.TooMuchData;
        @memcpy(up.bytes[up.received..][0..bytes.len], bytes);
        up.received += bytes.len;
    }

    fn pushEnd(userdata: ?*anyopaque, hash: ?u64, w: *Io.Writer) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        const up = r.upload orelse return error.NoUpload;
        r.upload = null;
        var keep = false;
        defer if (!keep) r.gpa.free(up.bytes);
        if (up.received != up.bytes.len) return error.Incomplete;
        if (hash) |h| if (std.hash.XxHash3.hash(0, up.bytes) != h) return error.HashMismatch;
        const view = try r.parsePack(up.bytes);
        if (!view.unsealed) try view.verify();
        if (r.queued) |old| old.free(r.gpa);
        r.queued = .{ .bytes = up.bytes, .view = view };
        keep = true;
        r.uploads_done += 1;
        try w.print("{{\"queued\":true,\"bytes\":{d},\"entries\":{d}}}", .{ up.bytes.len, view.count });
    }

    fn pushAbort(userdata: ?*anyopaque) void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        if (r.upload) |u| r.gpa.free(u.bytes);
        r.upload = null;
    }

    // --- the agent query ---------------------------------------------------------------------------------------------

    fn queryAssets(userdata: ?*anyopaque, w: *Io.Writer) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        try w.print("{{\"generation\":{d},\"failures\":{d},\"uploads\":{d},\"watched\":{d},\"entries\":{d}", .{
            r.generation, r.failures, r.uploads_done, r.entries.items.len, if (r.current) |c| c.view.count else 0,
        });
        try w.writeAll(",\"error\":");
        if (r.last_error) |e| try std.json.Stringify.encodeJsonString(e, .{}, w) else try w.writeAll("null");
        try w.print(",\"violations\":{d},\"textures_created\":{d}", .{ dev.counters.violations, dev.counters.textures_created });
        if (r.opts.drawer) |d| try w.print(",\"reload_failures\":{d}", .{d.reload_failures});
        try w.writeAll(",\"clips\":[");
        var first = true;
        for (r.entries.items) |e| switch (e.what) {
            .clip => |c| {
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("{{\"id\":\"{x}\",\"generation\":{d}}}", .{ e.id, if (r.opts.mixer) |m| m.clipGeneration(c) else 0 });
            },
            else => {},
        };
        try w.writeAll("]}");
    }
};

fn BlobOps(comptime T: type) type {
    return struct {
        fn load(tmp: *anyopaque, bytes: []const u8) anyerror!void {
            const t: *T = @ptrCast(@alignCast(tmp));
            t.* = try T.load(bytes);
        }
        fn commit(slot: *anyopaque, tmp: *anyopaque) void {
            const s: *T = @ptrCast(@alignCast(slot));
            const t: *T = @ptrCast(@alignCast(tmp));
            // A catalog's diagnostics settings (`setLogging`, `setLogBuffer` and what it already reported) belong to the
            // game, not to the blob: they carry over the reload.
            if (comptime @hasField(T, "log_state")) {
                const log_state = s.log_state;
                s.* = t.*;
                s.log_state = log_state;
            } else s.* = t.*;
        }
        fn destroy(gpa: std.mem.Allocator, slot: *anyopaque, tmp: *anyopaque) void {
            gpa.destroy(@as(*T, @ptrCast(@alignCast(slot))));
            gpa.destroy(@as(*T, @ptrCast(@alignCast(tmp))));
        }
        fn erased(slot: *T, tmp: *T) Impl.ErasedBlob {
            return .{ .slot = slot, .tmp = tmp, .load = load, .commit = commit, .destroy = destroy };
        }
    };
}

fn SheetOps(comptime Set: type) type {
    const Slot = SheetSlot(Set);
    return struct {
        fn cast(slot: *anyopaque) *Slot {
            return @ptrCast(@alignCast(slot));
        }

        fn stage(slot: *anyopaque, d: *drawer_mod.Drawer, view: gk_assets.Pack, id: Id, changed: bool) anyerror!void {
            const s = cast(slot);
            const asset = try view.get(id, .sprite_set);
            s.staged_set = try Set.load(asset.payload);
            s.staged_sheet = null;
            if (!changed) return;
            var pages_buf: [32][]const u8 = undefined;
            const pages = try asset_pack.spritePagesFrom(view, id, s.astc, &pages_buf);
            s.staged_sheet = try d.loadSpriteSheet(s.staged_set, pages, s.options);
        }

        fn abort(slot: *anyopaque, d: *drawer_mod.Drawer) void {
            const s = cast(slot);
            if (s.staged_sheet) |n| d.releaseSpriteSheet(n);
            s.staged_sheet = null;
        }

        fn commit(slot: *anyopaque, d: *drawer_mod.Drawer) void {
            const s = cast(slot);
            const next = s.staged_sheet orelse {
                // Unchanged pixels: only the set's views move to the new pack.
                s.set = s.staged_set;
                return;
            };
            d.adoptReload(s.sheet.texture, next.texture);
            s.base_generation = d.textureGeneration(s.sheet.texture);
            s.landing = true;
        }

        /// The new regions and set become visible together with the landed texture.
        fn landed(slot: *anyopaque, d: *drawer_mod.Drawer) bool {
            const s = cast(slot);
            if (!s.landing) return true;
            if (d.reloadPending(s.sheet.texture)) return false;
            const next = s.staged_sheet.?;
            s.staged_sheet = null;
            s.landing = false;
            if (d.textureGeneration(s.sheet.texture) != s.base_generation) {
                d.releaseRegions(s.sheet.regions);
                s.sheet.regions = next.regions;
                s.sheet.region_count = next.region_count;
                s.sheet.texture = d.textureInfo(s.sheet.texture);
            } else {
                d.releaseRegions(next.regions);
                std.log.scoped(.asset_reload).warn("a sprite sheet texture could not be created; the old pixels stay, its new set took effect", .{});
            }
            s.set = s.staged_set;
            return true;
        }

        fn destroy(gpa: std.mem.Allocator, slot: *anyopaque) void {
            gpa.destroy(cast(slot));
        }

        fn erased(slot: *Slot) Impl.ErasedSheet {
            return .{ .slot = slot, .stage = stage, .abort = abort, .commit = commit, .landed = landed, .destroy = destroy };
        }
    };
}

// --- tests (blob assets and the push path need no GPU or audio device) -------------------------------------------------

const testing = std.testing;

/// Queues `bytes` and runs one tick: whether a reload landed.
fn land(r: *Impl, bytes: []const u8) bool {
    if (!r.reloadPack(bytes)) return false;
    return r.tick(0).reloaded;
}

const Num = struct {
    value: u32,
    bytes: []const u8,
    fn load(bytes: []const u8) !Num {
        if (bytes.len != 4) return error.BadNum;
        return .{ .value = std.mem.readInt(u32, bytes[0..4], .little), .bytes = bytes };
    }
};

fn numPack(a: std.mem.Allocator, one: u32, two: u32, extra: ?[]const u8) ![]align(gk_assets.alignment) u8 {
    var b1: [4]u8 = undefined;
    var b2: [4]u8 = undefined;
    std.mem.writeInt(u32, &b1, one, .little);
    std.mem.writeInt(u32, &b2, two, .little);
    var entries: [3]gk_assets.NewEntry = .{
        .{ .id = gk_assets.idOfPath("one"), .kind = .config_constants, .payload = &b1 },
        .{ .id = gk_assets.idOfPath("two"), .kind = .config_constants, .payload = &b2 },
        .{ .id = gk_assets.idOfPath("raw"), .kind = .raw, .payload = extra orelse "x" },
    };
    return gk_assets.build(a, &entries);
}

test "a reload re-points every blob slot at the new pack, changed or not, and keeps one older pack alive" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer r.deinit();
    const one = try r.watchBlob(Num, gk_assets.idOfPath("one"), .config_constants);
    const two = try r.watchBlob(Num, gk_assets.idOfPath("two"), .config_constants);
    try testing.expectEqual(@as(u32, 1), one.value);

    const p1 = try numPack(a, 10, 2, null);
    defer a.free(p1);
    try testing.expect(land(&r, p1));
    try testing.expectEqual(@as(u32, 10), one.value);
    try testing.expectEqual(@as(u32, 2), two.value);
    try testing.expectEqual(@as(u32, 1), r.generation);
    // "two" did not change but now borrows the new pack: it survives the pack before it being freed.
    const new_bytes = r.current.?.bytes;
    try testing.expect(@intFromPtr(two.bytes.ptr) >= @intFromPtr(new_bytes.ptr) and @intFromPtr(two.bytes.ptr) < @intFromPtr(new_bytes.ptr) + new_bytes.len);

    // Identical packs are not a reload.
    try testing.expect(!land(&r, p1));
    try testing.expectEqual(@as(u32, 1), r.generation);

    const p2 = try numPack(a, 10, 20, null);
    defer a.free(p2);
    try testing.expect(land(&r, p2));
    try testing.expectEqual(@as(u32, 20), two.value);
    try testing.expectEqual(@as(u32, 2), r.generation);
}

test "a pack that breaks a watched asset changes nothing and says why" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer r.deinit();
    const one = try r.watchBlob(Num, gk_assets.idOfPath("one"), .config_constants);
    const two = try r.watchBlob(Num, gk_assets.idOfPath("two"), .config_constants);

    // "one" no longer loads (wrong length): neither slot moves, even though "two" is fine.
    var bad = [_]gk_assets.NewEntry{
        .{ .id = gk_assets.idOfPath("one"), .kind = .config_constants, .payload = "abc" },
        .{ .id = gk_assets.idOfPath("two"), .kind = .config_constants, .payload = &.{ 9, 0, 0, 0 } },
    };
    const pb = try gk_assets.build(a, &bad);
    defer a.free(pb);
    try testing.expect(!land(&r, pb));
    try testing.expectEqual(@as(u32, 1), one.value);
    try testing.expectEqual(@as(u32, 2), two.value);
    try testing.expectEqual(@as(u32, 0), r.generation);
    try testing.expect(r.diagnostic() != null);
    try testing.expect(std.mem.indexOf(u8, r.diagnostic().?, "BadNum") != null);

    // A watched asset that is missing is refused the same way.
    var gone = [_]gk_assets.NewEntry{.{ .id = gk_assets.idOfPath("one"), .kind = .config_constants, .payload = &.{ 5, 0, 0, 0 } }};
    const pg = try gk_assets.build(a, &gone);
    defer a.free(pg);
    try testing.expect(!land(&r, pg));
    try testing.expectEqual(@as(u32, 1), one.value);

    // A pack that fails its hash check is refused.
    const p1 = try numPack(a, 7, 2, null);
    defer a.free(p1);
    const corrupt = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), p1.len);
    defer a.free(corrupt);
    @memcpy(corrupt, p1);
    corrupt[corrupt.len - 1] ^= 0xff;
    try testing.expect(!land(&r, corrupt));
    try testing.expectEqual(@as(u32, 1), one.value);

    // The good one still lands afterwards, and clears the diagnostic.
    try testing.expect(land(&r, p1));
    try testing.expectEqual(@as(u32, 7), one.value);
    try testing.expect(r.diagnostic() == null);
}

test "a pushed pack is verified at its end and applied at the next tick, never in between" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer r.deinit();
    const one = try r.watchBlob(Num, gk_assets.idOfPath("one"), .config_constants);
    const p1 = try numPack(a, 5, 2, null);
    defer a.free(p1);

    // Wrong file name, out-of-order chunk and a short upload are refused.
    try testing.expectError(error.WrongPack, Impl.pushBegin(&r, "other.gkpack", p1.len));
    try Impl.pushBegin(&r, "main.gkpack", p1.len);
    try testing.expectError(error.OutOfOrder, Impl.pushChunk(&r, 3, p1[3..]));
    try Impl.pushChunk(&r, 0, p1[0..10]);
    var sink: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&sink);
    try testing.expectError(error.Incomplete, Impl.pushEnd(&r, null, &w));

    // A chunked upload with a wrong hash is refused; with the right hash it is queued.
    try Impl.pushBegin(&r, "main.gkpack", p1.len);
    var at: usize = 0;
    while (at < p1.len) : (at += 7) try Impl.pushChunk(&r, at, p1[at..@min(at + 7, p1.len)]);
    try testing.expectError(error.HashMismatch, Impl.pushEnd(&r, 123, &w));
    try Impl.pushBegin(&r, "main.gkpack", p1.len);
    at = 0;
    while (at < p1.len) : (at += 7) try Impl.pushChunk(&r, at, p1[at..@min(at + 7, p1.len)]);
    try Impl.pushEnd(&r, std.hash.XxHash3.hash(0, p1), &w);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"queued\":true") != null);
    try testing.expectEqual(@as(u32, 1), one.value);

    const out = r.tick(0);
    try testing.expect(out.reloaded);
    try testing.expectEqual(@as(u32, 5), one.value);

    // The query reports it.
    var qbuf: [512]u8 = undefined;
    var qw: Io.Writer = .fixed(&qbuf);
    try Impl.queryAssets(&r, &qw);
    try testing.expect(std.mem.indexOf(u8, qw.buffered(), "\"generation\":1") != null);
    try testing.expect(std.mem.indexOf(u8, qw.buffered(), "\"uploads\":1") != null);
}

fn wavBytes(a: std.mem.Allocator, frames: u32, level: i16) ![]align(gk_assets.alignment) u8 {
    const data_len = frames * 2;
    const out = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), 44 + data_len);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_len, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u16, out[22..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], 48000, .little);
    std.mem.writeInt(u32, out[28..32], 96000, .little);
    std.mem.writeInt(u16, out[32..34], 2, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_len, .little);
    for (0..frames) |i| std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], level, .little);
    return out;
}

const hit_id = gk_assets.idOfPath("hit.wav");

fn audioPack(a: std.mem.Allocator, one: u32, hit: []const u8) ![]align(gk_assets.alignment) u8 {
    var b1: [4]u8 = undefined;
    std.mem.writeInt(u32, &b1, one, .little);
    var entries: [2]gk_assets.NewEntry = .{
        .{ .id = gk_assets.idOfPath("one"), .kind = .config_constants, .payload = &b1 },
        .{ .id = hit_id, .kind = .audio, .payload = hit },
    };
    return gk_assets.build(a, &entries);
}

test "reloadPack and reloadNow only queue: nothing applies outside tick, and two in a row make one reload per tick" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer r.deinit();
    const one = try r.watchBlob(Num, gk_assets.idOfPath("one"), .config_constants);
    const p1 = try numPack(a, 10, 2, null);
    defer a.free(p1);
    const p2 = try numPack(a, 20, 2, null);
    defer a.free(p2);

    // Two quick calls (a double press of a reload key): neither touches the slots or the packs.
    try testing.expect(r.reloadPack(p1));
    try testing.expect(r.reloadPack(p2));
    try testing.expectEqual(@as(u32, 1), one.value);
    try testing.expectEqual(@as(u32, 0), r.generation);
    try testing.expect(r.previous == null);
    // The newest queued pack wins and applies once.
    const out = r.tick(0);
    try testing.expect(out.reloaded);
    try testing.expectEqual(@as(u32, 20), one.value);
    try testing.expectEqual(@as(u32, 1), r.generation);
    try testing.expect(!r.tick(0).reloaded);
    // Without a source there is nothing to bake.
    try testing.expect(!r.reloadNow());
}

test "a clip that fails to decode in a reload leaves its diagnostic, counts as failed and keeps the old clip" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    var mixer = try audio.Mixer.initHeadless(a, .{ .voices = 2, .clips = 2 });
    defer mixer.deinitHeadless();
    const good = try wavBytes(a, 64, 1000);
    defer a.free(good);
    const p0 = try audioPack(a, 1, good);
    defer a.free(p0);
    const Seen = struct {
        var failed: u32 = 0;
        var reloaded: u32 = 0;
        fn cb(userdata: ?*anyopaque, report: *const Report) void {
            _ = userdata;
            failed = report.failed;
            reloaded = report.reloaded;
        }
    };
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0, .mixer = &mixer, .on_reload = Seen.cb });
    defer r.deinit();
    const clip = try r.watchClip(hit_id, .{});

    // The WAV header is intact but the format is not one SDL can load.
    const bad = try wavBytes(a, 64, 1000);
    defer a.free(bad);
    std.mem.writeInt(u16, bad[20..22], 0x1234, .little);
    const pb = try audioPack(a, 2, bad);
    defer a.free(pb);
    try testing.expect(land(&r, pb));
    try testing.expect(r.diagnostic() != null);
    try testing.expect(std.mem.indexOf(u8, r.diagnostic().?, "does not load") != null);
    try testing.expectEqual(@as(u32, 1), Seen.failed);
    try testing.expectEqual(@as(u32, 0), Seen.reloaded);
    mixer.drainForTests();
    try testing.expectEqual(@as(u32, 0), mixer.clipGeneration(clip));

    // A good clip next time clears the diagnostic and counts as reloaded.
    const better = try wavBytes(a, 32, -1000);
    defer a.free(better);
    const pg = try audioPack(a, 3, better);
    defer a.free(pg);
    try testing.expect(land(&r, pg));
    try testing.expect(r.diagnostic() == null);
    try testing.expectEqual(@as(u32, 1), Seen.reloaded);
    mixer.drainForTests();
    try testing.expectEqual(@as(u32, 1), mixer.clipGeneration(clip));
}

test "a full command ring defers the clip decode to a retry" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    var mixer = try audio.Mixer.initHeadless(a, .{ .voices = 2, .clips = 2 });
    defer mixer.deinitHeadless();
    const good = try wavBytes(a, 64, 1000);
    defer a.free(good);
    const p0 = try audioPack(a, 1, good);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0, .mixer = &mixer });
    defer r.deinit();
    const clip = try r.watchClip(hit_id, .{});
    while (mixer.commandsHaveRoom()) _ = mixer.stopAll();
    const better = try wavBytes(a, 32, -1000);
    defer a.free(better);
    const pg = try audioPack(a, 2, better);
    defer a.free(pg);
    try testing.expect(land(&r, pg));
    try testing.expectEqual(@as(usize, 0), mixer.swaps.items.len);
    mixer.drainForTests();
    _ = r.tick(0); // the retry
    mixer.drainForTests();
    try testing.expectEqual(@as(u32, 1), mixer.clipGeneration(clip));
}

test "deinit with an upload in progress detaches the agent's sink first, so a later client drop frees nothing twice" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var ag: agent_mod.Agent = .{ .hz = 60, .gpa = a, .out_dir = "artifacts/unused", .frame = 1, .fixed_hz = 60 };
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    try r.attachAgent(&ag);
    try Impl.pushBegin(&r, "main.gkpack", 64);
    try Impl.pushChunk(&r, 0, "abc");
    r.deinit();
    // The sink is gone: a late abort from the agent has nothing to call (it would have freed the buffer a second time).
    try testing.expect(ag.push_sink == null);
}

test "the poll ignores the bake's output and cache inside the source folder" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = "assets", .baker = "baker", .out = "assets/baked", .cache = "./assets/../assets/cache/x" });
    defer r.deinit();
    try testing.expectEqualStrings("baked", r.skip[0].?);
    try testing.expectEqualStrings("cache/x", r.skip[1].?);
    try testing.expect(r.isSkipped("baked/main.gkpack"));
    try testing.expect(r.isSkipped("cache/x"));
    try testing.expect(!r.isSkipped("bakedgoods/a.png"));
    try testing.expect(!r.isSkipped("hero.png"));

    var outside = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = "assets", .baker = "baker", .out = "out", .cache = "../elsewhere" });
    defer outside.deinit();
    try testing.expect(outside.skip[0] == null and outside.skip[1] == null);
    var here = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = ".", .baker = "baker", .out = "baked" });
    defer here.deinit();
    try testing.expectEqualStrings("baked", here.skip[0].?);
}

test "the poll's skip folders agree for a relative and an absolute spelling of the same place" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    const cwd = try std.process.currentPathAlloc(testing.io, a);
    defer a.free(cwd);
    const abs_source = try std.fs.path.join(a, &.{ cwd, "assets" });
    defer a.free(abs_source);
    const abs_out = try std.fs.path.join(a, &.{ cwd, "assets", "baked" });
    defer a.free(abs_out);

    // Absolute source, relative output and cache.
    var one = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = abs_source, .baker = "baker", .out = "assets/baked", .cache = "assets/cache" });
    defer one.deinit();
    try testing.expectEqualStrings("baked", one.skip[0].?);
    try testing.expectEqualStrings("cache", one.skip[1].?);
    // Relative source, absolute output.
    var two = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = "assets", .baker = "baker", .out = abs_out });
    defer two.deinit();
    try testing.expectEqualStrings("baked", two.skip[0].?);
    // The source folder itself and a sibling that merely shares its prefix are not inside it.
    var three = try Impl.init(a, .{ .io = testing.io, .initial = p0, .source = abs_source, .baker = "baker", .out = "assets", .cache = "assets-old/cache" });
    defer three.deinit();
    try testing.expect(three.skip[0] == null and three.skip[1] == null);
}

const Logged = struct {
    value: u32,
    log_state: struct { enabled: bool = true, seen: u32 = 0 } = .{},
    fn load(bytes: []const u8) !Logged {
        if (bytes.len != 4) return error.BadNum;
        return .{ .value = std.mem.readInt(u32, bytes[0..4], .little) };
    }
};

test "a reloaded blob keeps the game's log_state (a catalog's setLogging and setLogBuffer settings)" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer r.deinit();
    const slot = try r.watchBlob(Logged, gk_assets.idOfPath("one"), .config_constants);
    slot.log_state = .{ .enabled = false, .seen = 7 };
    const p1 = try numPack(a, 10, 2, null);
    defer a.free(p1);
    try testing.expect(land(&r, p1));
    try testing.expectEqual(@as(u32, 10), slot.value);
    try testing.expect(!slot.log_state.enabled);
    try testing.expectEqual(@as(u32, 7), slot.log_state.seen);
}

test "a reloader's deinit leaves a push sink that a later reloader installed" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const p0 = try numPack(a, 1, 2, null);
    defer a.free(p0);
    var ag: agent_mod.Agent = .{ .hz = 60, .gpa = a, .out_dir = "artifacts/unused", .frame = 1, .fixed_hz = 60 };
    var first = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    try first.attachAgent(&ag);
    var second = try Impl.init(a, .{ .io = testing.io, .initial = p0 });
    defer second.deinit();
    try second.attachAgent(&ag);
    first.deinit();
    try testing.expect(ag.push_sink != null);
    try testing.expect(ag.push_sink.?.userdata == @as(?*anyopaque, &second));
}

test "with a key, sealed packs are unsealed in place at start and at every reload; without one they are refused" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const key: gk_assets.Key = @splat(0x5a);
    const Sealed = struct {
        fn pack(gpa: std.mem.Allocator, one: u32, k: *const gk_assets.Key) ![]align(gk_assets.alignment) u8 {
            var b1: [4]u8 = undefined;
            std.mem.writeInt(u32, &b1, one, .little);
            return gk_assets.buildSealed(gpa, &.{
                .{ .id = gk_assets.idOfPath("one"), .kind = .config_constants, .payload = &b1, .seal = true },
                .{ .id = gk_assets.idOfPath("raw"), .kind = .raw, .payload = "x" },
            }, k);
        }
    };
    const one_id = gk_assets.idOfPath("one");
    const p0 = try Sealed.pack(a, 1, &key);
    defer a.free(p0);
    try testing.expectError(error.SealKeyMissing, Impl.init(a, .{ .io = testing.io, .initial = p0 }));

    var r = try Impl.init(a, .{ .io = testing.io, .initial = p0, .key = &key, .expect_sealed = &.{one_id} });
    defer r.deinit();
    const one = try r.watchBlob(Num, one_id, .config_constants);
    try testing.expectEqual(@as(u32, 1), one.value);

    const p1 = try Sealed.pack(a, 10, &key);
    defer a.free(p1);
    try testing.expect(land(&r, p1));
    try testing.expectEqual(@as(u32, 10), one.value);
    // The same sealed pack again is not a reload, though the loaded copy holds plaintext.
    try testing.expect(!land(&r, p1));

    const wrong = try Sealed.pack(a, 99, &@as(gk_assets.Key, @splat(1)));
    defer a.free(wrong);
    try testing.expect(!land(&r, wrong));
    try testing.expectEqual(@as(u32, 10), one.value);

    try testing.expect(std.mem.find(u8, r.diagnostic().?, "AuthenticationFailed") != null);

    // A pack that arrives already unsealed (the marker is not something a file may carry) is refused.
    const marked = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), p1.len);
    defer a.free(marked);
    @memcpy(marked, p1);
    var view = try gk_assets.Pack.parse(marked);
    try view.unseal(marked, &key);
    try testing.expect(!land(&r, marked));
    try testing.expect(std.mem.find(u8, r.diagnostic().?, "BadSealedPayload") != null);
    try testing.expectEqual(@as(u32, 10), one.value);

    // The marker forgery: plain text behind the marker, the sealed bit left set, hashes redone. No key needed.
    const lie = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), p1.len);
    defer a.free(lie);
    @memcpy(lie, p1);
    const lv = try gk_assets.Pack.parse(lie);
    var lrow: usize = 0;
    var li: u32 = 0;
    while (li < lv.len()) : (li += 1) {
        if (lv.at(li).id == one_id) lrow = gk_assets.header_size + li * gk_assets.entry_size;
    }
    const loff = std.mem.readInt(u64, lie[lrow + 8 ..][0..8], .little);
    const lsize = std.mem.readInt(u64, lie[lrow + 16 ..][0..8], .little);
    @memset(lie[loff..][0..lsize], 0);
    @memcpy(lie[loff + 40 ..][0..8], "UNSEALED");
    lie[loff + 48] = 7;
    std.mem.writeInt(u64, lie[lrow + 24 ..][0..8], gk_assets.contentHash(lie[loff..][0..lsize]), .little);
    std.mem.writeInt(u64, lie[24..32], std.hash.XxHash3.hash(0, lie[gk_assets.header_size..][0 .. lv.len() * gk_assets.entry_size]), .little);
    try testing.expect(!land(&r, lie));
    try testing.expect(std.mem.find(u8, r.diagnostic().?, "BadSealedPayload") != null);
    try testing.expectEqual(@as(u32, 10), one.value);

    // A forged pack (the sealed bit cleared, plain text, hashes redone) is refused by the expected-sealed list.
    const forged = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), p1.len);
    defer a.free(forged);
    @memcpy(forged, p1);
    const fv = try gk_assets.Pack.parse(forged);
    var row: usize = 0;
    var i: u32 = 0;
    while (i < fv.len()) : (i += 1) {
        if (fv.at(i).id == one_id) row = gk_assets.header_size + i * gk_assets.entry_size;
    }
    const off = std.mem.readInt(u64, forged[row + 8 ..][0..8], .little);
    const size = std.mem.readInt(u64, forged[row + 16 ..][0..8], .little);
    @memset(forged[off..][0..size], 0);
    forged[off] = 7;
    std.mem.writeInt(u16, forged[row + 34 ..][0..2], 0, .little);
    std.mem.writeInt(u64, forged[row + 24 ..][0..8], gk_assets.contentHash(forged[off..][0..size]), .little);
    std.mem.writeInt(u64, forged[24..32], std.hash.XxHash3.hash(0, forged[gk_assets.header_size..][0 .. fv.len() * gk_assets.entry_size]), .little);
    try testing.expect(!land(&r, forged));
    try testing.expect(std.mem.find(u8, r.diagnostic().?, "NotSealed") != null);
    try testing.expectEqual(@as(u32, 10), one.value);
}

test "initial is checked like a file; a pack this process unsealed comes in as a Pack value" {
    if (!enabled) return error.SkipZigTest;
    const a = testing.allocator;
    const key: gk_assets.Key = @splat(0x5a);
    const one_id = gk_assets.idOfPath("one");
    var b1: [4]u8 = undefined;
    std.mem.writeInt(u32, &b1, 7, .little);
    const bytes = try gk_assets.buildSealed(a, &.{
        .{ .id = one_id, .kind = .config_constants, .payload = &b1, .seal = true },
        .{ .id = gk_assets.idOfPath("raw"), .kind = .raw, .payload = "x" },
    }, &key);
    defer a.free(bytes);
    const sealed_list: []const Id = &.{one_id};

    // Raw bytes need the key and the list, and the list is mandatory with a key.
    try testing.expectError(error.SealKeyMissing, Impl.init(a, .{ .io = testing.io, .initial = bytes }));
    try testing.expectError(error.ExpectSealedMissing, Impl.init(a, .{ .io = testing.io, .initial = bytes, .key = &key }));
    try testing.expectError(error.NotFound, Impl.init(a, .{ .io = testing.io, .initial = bytes, .key = &key, .expect_sealed = &.{12345} }));
    var ok = try Impl.init(a, .{ .io = testing.io, .initial = bytes, .key = &key, .expect_sealed = sealed_list });
    ok.deinit();

    // The unsealed copy, handed over as bytes, is a pack from outside that carries the marker: refused with the key too.
    const open = try a.alignedAlloc(u8, .fromByteUnits(gk_assets.alignment), bytes.len);
    defer a.free(open);
    @memcpy(open, bytes);
    var view = try gk_assets.Pack.parse(open);
    try testing.expectError(error.NotUnsealed, Impl.init(a, .{ .io = testing.io, .initial_unsealed = view }));
    try view.unseal(open, &key);
    try testing.expectError(error.BadSealedPayload, Impl.init(a, .{ .io = testing.io, .initial = open, .key = &key, .expect_sealed = sealed_list }));
    try testing.expectError(error.AmbiguousInitial, Impl.init(a, .{ .io = testing.io, .initial = bytes, .initial_unsealed = view }));

    // The proof is the caller's `Pack` value: marked bytes behind a value that claims nothing is sealed are refused.
    var claim = view;
    claim.has_sealed = false;
    claim.unsealed = false;
    try testing.expectError(error.NotUnsealed, Impl.init(a, .{ .io = testing.io, .initial_unsealed = claim }));
    claim.unsealed = true;
    try testing.expectError(error.NotUnsealed, Impl.init(a, .{ .io = testing.io, .initial_unsealed = claim }));

    // As a `Pack` value it needs no key, and the list still applies.
    try testing.expectError(error.NotSealed, Impl.init(a, .{ .io = testing.io, .initial_unsealed = view, .expect_sealed = &.{gk_assets.idOfPath("raw")} }));
    var r = try Impl.init(a, .{ .io = testing.io, .initial_unsealed = view, .expect_sealed = sealed_list });
    defer r.deinit();
    try testing.expectEqual(@as(u32, 7), (try r.watchBlob(Num, one_id, .config_constants)).value);
    try r.viewOfCurrent().?.verify();
}
