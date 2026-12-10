//! Live shader reload for SDL hosts (docs/host.md "Live shaders"). Edit a GLSL source and the running game shows the new look within
//! a second, without a restart: the host watches the sources, recompiles a changed one with `scripts/shaders.sh` (the pinned glslang and
//! SPIRV-Cross) in a child process on a worker thread, and swaps the pipelines at the next frame boundary.
//!
//! Compiled in only with live control (`host.devtools.enabled`, the switch DevTools uses) on a desktop target. Guard the use
//! with `if (comptime host.shader_reload.enabled)`; naming `Reload` in a build without it is a compile error, so a release
//! build and the mobile hosts carry none of this (no process is ever spawned there).
//!
//! - Sprite materials: the game's custom ones (`watchMaterial`, the source `addMaterialShader` was built from) and the host's
//!   built-in material shader (`watchBuiltin`, `shaders/sprite-material.frag`), swapped with `Drawer.reloadMaterial`. With
//!   `Options.watch_registered` (the engine's render plugin sets it) every registered material that knows its source is watched
//!   without a call.
//! - A game's own post effect: `watchPipes` gives a `hookpost.FullscreenPipes` a replacement fragment shader. The drawer rebuilds
//!   the effect's pipelines at the next boundary it is listed in (`Drawer.refreshEffects`).
//! - The built-in post, 3D and UI pipelines: `watchBuiltins` watches the sources of those groups and, on a change, rebuilds every
//!   shader built from it (`builtin_shaders.overrides`, `Drawer.reloadBuiltins`). Not covered: the fog's compute shaders, the
//!   environment, impostor and Effekseer shaders, vertex layouts, and a change to a shader's sampler or uniform counts.
//! - A compile error, or a pipeline that fails to build, changes nothing: the old shader keeps drawing and `diagnostic()`,
//!   `get shaders` (agent control) and the log carry file, line and message. While the dev tools listen, the same line
//!   (an error for a failure, an info line when a shader reloads again) also lands in their console log in the game window,
//!   cut to the log's 192 bytes with a `...` marker.
//! - Nothing allocates per frame while nothing changes: `tick` only stats up to `polls_per_tick` files every `poll_ms`, in turn.
//! - `driveFromHost` makes the host call `tick` at every frame boundary, paused or not, so look development on a paused frame
//!   works; without it the game calls `tick` itself.
//! - Tools: `Options.glslang` / `spirv_cross`, else GABKIT_GLSLANG / GABKIT_SPIRV_CROSS (built executables), else the ones
//!   `addMaterialShader` built under the build cache (`gabkit-shader-work`), else `host/artifacts/shader-build`.
//! - One compile at a time, one overall deadline of `compile_timeout_s` (30 s, plus 2 s a built-in shader) for the whole run, output
//!   included. A compile that outlives it, or is abandoned by `deinit`, has its whole process group killed (the `sh` and its compiler
//!   children; on Windows only `sh`, best effort).
//! - The GabKit host directory (`scripts/shaders.sh`, `shaders/material.glsl`) is `Options.host_dir`, else GABKIT_HOST_DIR, else
//!   the package root the build recorded. When it has no `scripts/shaders.sh` the reloader logs one warning and does nothing.
const std = @import("std");
const host = @import("../root.zig");
const sdl = host.sdl;
const drawer_mod = @import("gpu/drawer.zig");
const materials = @import("gpu/materials.zig");
const hookpost = @import("gpu/hookpost.zig");
const builtin_shaders = @import("gpu/builtin_shaders.zig");
const agent_mod = @import("agent/agent.zig");
const Watch = @import("file_watch.zig").Watch;

/// Live control on a desktop target: process spawning never compiles for Android or iOS.
pub const enabled = materials.live;

pub const Reload = if (enabled) Impl else @compileError("Live shaders are disabled; build the host with live control (the default for Debug) for a desktop target");

pub const Options = struct {
    drawer: *drawer_mod.Drawer,
    /// The GabKit `host` directory: `scripts/shaders.sh` and `shaders/material.glsl` are read from it.
    host_dir: ?[]const u8 = null,
    glslang: ?[]const u8 = null,
    spirv_cross: ?[]const u8 = null,
    /// Where compiled artifacts land, one folder per material. Null: `gk-live-shaders` in the build cache the build recorded
    /// (absolute, so the game runs from any directory), else `.zig-cache/gk-live-shaders` under the working directory.
    work_dir: ?[]const u8 = null,
    /// Milliseconds between two rounds of looks at the source files (`polls_per_tick` files each).
    poll_ms: u32 = 100,
    /// Watch every registered material whose descriptor knows its source (`MaterialDesc.source`, filled by `addMaterialShader`), as it
    /// is registered. The engine's render plugin turns it on, so an engine game needs no reload code.
    watch_registered: bool = false,
};

/// The groups of built-in shaders `watchBuiltins` watches.
pub const Builtins = struct {
    /// The post chain (composite, upscale, bloom, depth of field, frame copy, 2D lights).
    post: bool = false,
    /// The 3D scene: lit, shadow, billboard, fog and occlusion variants.
    scene3d: bool = false,
    /// The sprite, text, particle, mask and shape pipelines of the 2D and UI layers.
    ui: bool = false,

    fn has(b: Builtins, group: builtin_shaders.Group) bool {
        return switch (group) {
            .post => b.post,
            .scene3d => b.scene3d,
            .ui => b.ui,
        };
    }
};

pub const Material = struct {
    id: drawer_mod.MaterialId,
    /// The `.frag` the compiled material was built from. Must exist (`error.FileNotFound`).
    source: []const u8,
    /// Compile at the first `tick` instead of waiting for an edit (the embedded build may be older than the source).
    compile_now: bool = false,
};

/// What went wrong, as the shader compiler said it.
pub const Diagnostic = struct {
    file: []const u8,
    line: u32,
    message: []const u8,
};

/// The reloader the host drives at every frame boundary (`driveFromHost`). One per process.
var driven: ?*Impl = null;

/// Called by the host at the frame boundary, before the game's tick, whether or not the game is paused.
pub fn boundary() void {
    if (driven) |r| r.tick();
}

/// Files one source may watch: itself and what it includes.
const max_watch = 64;
/// Files looked at in one round, in turn across everything watched: a built-in group of 64 files is seen every eight rounds.
pub const polls_per_tick = 8;
const compile_timeout_s = 30;
/// Extra seconds a built-in source gets for each shader built from it.
const artifact_timeout_s = 2;
/// How often the worker looks at the deadline and at `deinit` while the compiler runs.
const poll_ns = 50 * std.time.ns_per_ms;
const posix = @import("builtin").os.tag != .windows;
const max_output = 64 << 10;
const suffixes = [_][]const u8{ ".frag.spv", ".frag.msl", "-array.frag.spv", "-array.frag.msl", "-straight.frag.spv", "-straight.frag.msl", "-straight-array.frag.spv", "-straight-array.frag.msl", "-masked-straight.frag.spv", "-masked-straight.frag.msl", "-masked-straight-array.frag.spv", "-masked-straight-array.frag.msl", "-glyph-straight-array.frag.spv", "-glyph-straight-array.frag.msl", "-glyph-masked-straight-array.frag.spv", "-glyph-masked-straight-array.frag.msl" };
const log = std.log.scoped(.shader_reload);

/// One line for stderr (the game's `std.log`), `gk-ctl logs` and, while the dev tools listen, their console log (the game
/// window's Console), at `level` there: a failed reload is an error entry (stderr gets warn). See `control.report`.
fn report(comptime level: std.log.Level, comptime fmt: []const u8, args: anytype) void {
    host.agent.control.report(level, .shader_reload, fmt, args);
}

const Impl = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    io: std.Io,
    /// Empty when the reloader found no GabKit host directory: every call is then a no-op.
    host_dir: []u8 = &.{},
    /// Owned copy of `Options.work_dir`.
    work_dir: []u8 = &.{},
    script: []u8 = &.{},
    prelude: []u8 = &.{},
    glslang: ?[]u8 = null,
    spirv_cross: ?[]u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    /// The compiled bytes the built-in override table points into, one per shader (replaced when it reloads).
    blobs: std.ArrayList(Blob) = .empty,
    /// Where the next round of `polls_per_tick` looks starts: a watch of an entry, in turn across all entries.
    cursor_entry: usize = 0,
    cursor_watch: usize = 0,
    next_poll_ns: u64 = 0,
    /// Registered material slots `watch_registered` already looked at (watched, or without a usable source).
    registered_seen: u32 = 0,
    job: ?*Job = null,
    generation: u32 = 0,
    failures: u32 = 0,
    /// Orders the failures of different materials: the newest unresolved one is the reloader's diagnostic.
    failure_seq: u32 = 0,
    /// The compile deadline. Tests shorten it.
    timeout_ns: u64 = compile_timeout_s * std.time.ns_per_s,

    const Kind = enum { material, pipes, builtin };

    /// What an entry swaps: a sprite material's pipelines, a game effect's `FullscreenPipes`, or the built-in shaders one source builds.
    const Entry = struct {
        kind: Kind = .material,
        /// `.material`: the registered material.
        id: drawer_mod.MaterialId = .default,
        /// `.pipes`: the effect's pipes (the game keeps them alive, or calls `unwatchPipes`). Null once unwatched.
        pipes: ?*hookpost.FullscreenPipes = null,
        /// `.pipes`: the compiled bytes the pipes' override points into.
        blob: ?[]align(4) u8 = null,
        /// `.builtin`: the shaders this source builds, as rows of the table in `builtin_shaders`.
        artifacts: std.ArrayList(builtin_shaders.Row) = .empty,
        name: []u8,
        source: []u8,
        out_dir: []u8,
        watches: std.ArrayList(Watch) = .empty,
        watch_paths: std.ArrayList([]u8) = .empty,
        dirty: bool = false,
        /// The 64-file limit was reached and warned about.
        capped: bool = false,
        compiles: u32 = 0,
        failures: u32 = 0,
        last_ms: u32 = 0,
        failure: ?Failure = null,
    };

    /// Compiled bytes of one built-in shader: the SPIR-V (4-aligned), then the Metal source.
    const Blob = struct { name: []const u8, bytes: []align(4) u8 };

    const Failure = struct {
        file: []u8,
        line: u32,
        message: []u8,
        /// `file:line: message`.
        text: []u8,
        seq: u32,
    };

    /// One compile on a worker thread. Everything the worker touches comes from `std.heap.smp_allocator`.
    const Job = struct {
        entry: usize,
        /// Other built-in entries this compile serves (sources edited together, or sharing an include): one job, one apply.
        others: []usize = &.{},
        argv: []const []const u8 = &.{},
        glslang: ?[]u8 = null,
        spirv_cross: ?[]u8 = null,
        timeout_ns: u64,
        /// 1 running, 2 finished (the game thread collects it), 3 abandoned by `deinit` (the worker frees it).
        state: std.atomic.Value(u8) = .init(1),
        /// Held by the worker around "abandoned? else spawn and publish `pgid`" and around its final state change, and by
        /// `deinit` around the abandon and its `pgid` load: an abandon either stops the spawn or sees the group, and the
        /// worker never frees the job while `deinit` reads it.
        lock: std.Io.Mutex = .init,
        thread: std.Thread = undefined,
        /// The compile's process group (its leader's pid, set once the child runs; 0 before and after). POSIX only.
        pgid: std.atomic.Value(i32) = .init(0),
        ok: bool = false,
        stdout: []u8 = &.{},
        stderr: []u8 = &.{},
        /// Why no output exists: the process could not run, timed out or printed too much.
        note: []u8 = &.{},
        elapsed_ms: u32 = 0,
    };

    /// A reloader that does nothing and owns nothing (`active()` is false), for a field that exists before the drawer does. `deinit`
    /// is safe on it; assign an `init` result to make it work.
    pub fn dormant() Impl {
        return .{ .gpa = std.heap.c_allocator, .opts = .{ .drawer = undefined }, .io = std.Io.Threaded.global_single_threaded.io() };
    }

    /// Never fails for a missing host directory or tool (the reloader then logs once and stays inert): a Debug game always
    /// starts. Only an allocation failure is an error.
    pub fn init(gpa: std.mem.Allocator, options: Options) !Impl {
        const io = std.Io.Threaded.global_single_threaded.io();
        var r: Impl = .{ .gpa = gpa, .opts = options, .io = io };
        errdefer r.deinit();
        r.host_dir = (try findHostDir(gpa, io, options.host_dir)) orelse return r;
        const cache = @import("shader_cache").path;
        r.work_dir = if (options.work_dir) |dir|
            try gpa.dupe(u8, dir)
        else if (cache.len != 0)
            try std.fmt.allocPrint(gpa, "{s}/gk-live-shaders", .{cache})
        else
            try gpa.dupe(u8, ".zig-cache/gk-live-shaders");
        r.script = try std.fmt.allocPrint(gpa, "{s}/scripts/shaders.sh", .{r.host_dir});
        r.prelude = try std.fmt.allocPrint(gpa, "{s}/shaders/material.glsl", .{r.host_dir});
        r.glslang = try r.tool(options.glslang, "GABKIT_GLSLANG", "/glslang/StandAlone/glslang");
        r.spirv_cross = try r.tool(options.spirv_cross, "GABKIT_SPIRV_CROSS", "/cross/spirv-cross");
        return r;
    }

    /// An explicit path, else the environment variable (the child inherits it, so nothing is passed), else a tool a build left
    /// in the cache `addMaterialShader` uses or in the host tree (`shaders.sh` default).
    fn tool(r: *Impl, explicit: ?[]const u8, comptime env: [:0]const u8, comptime built: []const u8) !?[]u8 {
        if (explicit) |path| return try r.gpa.dupe(u8, path);
        if (std.c.getenv(env) != null) return null;
        const candidates = [_][]const u8{
            @import("shader_cache").path,
            r.host_dir,
        };
        const middles = [_][]const u8{ "/gabkit-shader-work", "/artifacts/shader-build" };
        for (candidates, middles) |base, middle| {
            if (base.len == 0) continue;
            const path = try std.fmt.allocPrint(r.gpa, "{s}{s}{s}", .{ base, middle, built });
            std.Io.Dir.cwd().access(r.io, path, .{}) catch {
                r.gpa.free(path);
                continue;
            };
            return path;
        }
        return null;
    }

    /// Without a job in flight the call is immediate. A compile still running is abandoned: its process group is killed, its
    /// thread finishes and frees itself, so quitting never waits for a stuck compiler and leaves no child behind.
    pub fn deinit(r: *Impl) void {
        if (driven == r) driven = null;
        if (r.job) |job| {
            const thread = job.thread;
            job.lock.lockUncancelable(r.io);
            const abandoned = job.state.cmpxchgStrong(1, 3, .acq_rel, .acquire) == null;
            const pgid = job.pgid.load(.acquire);
            // From here an abandoned job is the worker's to free.
            job.lock.unlock(r.io);
            if (abandoned) {
                // Kill the compile's whole process group now: the process may exit before the worker would. A worker that
                // has not spawned yet sees the abandon under the lock and spawns nothing.
                killGroup(pgid);
                thread.detach();
            } else {
                thread.join();
                freeJob(job);
            }
        }
        // Nothing may keep pointing at the bytes freed below: the effects go back to their own shaders and the built-in table is emptied, so
        // a pipeline built after this builds the embedded ones. `reloads` moves so the drawer rebuilds what was built from the overrides.
        var changed = r.blobs.items.len != 0;
        for (r.entries.items) |e| if (e.kind == .pipes) if (e.pipes) |pipes| {
            pipes.setOverride(null);
            changed = true;
        };
        if (r.blobs.items.len != 0) builtin_shaders.overrides.clear();
        if (changed) builtin_shaders.reloads +%= 1;
        for (r.entries.items) |*e| r.freeEntry(e);
        r.entries.deinit(r.gpa);
        for (r.blobs.items) |blob| r.gpa.free(blob.bytes);
        r.blobs.deinit(r.gpa);
        if (r.glslang) |p| r.gpa.free(p);
        if (r.spirv_cross) |p| r.gpa.free(p);
        r.gpa.free(r.script);
        r.gpa.free(r.prelude);
        r.gpa.free(r.host_dir);
        r.gpa.free(r.work_dir);
    }

    /// Whether a host directory was found; when false every other call does nothing.
    pub fn active(r: *const Impl) bool {
        return r.host_dir.len != 0;
    }

    /// Makes the host call `tick` at every frame boundary, also while the game is paused (live control freezes the game's
    /// `tick` then, so a reload driven from it would wait for the resume). One reloader per process; `deinit` undoes it.
    pub fn driveFromHost(r: *Impl) void {
        std.debug.assert(driven == null or driven == r);
        driven = r;
    }

    /// Makes `get shaders` answer with the state of every watched material (agent control).
    pub fn attachAgent(r: *Impl, a: *agent_mod.Agent) !void {
        try a.registerQuery("shaders", r, queryShaders);
    }

    /// Watches the source of a registered material (`Drawer.registerMaterial`) and its includes. The slice is copied.
    /// `error.FileNotFound` when the source is not there, `error.UnknownMaterial` when `id` is not registered.
    pub fn watchMaterial(r: *Impl, material: Material) !void {
        if (!r.active()) return;
        try r.requireFile(material.source);
        if (r.opts.drawer.materialSamplers(material.id) == null) return error.UnknownMaterial;
        const base = std.fs.path.basename(material.source);
        const name = if (std.mem.endsWith(u8, base, ".frag")) base[0 .. base.len - ".frag".len] else base;
        const e = try r.addEntry(.material, name, material.source, name);
        e.id = material.id;
        e.dirty = material.compile_now;
        try r.finishWatching(e);
    }

    /// Watches a game's own post effect: its fragment shader `source` (a plain `.frag` as `scripts/shaders.sh --fragment` compiles it).
    /// When it changes and compiles, `pipes` builds from the new shader instead of the one its `ensure` is given, at the next
    /// frame boundary the effect is drawn at. Call it where the effect is set up; `pipes` must outlive the reloader or be given to
    /// `unwatchPipes`. The slice is copied. `error.FileNotFound` when the source is not there.
    pub fn watchPipes(r: *Impl, pipes: *hookpost.FullscreenPipes, source: []const u8) !void {
        if (!r.active()) return;
        try r.requireFile(source);
        const name = std.fs.path.basename(source);
        const dir = try std.fmt.allocPrint(r.gpa, "pipes-{s}", .{name});
        defer r.gpa.free(dir);
        const e = try r.addEntry(.pipes, name, source, dir);
        e.pipes = pipes;
        try r.finishWatching(e);
    }

    /// Stops watching every `watchPipes` effect (the engine's render plugin does this before the game's `quit`).
    pub fn unwatchAllPipes(r: *Impl) void {
        for (r.entries.items) |e| if (e.kind == .pipes) if (e.pipes) |pipes| r.unwatchPipes(pipes);
    }

    /// Stops watching `pipes` (before the game frees them). They go back to the shader their `ensure` is given, at the next frame boundary
    /// that rebuilds them.
    pub fn unwatchPipes(r: *Impl, pipes: *hookpost.FullscreenPipes) void {
        for (r.entries.items) |*e| {
            if (e.kind != .pipes or e.pipes != pipes) continue;
            pipes.setOverride(null);
            builtin_shaders.reloads +%= 1;
            e.pipes = null;
            e.dirty = false;
            if (e.blob) |bytes| r.gpa.free(bytes);
            e.blob = null;
            r.clearWatches(e);
        }
    }

    /// Watches the sources of the built-in shaders of `groups` (and what they include): an edit of `post-composite.frag`,
    /// `pbr.frag`, `sprite.frag` and the like rebuilds every pipeline made from it. Call it once. It asks `scripts/shaders.sh --list`
    /// which shaders each source builds, so it needs no compiler until a source changes.
    pub fn watchBuiltins(r: *Impl, groups: Builtins) !void {
        if (!r.active()) return;
        const listing = r.listShaders() catch |err| {
            log.warn("the built-in shader list could not be read ({s}): built-ins are not watched", .{@errorName(err)});
            return;
        };
        defer r.gpa.free(listing);
        var lines = std.mem.splitScalar(u8, listing, '\n');
        while (lines.next()) |line| {
            var columns = std.mem.splitScalar(u8, line, '\t');
            const artifact = columns.next() orelse continue;
            const source = columns.next() orelse continue;
            const row = builtin_shaders.rowOfArtifact(artifact) orelse continue;
            if (!groups.has(row.group)) continue;
            const known: ?*Entry = for (r.entries.items) |*e| {
                if (e.kind == .builtin and std.mem.eql(u8, e.name, source)) break e;
            } else null;
            const e = known orelse blk: {
                const path = try std.fmt.allocPrint(r.gpa, "{s}/shaders/{s}", .{ r.host_dir, source });
                defer r.gpa.free(path);
                r.requireFile(path) catch continue;
                const created = try r.addEntry(.builtin, source, path, "builtin");
                r.finishWatching(created) catch |err| {
                    log.warn("{s}: not watched: {s}", .{ source, @errorName(err) });
                    continue;
                };
                break :blk created;
            };
            const listed = for (e.artifacts.items) |have| {
                if (std.mem.eql(u8, have.artifact, row.artifact)) break true;
            } else false;
            if (!listed) try e.artifacts.append(r.gpa, row);
        }
    }

    /// The rows of `shaders.sh --list`, run to completion now (a shell only: no compiler runs).
    fn listShaders(r: *Impl) ![]u8 {
        var threaded: std.Io.Threaded = .init(r.gpa, .{ .environ = processEnviron() });
        defer threaded.deinit();
        var env = try processEnviron().createMap(r.gpa);
        defer env.deinit();
        const result = try std.process.run(r.gpa, threaded.io(), .{ .argv = &.{ "sh", r.script, "--list" }, .environ_map = &env, .stdout_limit = .limited(max_output) });
        defer r.gpa.free(result.stderr);
        errdefer r.gpa.free(result.stdout);
        if (result.term != .exited or result.term.exited != 0) return error.ListFailed;
        return result.stdout;
    }

    fn requireFile(r: *Impl, source: []const u8) !void {
        std.Io.Dir.cwd().access(r.io, source, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                log.warn("{s}: no such file, nothing is watched", .{source});
                return error.FileNotFound;
            },
            else => return err,
        };
    }

    /// Appends an entry of `kind` (copies of `name` and `source`, `out_dir` under the work directory) and returns it. The pointer is valid
    /// until the next entry is added.
    fn addEntry(r: *Impl, kind: Kind, name: []const u8, source: []const u8, out: []const u8) !*Entry {
        var entry: Entry = .{ .kind = kind, .name = &.{}, .source = &.{}, .out_dir = &.{} };
        errdefer r.freeEntry(&entry);
        entry.name = try r.gpa.dupe(u8, name);
        entry.source = try r.gpa.dupe(u8, source);
        entry.out_dir = try std.fmt.allocPrint(r.gpa, "{s}/{s}", .{ r.work_dir, out });
        try r.entries.append(r.gpa, entry);
        return &r.entries.items[r.entries.items.len - 1];
    }

    /// Watches what `e` reads. A source that cannot be scanned leaves the entry out.
    fn finishWatching(r: *Impl, e: *Entry) !void {
        r.scanWatches(e) catch |err| {
            r.freeEntry(e);
            _ = r.entries.pop();
            return err;
        };
    }

    fn freeEntry(r: *Impl, e: *Entry) void {
        r.gpa.free(e.name);
        r.gpa.free(e.source);
        r.gpa.free(e.out_dir);
        r.clearWatches(e);
        e.watches.deinit(r.gpa);
        e.watch_paths.deinit(r.gpa);
        e.artifacts.deinit(r.gpa);
        if (e.blob) |bytes| r.gpa.free(bytes);
        e.blob = null;
        r.clearFailure(e);
    }

    fn clearWatches(r: *Impl, e: *Entry) void {
        for (e.watch_paths.items) |path| r.gpa.free(path);
        e.watch_paths.clearRetainingCapacity();
        e.watches.clearRetainingCapacity();
    }

    /// Watches the host's own `shaders/sprite-material.frag`, the shader behind `Material.flash`, `tint`, `outline`,
    /// `dissolve`, `palette` and `grayscale`. `enableMaterials` must have run.
    pub fn watchBuiltin(r: *Impl, compile_now: bool) !void {
        if (!r.active()) return;
        const source = try std.fmt.allocPrint(r.gpa, "{s}/shaders/sprite-material.frag", .{r.host_dir});
        defer r.gpa.free(source);
        try r.watchMaterial(.{ .id = .flash, .source = source, .compile_now = compile_now });
    }

    /// Adds the watches `e` lacks: its source, the prelude every material includes, and the files they include, through other includes up to
    /// four deep. Existing watches keep their baseline, so an edit made while a compile ran is still seen.
    fn scanWatches(r: *Impl, e: *Entry) !void {
        _ = try r.addWatch(e, e.source);
        if (e.kind == .material) _ = try r.addWatch(e, r.prelude);
        r.scanIncludes(e, e.source, 0) catch |err| switch (err) {
            error.TooManyIncludes => if (!e.capped) {
                e.capped = true;
                log.warn("{s}: more than {d} files to watch, the rest is not watched", .{ e.name, max_watch });
            },
            else => |other| return other,
        };
    }

    fn scanIncludes(r: *Impl, e: *Entry, file: []const u8, depth: u32) !void {
        const text = std.Io.Dir.cwd().readFileAlloc(r.io, file, r.gpa, .limited(1 << 20)) catch return;
        defer r.gpa.free(text);
        const dir = std.fs.path.dirname(file) orelse ".";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const include = includeOf(line) orelse continue;
            // The compiler looks beside the includer first, then in `-I host/shaders` (shaders.sh).
            const beside = try std.fs.path.join(r.gpa, &.{ dir, include });
            defer r.gpa.free(beside);
            const shared = try std.fs.path.join(r.gpa, &.{ r.host_dir, "shaders", include });
            defer r.gpa.free(shared);
            const path = for ([_][]const u8{ beside, shared }) |candidate| {
                std.Io.Dir.cwd().access(r.io, candidate, .{}) catch continue;
                break candidate;
            } else continue;
            const fresh = try r.addWatch(e, path);
            if (fresh and depth < 3) try r.scanIncludes(e, path, depth + 1);
        }
    }

    /// Adds a watch on `path` unless `e` has it; true when it is new.
    fn addWatch(r: *Impl, e: *Entry, path: []const u8) !bool {
        for (e.watch_paths.items) |known| if (std.mem.eql(u8, known, path)) return false;
        if (e.watch_paths.items.len == max_watch) return error.TooManyIncludes;
        const owned = try r.gpa.dupe(u8, path);
        errdefer r.gpa.free(owned);
        try e.watch_paths.ensureUnusedCapacity(r.gpa, 1);
        try e.watches.ensureUnusedCapacity(r.gpa, 1);
        e.watch_paths.appendAssumeCapacity(owned);
        var watch: Watch = .init(r.io, owned);
        watch.interval_ns = 0;
        e.watches.appendAssumeCapacity(watch);
        return true;
    }

    /// Registered materials that know their source (`MaterialDesc.source`) and were not looked at yet are watched.
    fn watchRegistered(r: *Impl) void {
        for (r.opts.drawer.materials.custom, 0..) |entry, slot| {
            const desc = entry orelse continue;
            const bit = @as(u32, 1) << @intCast(slot);
            if (r.registered_seen & bit != 0 or desc.source.len == 0) continue;
            r.registered_seen |= bit;
            const id: drawer_mod.MaterialId = @enumFromInt(materials.first_custom + slot);
            r.watchMaterial(.{ .id = id, .source = desc.source }) catch |err| switch (err) {
                // `watchMaterial` said why for a missing file.
                error.FileNotFound => {},
                else => log.warn("{s}: not watched: {s}", .{ desc.name, @errorName(err) }),
            };
        }
    }

    /// Call once per frame, outside the compose window (or `driveFromHost`, and the host does). Every `poll_ms` it looks at
    /// `polls_per_tick` files in turn, starts a compile for a changed one and applies a finished compile.
    pub fn tick(r: *Impl) void {
        if (!r.active()) return;
        if (r.job) |job| if (job.state.load(.acquire) == 2) {
            r.job = null;
            r.finish(job);
        };
        const now = sdl.SDL_GetTicksNS();
        if (now >= r.next_poll_ns) {
            r.next_poll_ns = now + @as(u64, r.opts.poll_ms) * std.time.ns_per_ms;
            if (r.opts.watch_registered) r.watchRegistered();
            r.pollFiles(now);
        }
        if (r.job != null) return;
        for (r.entries.items, 0..) |*e, i| {
            if (!e.dirty) continue;
            e.dirty = false;
            r.start(i);
            return;
        }
    }

    /// Looks at the next `polls_per_tick` watched files, continuing where the last round stopped.
    fn pollFiles(r: *Impl, now: u64) void {
        var total: usize = 0;
        for (r.entries.items) |e| total += e.watches.items.len;
        var budget = @min(polls_per_tick, total);
        // Entries without watches (an unwatched effect) cost a step but no look.
        var steps = r.entries.items.len + budget;
        while (budget > 0 and steps > 0) : (steps -= 1) {
            if (r.cursor_entry >= r.entries.items.len) r.cursor_entry = 0;
            const e = &r.entries.items[r.cursor_entry];
            if (r.cursor_watch < e.watches.items.len) {
                if (e.watches.items[r.cursor_watch].poll(r.io, now)) r.markChanged(e, r.cursor_watch, now);
                r.cursor_watch += 1;
                budget -= 1;
            }
            if (r.cursor_watch >= e.watches.items.len) {
                r.cursor_watch = 0;
                r.cursor_entry += 1;
            }
        }
    }

    /// A watch of `e` reported a change: `e` is dirty, and so is every entry watching the same file (a shared include), in this round, so
    /// the entries rebuild together in one compile and not one after the other as the poll reaches each. Their watches take the new
    /// baseline now, so the change is not seen twice.
    fn markChanged(r: *Impl, e: *Entry, at: usize, now: u64) void {
        e.dirty = true;
        const path = e.watch_paths.items[at];
        for (r.entries.items) |*other| {
            if (other == e) continue;
            for (other.watch_paths.items, other.watches.items) |known, *watch| {
                if (!std.mem.eql(u8, known, path)) continue;
                _ = watch.poll(r.io, now);
                other.dirty = true;
            }
        }
    }

    /// The newest failure that no later reload of its material has resolved, as `file:line: message`, or null.
    pub fn diagnostic(r: *const Impl) ?[]const u8 {
        var newest: ?Failure = null;
        for (r.entries.items) |e| {
            const f = e.failure orelse continue;
            if (newest == null or f.seq > newest.?.seq) newest = f;
        }
        return if (newest) |f| f.text else null;
    }

    /// Reloads that landed.
    pub fn reloads(r: *const Impl) u32 {
        return r.generation;
    }

    fn start(r: *Impl, index: usize) void {
        const e = &r.entries.items[index];
        if (e.kind == .pipes and e.pipes == null) return;
        if (e.kind == .builtin and e.artifacts.items.len == 0) return;
        if ((r.glslang == null and std.c.getenv("GABKIT_GLSLANG") == null) or (r.spirv_cross == null and std.c.getenv("GABKIT_SPIRV_CROSS") == null)) {
            r.fail(e, "", "", "cannot compile: set GABKIT_GLSLANG and GABKIT_SPIRV_CROSS to built glslang and SPIRV-Cross (docs/host.md \"Live shaders\")", true);
            return;
        }
        const job = r.newJob(index) catch {
            r.fail(e, "", "", "out of memory", true);
            return;
        };
        job.thread = std.Thread.spawn(.{}, work, .{job}) catch |err| {
            freeJob(job);
            var buf: [96]u8 = undefined;
            r.fail(e, "", "", std.fmt.bufPrint(&buf, "cannot start the compile thread: {s}", .{@errorName(err)}) catch "cannot start the compile thread", true);
            return;
        };
        r.job = job;
        for (job.others) |other| r.entries.items[other].dirty = false;
    }

    /// The built-in rows of a job: those of its lead entry and of the entries it merged, each shader once.
    fn jobRows(r: *Impl, job: *const Job, out: *std.ArrayList(builtin_shaders.Row)) !void {
        for ([_][]const usize{ &.{job.entry}, job.others }) |group| {
            for (group) |index| for (r.entries.items[index].artifacts.items) |row| {
                const listed = for (out.items) |have| {
                    if (std.mem.eql(u8, have.artifact, row.artifact)) break true;
                } else false;
                if (!listed) try out.append(r.gpa, row);
            };
        }
    }

    /// `sh shaders.sh --material SOURCE --out DIR` (a sprite material), `--fragment SOURCE --out DIR` (a game's post effect) or
    /// `--artifact NAME... --out DIR` (the built-in shaders of a source); the tool paths set here reach the child through its environment.
    fn newJob(r: *Impl, index: usize) !*Job {
        const smp = std.heap.smp_allocator;
        const e = &r.entries.items[index];
        const job = try smp.create(Job);
        job.* = .{ .entry = index, .timeout_ns = r.timeout_ns };
        errdefer freeJob(job);
        var rows: std.ArrayList(builtin_shaders.Row) = .empty;
        defer rows.deinit(r.gpa);
        if (e.kind == .builtin) {
            // Every built-in source that changed since the last compile rides along: one process, one rebuild of the pipelines.
            var others: std.ArrayList(usize) = .empty;
            defer others.deinit(r.gpa);
            for (r.entries.items, 0..) |*other, i| {
                if (i != index and other.kind == .builtin and other.dirty) try others.append(r.gpa, i);
            }
            job.others = try smp.dupe(usize, others.items);
            try r.jobRows(job, &rows);
            job.timeout_ns += @as(u64, rows.items.len) * artifact_timeout_s * std.time.ns_per_s;
        }
        const argv = try smp.alloc([]const u8, if (e.kind == .builtin) 4 + 2 * rows.items.len else 6);
        @memset(argv, "");
        job.argv = argv;
        var at: usize = 0;
        try putArg(argv, &at, "sh");
        try putArg(argv, &at, r.script);
        switch (e.kind) {
            .material => {
                try putArg(argv, &at, "--material");
                try putArg(argv, &at, e.source);
            },
            .pipes => {
                try putArg(argv, &at, "--fragment");
                try putArg(argv, &at, e.source);
            },
            .builtin => for (rows.items) |row| {
                try putArg(argv, &at, "--artifact");
                try putArg(argv, &at, row.artifact);
            },
        }
        try putArg(argv, &at, "--out");
        try putArg(argv, &at, e.out_dir);
        std.debug.assert(at == argv.len);
        if (r.glslang) |p| job.glslang = try smp.dupe(u8, p);
        if (r.spirv_cross) |p| job.spirv_cross = try smp.dupe(u8, p);
        return job;
    }

    /// Copies `text` into the next free slot of a job's argument list (`freeJob` frees them).
    fn putArg(argv: [][]const u8, at: *usize, text: []const u8) !void {
        argv[at.*] = try std.heap.smp_allocator.dupe(u8, text);
        at.* += 1;
    }

    fn freeJob(job: *Job) void {
        const smp = std.heap.smp_allocator;
        for (job.argv) |arg| smp.free(arg);
        smp.free(job.argv);
        smp.free(job.others);
        if (job.glslang) |p| smp.free(p);
        if (job.spirv_cross) |p| smp.free(p);
        smp.free(job.stdout);
        smp.free(job.stderr);
        smp.free(job.note);
        smp.destroy(job);
    }

    fn work(job: *Job) void {
        const smp = std.heap.smp_allocator;
        // Its own Io: the process runner reads both pipes through concurrency, which the shared single-threaded one refuses.
        var threaded: std.Io.Threaded = .init(smp, .{ .environ = processEnviron() });
        defer threaded.deinit();
        const io = threaded.io();
        const started = sdl.SDL_GetTicksNS();
        defer {
            job.elapsed_ms = @intCast((sdl.SDL_GetTicksNS() - started) / std.time.ns_per_ms);
            job.lock.lockUncancelable(io);
            const abandoned = job.state.cmpxchgStrong(1, 2, .acq_rel, .acquire) != null;
            job.lock.unlock(io);
            // `deinit` abandoned the job while it ran: nobody collects it.
            if (abandoned) freeJob(job);
        }
        var env = processEnviron().createMap(smp) catch {
            job.note = smp.dupe(u8, "out of memory") catch &.{};
            return;
        };
        defer env.deinit();
        if (job.glslang) |p| env.put("GABKIT_GLSLANG", p) catch {};
        if (job.spirv_cross) |p| env.put("GABKIT_SPIRV_CROSS", p) catch {};
        const result = compile(job, smp, io, &env, started + job.timeout_ns) catch |err| {
            job.note = switch (err) {
                error.Timeout => if (job.timeout_ns % std.time.ns_per_s == 0)
                    std.fmt.allocPrint(smp, "shader compile timed out after {d} s", .{job.timeout_ns / std.time.ns_per_s})
                else
                    std.fmt.allocPrint(smp, "shader compile timed out after {d} ms", .{job.timeout_ns / std.time.ns_per_ms}),
                error.Abandoned => smp.dupe(u8, "shader compile abandoned at quit"),
                error.StreamTooLong => std.fmt.allocPrint(smp, "the shader compiler printed more than {d} KiB", .{max_output >> 10}),
                else => std.fmt.allocPrint(smp, "cannot run the shader compiler: {s}", .{@errorName(err)}),
            } catch &.{};
            return;
        };
        job.ok = result.term == .exited and result.term.exited == 0;
        job.stdout = result.stdout;
        job.stderr = result.stderr;
    }

    /// `std.process.run` with the compile in its own process group and one overall deadline (`deadline_ns` on the
    /// `SDL_GetTicksNS` clock), which `run`'s per-wait timeout cannot express. Any failure kills the whole group.
    fn compile(job: *Job, smp: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, deadline_ns: u64) !std.process.RunResult {
        job.lock.lockUncancelable(io);
        if (job.state.load(.acquire) == 3) {
            job.lock.unlock(io);
            return error.Abandoned;
        }
        var child = std.process.spawn(io, .{
            .argv = job.argv,
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            // A group of its own (its pid): `sh` and the compilers it starts die together. Windows has no groups.
            .pgid = if (posix) 0 else null,
        }) catch |err| {
            job.lock.unlock(io);
            return err;
        };
        if (posix) job.pgid.store(child.id.?, .release);
        job.lock.unlock(io);
        // The group outlives `sh` while any compiler child does, so it is also killed after a failed read.
        var reaped = false;
        defer if (!reaped) {
            if (posix) killGroup(child.id.?);
            child.kill(io);
            job.pgid.store(0, .release);
        };

        var reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var reader: std.Io.File.MultiReader = undefined;
        reader.init(smp, io, reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        while (true) {
            // `deinit` killed the group on POSIX; elsewhere the kill above (child only) is all there is.
            if (job.state.load(.acquire) == 3) return error.Abandoned;
            const now = sdl.SDL_GetTicksNS();
            if (now >= deadline_ns) return error.Timeout;
            const slice = @min(poll_ns, deadline_ns - now);
            reader.fill(64, .{ .duration = .{ .raw = .fromNanoseconds(@intCast(slice)), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.EndOfStream => break,
                else => |e| return e,
            };
            if (reader.reader(0).buffered().len > max_output or reader.reader(1).buffered().len > max_output) return error.StreamTooLong;
        }
        try reader.checkAnyError();
        const term = try child.wait(io);
        reaped = true;
        job.pgid.store(0, .release);
        const out = try reader.toOwnedSlice(0);
        errdefer smp.free(out);
        return .{ .term = term, .stdout = out, .stderr = try reader.toOwnedSlice(1) };
    }

    /// TERM, a moment for the compilers to go, then KILL, to every process of the group `pgid` (<= 0 does nothing) and to
    /// its leader by pid, which is not in the group yet before the child's own `setpgid` ran.
    fn killGroup(pgid: i32) void {
        if (!posix or pgid <= 0) return;
        _ = std.c.kill(-pgid, .TERM);
        _ = std.c.kill(pgid, .TERM);
        sdl.SDL_Delay(30);
        _ = std.c.kill(-pgid, .KILL);
        _ = std.c.kill(pgid, .KILL);
    }

    fn finish(r: *Impl, job: *Job) void {
        defer freeJob(job);
        job.thread.join();
        const e = &r.entries.items[job.entry];
        const reason = if (job.note.len != 0) job.note else "the shader compiler failed";
        // The entries a merged compile served share its result; only the lead reports to the console.
        e.last_ms = job.elapsed_ms;
        for (job.others) |other| r.entries.items[other].last_ms = job.elapsed_ms;
        if (!job.ok) {
            r.fail(e, job.stdout, job.stderr, reason, true);
            for (job.others) |other| r.fail(&r.entries.items[other], job.stdout, job.stderr, reason, false);
            return;
        }
        r.apply(e, job) catch |err| {
            var buf: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "the compiled shader was refused: {s}", .{@errorName(err)}) catch "the compiled shader was refused";
            r.fail(e, "", "", text, true);
            for (job.others) |other| r.fail(&r.entries.items[other], "", "", text, false);
            return;
        };
        r.generation += 1;
        for ([_][]const usize{ &.{job.entry}, job.others }) |group| for (group) |index| {
            const done = &r.entries.items[index];
            done.compiles += 1;
            r.clearFailure(done);
            // A new `#include` of the edit is watched from now on.
            r.scanWatches(done) catch |err| log.warn("{s}: includes are not all watched: {s}", .{ done.name, @errorName(err) });
        };
        if (job.others.len == 0) {
            report(.info, "{s}: reloaded in {d} ms", .{ e.name, job.elapsed_ms });
        } else report(.info, "{s} and {d} more sources: reloaded in {d} ms", .{ e.name, job.others.len, job.elapsed_ms });
    }

    /// Reads the compiled shaders and swaps them in. Allocates at the frame boundary only.
    fn apply(r: *Impl, e: *Entry, job: *const Job) !void {
        switch (e.kind) {
            .material => try r.applyMaterial(e),
            .pipes => try r.applyPipes(e),
            .builtin => {
                var rows: std.ArrayList(builtin_shaders.Row) = .empty;
                defer rows.deinit(r.gpa);
                try r.jobRows(job, &rows);
                try r.applyBuiltin(rows.items, e.out_dir);
            },
        }
    }

    fn applyMaterial(r: *Impl, e: *Entry) !void {
        // The sampler count is the registered material's, never a second copy that could disagree.
        const samplers = r.opts.drawer.materialSamplers(e.id) orelse return error.UnknownMaterial;
        var files: [suffixes.len][]u8 = undefined;
        var read: usize = 0;
        defer for (files[0..read]) |f| r.gpa.free(f);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        for (suffixes) |suffix| {
            const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}{s}", .{ e.out_dir, e.name, suffix });
            files[read] = try std.Io.Dir.cwd().readFileAlloc(r.io, path, r.gpa, .limited(8 << 20));
            read += 1;
        }
        const abi_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.abi", .{ e.out_dir, e.name });
        var abi_buf: [32]u8 = undefined;
        const abi_text = try std.Io.Dir.cwd().readFile(r.io, abi_path, &abi_buf);
        const abi = std.fmt.parseInt(u32, std.mem.trim(u8, abi_text, " \r\n"), 10) catch return error.BadAbiFile;
        try r.opts.drawer.reloadMaterial(e.id, .{
            .layout_hash = r.layoutHash(e.out_dir, e.name),
            .name = e.name,
            .abi = abi,
            .samplers = samplers,
            .fragment = .{ files[0], files[1] },
            .fragment_array = .{ files[2], files[3] },
            .fragment_straight = .{ files[4], files[5] },
            .fragment_straight_array = .{ files[6], files[7] },
            .fragment_masked_straight = .{ files[8], files[9] },
            .fragment_masked_straight_array = .{ files[10], files[11] },
            .fragment_glyph = .{ files[12], files[13] },
            .fragment_glyph_masked = .{ files[14], files[15] },
        });
    }

    /// The hash of the `NAME.layout.zon` that `shaders.sh --material` wrote beside the shader, so screens baked against another
    /// block draw plain (`UiMaterials`). Null when the file is missing or bad (logged): the drawer keeps the registered hash.
    fn layoutHash(r: *Impl, dir: []const u8, name: []const u8) ?u64 {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.layout.zon", .{ dir, name }) catch return null;
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        const source = std.Io.Dir.cwd().readFileAllocOptions(r.io, path, arena.allocator(), .limited(1 << 20), .of(u8), 0) catch return null;
        var msg: std.Io.Writer.Allocating = .init(arena.allocator());
        const layout = materials.layouts.read(r.gpa, arena.allocator(), path, source, &.{}, &msg.writer) catch {
            log.warn("material '{s}': its layout file is not usable, the registered layout stays: {s}", .{ name, msg.written() });
            return null;
        };
        return materials.layouts.hash(layout);
    }

    /// Hands the compiled shader to the effect's pipes. They rebuild at the next boundary that lists the effect (`Drawer.refreshEffects`).
    fn applyPipes(r: *Impl, e: *Entry) !void {
        const pipes = e.pipes orelse return;
        const compiled = try r.readCompiled(e.out_dir, e.name);
        pipes.setOverride(compiled.code());
        if (e.blob) |old| r.gpa.free(old);
        e.blob = compiled.all;
        builtin_shaders.reloads +%= 1;
    }

    /// One compiled shader: its SPIR-V, then its Metal source, in one 4-aligned allocation (SPIR-V is read as words).
    const Compiled = struct {
        all: []align(4) u8,
        spv_len: usize,

        fn code(c: Compiled) builtin_shaders.Code {
            return .{ c.all[0..c.spv_len], c.all[c.spv_len..] };
        }
    };

    /// Reads `DIR/NAME.spv` and `DIR/NAME.msl`.
    fn readCompiled(r: *Impl, dir: []const u8, name: []const u8) !Compiled {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.Io.Dir.cwd();
        const spv = try cwd.readFileAlloc(r.io, try std.fmt.bufPrint(&path_buf, "{s}/{s}.spv", .{ dir, name }), r.gpa, .limited(8 << 20));
        defer r.gpa.free(spv);
        if (spv.len == 0 or spv.len % 4 != 0) return error.BadShaderFile;
        const msl = try cwd.readFileAlloc(r.io, try std.fmt.bufPrint(&path_buf, "{s}/{s}.msl", .{ dir, name }), r.gpa, .limited(8 << 20));
        defer r.gpa.free(msl);
        const all = try r.gpa.alignedAlloc(u8, .@"4", spv.len + msl.len);
        @memcpy(all[0..spv.len], spv);
        @memcpy(all[spv.len..], msl);
        return .{ .all = all, .spv_len = spv.len };
    }

    /// Reads every shader of a built-in source, puts them in the override table and rebuilds the drawer's pipelines from it. All or
    /// nothing: on an error the table is as it was.
    fn applyBuiltin(r: *Impl, rows: []const builtin_shaders.Row, out_dir: []const u8) !void {
        var fresh: std.ArrayList(Blob) = .empty;
        defer {
            for (fresh.items) |blob| r.gpa.free(blob.bytes);
            fresh.deinit(r.gpa);
        }
        var codes: std.ArrayList(builtin_shaders.Code) = .empty;
        defer codes.deinit(r.gpa);
        for (rows) |row| {
            const compiled = try r.readCompiled(out_dir, row.artifact);
            fresh.append(r.gpa, .{ .name = row.name, .bytes = compiled.all }) catch |err| {
                r.gpa.free(compiled.all);
                return err;
            };
            try codes.append(r.gpa, compiled.code());
        }
        // Room for the landed bytes first: nothing can fail once the pipelines are rebuilt.
        try r.blobs.ensureUnusedCapacity(r.gpa, fresh.items.len);
        const table = &builtin_shaders.overrides;
        const saved = table.snapshot();
        errdefer table.restore(saved);
        for (fresh.items, codes.items) |blob, code| try table.put(blob.name, code);
        try r.opts.drawer.reloadBuiltins();
        // Landed: the table points into `fresh` now, which `r` keeps in place of what it replaced.
        for (fresh.items) |blob| {
            const slot: ?*Blob = for (r.blobs.items) |*known| {
                if (std.mem.eql(u8, known.name, blob.name)) break known;
            } else null;
            if (slot) |known| {
                r.gpa.free(known.bytes);
                known.bytes = blob.bytes;
            } else r.blobs.appendAssumeCapacity(blob);
        }
        fresh.clearRetainingCapacity();
        builtin_shaders.reloads +%= 1;
    }

    /// Records a failure of `e`. The compiler's own `ERROR: file:line: message` wins; otherwise the first line of stderr (the
    /// tools and `shaders.sh` report there), skipping the source path glslang echoes on stdout; otherwise `note`.
    fn fail(r: *Impl, e: *Entry, stdout: []const u8, stderr: []const u8, note: []const u8, comptime console: bool) void {
        r.failures += 1;
        e.failures += 1;
        r.clearFailure(e);
        const diag = parseDiagnostic(stdout) orelse parseDiagnostic(stderr) orelse Diagnostic{
            .file = e.source,
            .line = 0,
            .message = firstLine(stderr) orelse firstLine(stdout) orelse note,
        };
        if (console) report(.err, "{s}: the previous shader keeps running: {s}:{d}: {s}", .{ e.name, diag.file, diag.line, diag.message });
        const file = r.gpa.dupe(u8, diag.file) catch return;
        const message = r.gpa.dupe(u8, diag.message) catch {
            r.gpa.free(file);
            return;
        };
        const text = std.fmt.allocPrint(r.gpa, "{s}:{d}: {s}", .{ file, diag.line, message }) catch {
            r.gpa.free(file);
            r.gpa.free(message);
            return;
        };
        r.failure_seq += 1;
        e.failure = .{ .file = file, .line = diag.line, .message = message, .text = text, .seq = r.failure_seq };
    }

    fn clearFailure(r: *Impl, e: *Entry) void {
        if (e.failure) |f| {
            r.gpa.free(f.file);
            r.gpa.free(f.message);
            r.gpa.free(f.text);
        }
        e.failure = null;
    }

    fn queryShaders(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        try w.print("{{\"active\":{},\"generation\":{d},\"failures\":{d},\"compiling\":{},\"error\":", .{ r.active(), r.generation, r.failures, r.job != null });
        if (r.diagnostic()) |t| try std.json.Stringify.encodeJsonString(t, .{}, w) else try w.writeAll("null");
        try w.writeAll(",\"materials\":[");
        for (r.entries.items, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"kind\":\"{s}\",\"name\":", .{@tagName(e.kind)});
            try std.json.Stringify.encodeJsonString(e.name, .{}, w);
            try w.print(",\"compiles\":{d},\"failures\":{d},\"ms\":{d},\"error\":", .{ e.compiles, e.failures, e.last_ms });
            if (e.failure) |f| {
                try w.writeAll("{\"file\":");
                try std.json.Stringify.encodeJsonString(f.file, .{}, w);
                try w.print(",\"line\":{d},\"message\":", .{f.line});
                try std.json.Stringify.encodeJsonString(f.message, .{}, w);
                try w.writeByte('}');
            } else try w.writeAll("null");
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }
};

/// This process's environment, which the compiler's child inherits (PATH for `sh` and python, the tool variables).
fn processEnviron() std.process.Environ {
    if (@import("builtin").os.tag == .windows) return .{ .block = .global };
    var n: usize = 0;
    const env = std.c.environ;
    while (env[n] != null) n += 1;
    return .{ .block = .{ .slice = env[0..n :null] } };
}

/// The host directory: explicit, GABKIT_HOST_DIR, or the package root the build recorded. Null (after one warning) when it
/// has no `scripts/shaders.sh`.
fn findHostDir(gpa: std.mem.Allocator, io: std.Io, explicit: ?[]const u8) !?[]u8 {
    const options = @import("host_options");
    const dir: []const u8 = explicit orelse (if (std.c.getenv("GABKIT_HOST_DIR")) |env| std.mem.span(env) else if (@hasDecl(options, "host_dir")) options.host_dir else "");
    if (dir.len != 0) {
        const probe = try std.fmt.allocPrint(gpa, "{s}/scripts/shaders.sh", .{dir});
        defer gpa.free(probe);
        if (std.Io.Dir.cwd().access(io, probe, .{})) |_| return try gpa.dupe(u8, dir) else |_| {}
    }
    log.warn("live shaders are off: no GabKit host directory with scripts/shaders.sh (looked in '{s}'); set GABKIT_HOST_DIR or Options.host_dir", .{dir});
    return null;
}

/// The file named by `#include "file"` on `line`, or null.
fn includeOf(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const key = "#include";
    if (!std.mem.startsWith(u8, trimmed, key)) return null;
    const rest = std.mem.trim(u8, trimmed[key.len..], " \t");
    if (rest.len < 3 or rest[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    return rest[1..end];
}

/// The first `ERROR: file:line: message` of glslang's output.
fn parseDiagnostic(output: []const u8) ?Diagnostic {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const key = "ERROR: ";
        if (!std.mem.startsWith(u8, line, key)) continue;
        const rest = line[key.len..];
        // The file name may hold a colon (a drive letter): the line number is the first ':digits:' after it.
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, rest, from, ':')) |colon| : (from = colon + 1) {
            var end = colon + 1;
            while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') end += 1;
            if (end == colon + 1 or end >= rest.len or rest[end] != ':') continue;
            const number = std.fmt.parseInt(u32, rest[colon + 1 .. end], 10) catch continue;
            return .{ .file = rest[0..colon], .line = number, .message = std.mem.trim(u8, rest[end + 1 ..], " ") };
        }
    }
    return null;
}

/// The first non-blank line of `output` that is not the echo of `source` (glslang prints the file name it compiles).
fn firstLine(output: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        // The path glslang echoes before its messages: a bare source name, whichever file it is.
        if (std.mem.indexOfAny(u8, line, " \t") == null) {
            if (std.mem.endsWith(u8, line, ".frag") or std.mem.endsWith(u8, line, ".vert") or std.mem.endsWith(u8, line, ".comp")) continue;
        }
        return line[0..@min(line.len, 240)];
    }
    return null;
}

test "a glslang error line gives file, line and message" {
    const text =
        \\/w/live.frag
        \\ERROR: /w/live.frag:12: 'nope' : undeclared identifier
        \\ERROR: 1 compilation errors.  No code generated.
    ;
    const diag = parseDiagnostic(text).?;
    try std.testing.expectEqualStrings("/w/live.frag", diag.file);
    try std.testing.expectEqual(@as(u32, 12), diag.line);
    try std.testing.expectEqualStrings("'nope' : undeclared identifier", diag.message);
    try std.testing.expect(parseDiagnostic("ERROR: 1 compilation errors.  No code generated.") == null);
    try std.testing.expect(parseDiagnostic("sh: glslang: not found") == null);
}

test "another tool's failure reports its own first line, never the echoed source path" {
    try std.testing.expectEqualStrings("spirv-cross: simulated failure", firstLine("spirv-cross: simulated failure\n").?);
    try std.testing.expectEqualStrings("boom", firstLine("/abs/dir/live.frag\n\n boom \n").?);
    try std.testing.expect(firstLine("/abs/dir/live.frag\n") == null);
    // An included file or a stage other than the entry's is echoed the same way.
    try std.testing.expect(firstLine("/abs/dir/common.vert\n/abs/dir/other.comp\n") == null);
    try std.testing.expect(firstLine("") == null);
}

test "include lines are found" {
    try std.testing.expectEqualStrings("a.glsl", includeOf("  #include \"a.glsl\"  ").?);
    try std.testing.expect(includeOf("// #include \"a.glsl\"") == null);
    try std.testing.expect(includeOf("#include <a>") == null);
}

/// A reloader over a headless drawer and a stub `scripts/shaders.sh`, in a temporary directory.
const Rig = struct {
    temp: std.testing.TmpDir,
    root: []u8,
    drawer: drawer_mod.HeadlessDrawer,
    reload: Impl,
    id: drawer_mod.MaterialId,

    const io = std.testing.io;
    const dummy: [2][]const u8 = .{ "code", "code" };

    /// The `scripts/shaders.sh` the rig writes: none, a stand-in compiler, or one that hangs in a child (`sleep`).
    const Script = enum { none, stub, hang };

    fn setUp(rig: *Rig, script_kind: Script) !void {
        const a = std.testing.allocator;
        rig.temp = std.testing.tmpDir(.{});
        errdefer rig.temp.cleanup();
        try rig.temp.dir.createDirPath(io, "host/scripts");
        try rig.temp.dir.createDirPath(io, "host/shaders");
        try rig.temp.dir.createDirPath(io, "src");
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try rig.temp.dir.realPathFile(io, ".", &buf);
        rig.root = try a.dupe(u8, buf[0..len]);
        errdefer a.free(rig.root);
        if (script_kind == .hang) {
            // `sleep` runs as a child of `sh`, in its group: killing `sh` alone would leave it behind.
            try rig.temp.dir.writeFile(io, .{ .sub_path = "host/scripts/shaders.sh", .data = "sleep 30\nexit 1\n" });
        }
        if (script_kind == .stub) {
            const script = try std.fmt.allocPrint(a,
                \\set -eu
                \\case "$1" in
                \\--list) printf 'post-copy.frag\tpost-copy.frag\nshape.frag\tshape.frag\nao-up.frag\tao-up.frag\n'; exit 0;;
                \\--artifact)
                \\  names=""
                \\  while [ "$#" -gt 0 ]; do
                \\    case "$1" in --artifact) names="$names $2"; shift 2;; --out) out=$2; shift 2;; *) shift;; esac
                \\  done
                \\  mkdir -p "$out"
                \\  for n in $names; do
                \\    src="$(dirname "$0")/../shaders/$n"
                \\    if grep -q BROKEN "$src"; then echo "ERROR: $src:3: 'boom' : syntax error"; exit 1; fi
                \\    cat "$src" > "$out/$n.spv"
                \\    cat "$src" > "$out/$n.msl"
                \\  done
                \\  exit 0;;
                \\esac
                \\src=$2
                \\out=$4
                \\name=$(basename "$src" .frag)
                \\if grep -q BROKEN "$src"; then
                \\  echo "$src"
                \\  echo "ERROR: $src:3: 'boom' : syntax error"
                \\  exit 1
                \\fi
                \\if grep -q CROSSFAIL "$src"; then
                \\  echo "$src"
                \\  echo "spirv-cross: simulated failure" >&2
                \\  exit 1
                \\fi
                \\mkdir -p "$out"
                \\for s in .frag.spv .frag.msl -array.frag.spv -array.frag.msl -straight.frag.spv -straight.frag.msl -straight-array.frag.spv -straight-array.frag.msl -masked-straight.frag.spv -masked-straight.frag.msl -masked-straight-array.frag.spv -masked-straight-array.frag.msl -glyph-straight-array.frag.spv -glyph-straight-array.frag.msl -glyph-masked-straight-array.frag.spv -glyph-masked-straight-array.frag.msl; do
                \\  cat "$src" > "$out/$name$s"
                \\done
                \\echo {d} > "$out/$name.abi"
                \\
            , .{materials.abi});
            defer a.free(script);
            try rig.temp.dir.writeFile(io, .{ .sub_path = "host/scripts/shaders.sh", .data = script });
        }
        rig.drawer = try .init(a, .{ .max_quads = 8 });
        errdefer rig.drawer.deinit();
        try rig.drawer.enableMaterials();
        rig.id = try rig.drawer.inner.registerMaterial(.{ .name = "m", .abi = materials.abi, .samplers = 1, .fragment = dummy, .fragment_array = dummy });
        const host_dir = try std.fmt.allocPrint(a, "{s}/host", .{rig.root});
        defer a.free(host_dir);
        const work = try std.fmt.allocPrint(a, "{s}/work", .{rig.root});
        defer a.free(work);
        rig.reload = try .init(a, .{ .drawer = &rig.drawer.inner, .host_dir = host_dir, .glslang = "stub", .spirv_cross = "stub", .work_dir = work, .poll_ms = 1 });
    }

    fn tearDown(rig: *Rig) void {
        rig.reload.deinit();
        rig.drawer.deinit();
        std.testing.allocator.free(rig.root);
        rig.temp.cleanup();
    }

    fn write(rig: *Rig, name: []const u8, text: []const u8) !void {
        var path: [64]u8 = undefined;
        try rig.temp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path, "src/{s}", .{name}), .data = text });
    }

    fn sourcePath(rig: *Rig, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(std.testing.allocator, "{s}/src/{s}", .{ rig.root, name });
    }

    /// Ticks (through the host hook) until a reload landed or a compile failed, or ten seconds passed.
    fn settle(rig: *Rig, generation: u32, failures: u32) !void {
        for (0..2000) |_| {
            boundary();
            if (rig.reload.generation != generation or rig.reload.failures != failures) return;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TimedOut;
    }

    fn code(rig: *Rig, id: drawer_mod.MaterialId) []const u8 {
        return rig.drawer.inner.materials.custom[materials.shaderSlot(id).? - 1].?.fragment[0];
    }
};

test "a worker's finished compile reaches the drawer, a failure keeps the old shader, and the diagnostic follows the entries" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    rig.reload.driveFromHost();

    try rig.write("a.frag", "// first\n");
    try rig.write("b.frag", "// other\n");
    const a_path = try rig.sourcePath("a.frag");
    defer a.free(a_path);
    const b_path = try rig.sourcePath("b.frag");
    defer a.free(b_path);
    const b_id = try rig.drawer.inner.registerMaterial(.{ .name = "b", .abi = materials.abi, .samplers = 1, .fragment = Rig.dummy, .fragment_array = Rig.dummy });
    try rig.reload.watchMaterial(.{ .id = rig.id, .source = a_path, .compile_now = true });
    try rig.reload.watchMaterial(.{ .id = b_id, .source = b_path });

    // A success handoff: the compiled bytes are the drawer's.
    try rig.settle(0, 0);
    try std.testing.expectEqual(@as(u32, 1), rig.reload.reloads());
    try std.testing.expectEqualStrings("// first\n", rig.code(rig.id));
    try std.testing.expect(rig.reload.diagnostic() == null);

    // An edit is noticed and applied.
    try rig.write("a.frag", "// second version\n");
    try rig.settle(1, 0);
    try std.testing.expectEqualStrings("// second version\n", rig.code(rig.id));

    // A compiler error keeps the old shader and names file, line and message.
    try rig.write("a.frag", "BROKEN\n");
    try rig.settle(2, 0);
    try std.testing.expectEqual(@as(u32, 2), rig.reload.reloads());
    try std.testing.expectEqualStrings("// second version\n", rig.code(rig.id));
    const failure = rig.reload.entries.items[0].failure.?;
    try std.testing.expectEqual(@as(u32, 3), failure.line);
    try std.testing.expectEqualStrings("'boom' : syntax error", failure.message);
    try std.testing.expect(std.mem.endsWith(u8, failure.file, "a.frag"));

    // Another material reloading cleanly does not clear it.
    try rig.write("b.frag", "// other, edited\n");
    try rig.settle(2, 1);
    try std.testing.expectEqual(@as(u32, 3), rig.reload.reloads());
    try std.testing.expectEqualStrings("// other, edited\n", rig.code(b_id));
    try std.testing.expect(std.mem.endsWith(u8, rig.reload.diagnostic().?, "'boom' : syntax error"));

    // A failure outside glslang reports the tool's own message, not the source path.
    try rig.write("a.frag", "CROSSFAIL\n");
    try rig.settle(3, 1);
    try std.testing.expect(std.mem.endsWith(u8, rig.reload.diagnostic().?, ":0: spirv-cross: simulated failure"));

    // The fix applies and clears the diagnostic.
    try rig.write("a.frag", "// fixed\n");
    try rig.settle(3, 2);
    try std.testing.expectEqualStrings("// fixed\n", rig.code(rig.id));
    try std.testing.expect(rig.reload.diagnostic() == null);
}

test "a post effect's pipes take the compiled shader as an override and a broken edit keeps the last one" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    rig.reload.driveFromHost();

    try rig.write("grade.frag", "// aaaaaaaaaaaa\n");
    const path = try rig.sourcePath("grade.frag");
    defer a.free(path);
    var pipes: hookpost.FullscreenPipes = .{};
    try rig.reload.watchPipes(&pipes, path);
    try std.testing.expect(pipes.live.override == null);

    const before = builtin_shaders.reloads;
    try rig.write("grade.frag", "// bbbbbbbbbbbb\n");
    try rig.settle(0, 0);
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", pipes.live.override.?[0]);
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", pipes.live.override.?[1]);
    try std.testing.expect(builtin_shaders.reloads != before);
    try std.testing.expectEqualStrings("pipes", @tagName(rig.reload.entries.items[0].kind));

    try rig.write("grade.frag", "BROKEN        \n");
    try rig.settle(1, 0);
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", pipes.live.override.?[0]);
    try std.testing.expect(std.mem.endsWith(u8, rig.reload.diagnostic().?, "'boom' : syntax error"));

    // Unwatched, the pipes are their own again and an edit compiles nothing.
    rig.reload.unwatchPipes(&pipes);
    try std.testing.expect(pipes.live.override == null);
    try rig.write("grade.frag", "// cccccccccccc\n");
    for (0..40) |_| {
        boundary();
        try Rig.io.sleep(.fromMilliseconds(2), .awake);
    }
    try std.testing.expect(pipes.live.override == null);
}

test "deinit leaves no override behind: the effects and the built-in table are back to the embedded shaders" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);
    rig.reload.driveFromHost();

    try rig.write("grade.frag", "// aaaaaaaaaaaa\n");
    const path = try rig.sourcePath("grade.frag");
    defer a.free(path);
    var pipes: hookpost.FullscreenPipes = .{};
    try rig.reload.watchPipes(&pipes, path);
    try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// aaaaaaaaaaaa\n" });
    try rig.reload.watchBuiltins(.{ .post = true });
    try rig.write("grade.frag", "// bbbbbbbbbbbb\n");
    try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// bbbbbbbbbbbb\n" });
    try rig.settle(0, 0);
    try rig.settle(1, 0);
    try std.testing.expect(pipes.live.override != null);
    try std.testing.expect(builtin_shaders.overrides.get("post_copy") != null);
    const embedded = host.builtinShader("shape");
    const before = builtin_shaders.reloads;
    rig.reload.deinit();
    rig.reload = Impl.dormant();
    try std.testing.expect(pipes.live.override == null);
    try std.testing.expect(builtin_shaders.overrides.get("post_copy") == null);
    try std.testing.expect(builtin_shaders.reloads != before);
    // A pipeline built now reads the embedded pair.
    try std.testing.expectEqual(embedded[0].ptr, host.builtinShader("shape")[0].ptr);
    try std.testing.expectEqual(host.shaders.post_copy[0].ptr, host.builtinShader("post_copy")[0].ptr);
}

test "built-in sources edited together share one compile and one reload" {
    if (comptime !enabled) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);
    rig.reload.driveFromHost();
    const io = Rig.io;
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// aaaaaaaaaaaa\n" });
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/shape.frag", .data = "// shape1111111\n" });
    try rig.reload.watchBuiltins(.{ .post = true, .ui = true });
    try std.testing.expectEqual(@as(usize, 2), rig.reload.entries.items.len);

    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// bbbbbbbbbbbb\n" });
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/shape.frag", .data = "// shape2222222\n" });
    try rig.settle(0, 0);
    try std.testing.expectEqual(@as(u32, 1), rig.reload.reloads());
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", builtin_shaders.overrides.get("post_copy").?[0]);
    try std.testing.expectEqualStrings("// shape2222222\n", builtin_shaders.overrides.get("shape").?[0]);
    for (rig.reload.entries.items) |e| try std.testing.expectEqual(@as(u32, 1), e.compiles);
    // Nothing else is dirty: no second compile follows.
    for (0..20) |_| {
        boundary();
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try std.testing.expectEqual(@as(u32, 1), rig.reload.reloads());
}

test "a built-in source's edit lands in the override table of every shader it builds, a broken one leaves it alone" {
    if (comptime !enabled) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);
    rig.reload.driveFromHost();

    const io = Rig.io;
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// aaaaaaaaaaaa\n" });
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/shape.frag", .data = "// shape1111111\n" });
    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/ao-up.frag", .data = "// ao_up_1111111\n" });
    // Only the groups asked for are watched: ao-up is 3D.
    try rig.reload.watchBuiltins(.{ .post = true, .ui = true });
    try std.testing.expectEqual(@as(usize, 2), rig.reload.entries.items.len);

    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// bbbbbbbbbbbb\n" });
    try rig.settle(0, 0);
    const code = builtin_shaders.overrides.get("post_copy").?;
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", code[0]);
    try std.testing.expect(builtin_shaders.overrides.get("shape") == null);

    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "BROKEN        \n" });
    try rig.settle(1, 0);
    try std.testing.expectEqualStrings("// bbbbbbbbbbbb\n", builtin_shaders.overrides.get("post_copy").?[0]);
    try std.testing.expect(rig.reload.diagnostic() != null);

    try rig.temp.dir.writeFile(io, .{ .sub_path = "host/shaders/post-copy.frag", .data = "// cccccccccccc\n" });
    try rig.settle(1, 1);
    try std.testing.expectEqualStrings("// cccccccccccc\n", builtin_shaders.overrides.get("post_copy").?[0]);
    try std.testing.expect(rig.reload.diagnostic() == null);
}

test "built-in sources sharing an include, behind more than eight watches, rebuild in one compile and one reload" {
    if (comptime !enabled) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);
    rig.reload.driveFromHost();
    const sources = [_][]const u8{ "post-copy.frag", "shape.frag", "ao-up.frag" };
    for (sources) |name| for (0..5) |i| {
        var file: [64]u8 = undefined;
        try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = try std.fmt.bufPrint(&file, "host/shaders/{s}-{d}.glsl", .{ name, i }), .data = "// x\n" });
    };
    // The sources, written after their includes exist.
    for (sources) |name| {
        var text: [512]u8 = undefined;
        var at: usize = (try std.fmt.bufPrint(&text, "#include \"shared.glsl\"\n", .{})).len;
        for (0..5) |i| at += (try std.fmt.bufPrint(text[at..], "#include \"{s}-{d}.glsl\"\n", .{ name, i })).len;
        var path: [64]u8 = undefined;
        try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = try std.fmt.bufPrint(&path, "host/shaders/{s}", .{name}), .data = text[0..at] });
    }
    try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = "host/shaders/shared.glsl", .data = "// one\n" });
    try rig.reload.watchBuiltins(.{ .post = true, .scene3d = true, .ui = true });
    try std.testing.expectEqual(@as(usize, 3), rig.reload.entries.items.len);
    var watches: usize = 0;
    for (rig.reload.entries.items) |e| watches += e.watches.items.len;
    try std.testing.expect(watches > 2 * polls_per_tick);

    try rig.temp.dir.writeFile(Rig.io, .{ .sub_path = "host/shaders/shared.glsl", .data = "// two\n" });
    try rig.settle(0, 0);
    // Rounds go on: a later round must not find the shared file changed again.
    for (0..60) |_| {
        boundary();
        try Rig.io.sleep(.fromMilliseconds(3), .awake);
    }
    try std.testing.expectEqual(@as(u32, 1), rig.reload.reloads());
    for (rig.reload.entries.items) |e| try std.testing.expectEqual(@as(u32, 1), e.compiles);
}

test "a source with many includes is watched in turns, eight files a round, and an edit of the last one is seen" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    rig.reload.driveFromHost();

    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    for (0..40) |i| {
        var name: [24]u8 = undefined;
        const file = try std.fmt.bufPrint(&name, "inc{d}.glsl", .{i});
        try rig.write(file, "// x\n");
        try source.print(a, "#include \"{s}\"\n", .{file});
    }
    try rig.write("a.frag", source.items);
    const path = try rig.sourcePath("a.frag");
    defer a.free(path);
    try rig.reload.watchMaterial(.{ .id = rig.id, .source = path });
    // The source, the prelude and 40 includes (more than the old limit of 8).
    try std.testing.expectEqual(@as(usize, 42), rig.reload.entries.items[0].watches.items.len);

    try rig.write("inc39.glsl", "// edited\n");
    try rig.settle(0, 0);
    try std.testing.expectEqual(@as(u32, 1), rig.reload.reloads());
}

const Console = struct {
    var severity: [8]std.log.Level = undefined;
    var scope: [8][32]u8 = undefined;
    var text: [8][host.agent.control.log_line_bytes]u8 = undefined;
    var len: [8]usize = undefined;
    var count: usize = 0;

    fn sink(level: std.log.Level, scope_name: []const u8, entry: []const u8) void {
        if (count == severity.len) return;
        severity[count] = level;
        @memcpy(scope[count][0..scope_name.len], scope_name);
        @memcpy(text[count][0..entry.len], entry);
        len[count] = entry.len;
        count += 1;
    }

    fn line(i: usize) []const u8 {
        return text[i][0..len[i]];
    }
};

test "a failed reload puts one error line in the dev console log and a later good one an info line" {
    if (comptime !enabled) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    rig.reload.driveFromHost();
    const previous = host.agent.control.logSink();
    defer host.agent.control.setLogSink(previous);
    Console.count = 0;
    host.agent.control.setLogSink(Console.sink);

    try rig.write("a.frag", "// first\n");
    const path = try rig.sourcePath("a.frag");
    defer std.testing.allocator.free(path);
    try rig.reload.watchMaterial(.{ .id = rig.id, .source = path, .compile_now = true });
    try rig.settle(0, 0);
    try std.testing.expectEqual(@as(usize, 1), Console.count);
    try std.testing.expectEqual(std.log.Level.info, Console.severity[0]);
    try std.testing.expect(std.mem.startsWith(u8, Console.line(0), "a: reloaded in "));

    try rig.write("a.frag", "BROKEN\n");
    try rig.settle(1, 0);
    try std.testing.expectEqual(@as(usize, 2), Console.count);
    try std.testing.expectEqual(std.log.Level.err, Console.severity[1]);
    try std.testing.expectEqualStrings("shader_reload", Console.scope[1][0.."shader_reload".len]);
    try std.testing.expect(std.mem.startsWith(u8, Console.line(1), "a: the previous shader keeps running: "));
    try std.testing.expect(std.mem.endsWith(u8, Console.line(1), ":3: 'boom' : syntax error"));

    try rig.write("a.frag", "// fixed\n");
    try rig.settle(1, 1);
    try std.testing.expectEqual(@as(usize, 3), Console.count);
    try std.testing.expectEqual(std.log.Level.info, Console.severity[2]);
}

test "watching refuses a missing source and an unregistered material, and a reload cannot change the sampler count" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.stub);
    defer rig.tearDown();
    const missing = try rig.sourcePath("nothing.frag");
    defer a.free(missing);
    try std.testing.expectError(error.FileNotFound, rig.reload.watchMaterial(.{ .id = rig.id, .source = missing }));
    try rig.write("real.frag", "// real\n");
    const real = try rig.sourcePath("real.frag");
    defer a.free(real);
    try std.testing.expectError(error.UnknownMaterial, rig.reload.watchMaterial(.{ .id = @enumFromInt(materials.first_custom + 5), .source = real }));
    try std.testing.expectEqual(@as(usize, 0), rig.reload.entries.items.len);

    // The registered material has one sampler: a shader declaring two is refused by the drawer.
    try std.testing.expectEqual(@as(?u8, 1), rig.drawer.inner.materialSamplers(rig.id));
    try std.testing.expectError(error.InvalidMaterial, rig.drawer.inner.reloadMaterial(rig.id, .{ .name = "m", .abi = materials.abi, .samplers = 2, .fragment = Rig.dummy, .fragment_array = Rig.dummy }));
}

test "without a host directory the reloader logs and does nothing, and init does not fail" {
    if (comptime !enabled) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.setUp(.none);
    defer rig.tearDown();
    try std.testing.expect(!rig.reload.active());
    // Even a source that does not exist is not an error while inert; the game starts regardless.
    try rig.reload.watchMaterial(.{ .id = rig.id, .source = "no/such.frag" });
    rig.reload.tick();
    try std.testing.expectEqual(@as(usize, 0), rig.reload.entries.items.len);
    try std.testing.expect(rig.reload.diagnostic() == null);
}

/// Waits (up to three seconds) until no process is left in the group `pgid`; a killed process counts until it is reaped.
fn expectGroupGone(pgid: i32) !void {
    for (0..600) |_| {
        if (std.c.errno(std.c.kill(-pgid, @enumFromInt(0))) == .SRCH) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.GroupStillAlive;
}

/// Ticks until the running compile has published its process group, and returns it.
fn runningGroup(rig: *Rig) !i32 {
    for (0..600) |_| {
        boundary();
        if (rig.reload.job) |job| {
            const pgid = job.pgid.load(.acquire);
            if (pgid > 0) return pgid;
        }
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NoCompileRunning;
}

test "a job abandoned before its spawn spawns nothing and publishes no group" {
    if (comptime !enabled) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = try processEnviron().createMap(a);
    defer env.deinit();
    // `deinit` abandons under the lock the worker takes around "abandoned? else spawn and publish": state 3 is what it leaves.
    var job: Impl.Job = .{ .entry = 0, .timeout_ns = std.time.ns_per_s, .state = .init(3) };
    try std.testing.expectError(error.Abandoned, Impl.compile(&job, a, std.testing.io, &env, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(i32, 0), job.pgid.load(.acquire));
}

test "a compile past its deadline, or running at deinit, has its whole process group killed" {
    if (comptime !enabled or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.setUp(.hang);
    defer rig.tearDown();
    rig.reload.driveFromHost();
    rig.reload.timeout_ns = 300 * std.time.ns_per_ms;
    try rig.write("h.frag", "// hangs\n");
    const path = try rig.sourcePath("h.frag");
    defer a.free(path);
    try rig.reload.watchMaterial(.{ .id = rig.id, .source = path, .compile_now = true });

    // The deadline: the compile fails with the timeout note and leaves no process behind.
    const timed_out = try runningGroup(&rig);
    try rig.settle(0, 0);
    try std.testing.expectEqual(@as(u32, 1), rig.reload.failures);
    try std.testing.expect(std.mem.endsWith(u8, rig.reload.diagnostic().?, ":0: shader compile timed out after 300 ms"));
    try expectGroupGone(timed_out);

    // `deinit` mid-compile: the group is killed at once, without waiting for the deadline.
    rig.reload.timeout_ns = 60 * std.time.ns_per_s;
    try rig.write("h.frag", "// hangs again\n");
    const abandoned = try runningGroup(&rig);
    const opts = rig.reload.opts;
    rig.reload.deinit();
    // An inert reloader for `tearDown`.
    rig.reload = .{ .gpa = a, .opts = opts, .io = std.Io.Threaded.global_single_threaded.io() };
    try expectGroupGone(abandoned);
}
