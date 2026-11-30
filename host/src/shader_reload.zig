//! Live shader reload for SDL hosts (docs/host.md "Live shaders"). Edit the GLSL source of a sprite material and the running
//! game shows the new look within a second, without a restart: the host watches the sources, recompiles a changed one with
//! `scripts/shaders.sh --material` (the pinned glslang and SPIRV-Cross) in a child process on a worker thread, and swaps the
//! material's pipelines at the next frame boundary (`Drawer.reloadMaterial`).
//!
//! Compiled in only with live control (`host.devtools.enabled`, the switch DevTools uses). Guard the use with
//! `if (comptime host.shader_reload.enabled)`; naming `Reload` in a build without it is a compile error, so a release build
//! carries none of this.
//!
//! - Covers sprite materials: the game's custom ones (`watchMaterial`, the source `addMaterialShader` was built from) and
//!   the host's built-in material shader (`watchBuiltin`, `shaders/sprite-material.frag`). Other built-in pipelines (post,
//!   3D, UI) are not reloadable yet.
//! - A compile error, or a pipeline that fails to build, changes nothing: the old shader keeps drawing and `diagnostic()`,
//!   `get shaders` (agent control) and the log carry file, line and message.
//! - Nothing allocates per frame while nothing changes: `tick` only stats a few files every `poll_ms`.
//! - Tools: GABKIT_GLSLANG and GABKIT_SPIRV_CROSS name built executables (or `Options.glslang` / `spirv_cross`); else the
//!   ones `shaders.sh` built under `host/artifacts/shader-build` are used when present.
//! - The GabKit host directory (`scripts/shaders.sh`, `shaders/material.glsl`) is `Options.host_dir`, else GABKIT_HOST_DIR, else
//!   the one these sources were compiled from when the game runs from it (the in-tree examples).
const std = @import("std");
const host = @import("../root.zig");
const sdl = host.sdl;
const drawer_mod = @import("gpu/drawer.zig");
const agent_mod = @import("agent/agent.zig");
const Watch = @import("file_watch.zig").Watch;

pub const enabled = @import("host_options").agent_control;

pub const Reload = if (enabled) Impl else @compileError("Live shaders are disabled; build the host with live control (the default for Debug)");

pub const Options = struct {
    drawer: *drawer_mod.Drawer,
    /// The GabKit `host` directory: `scripts/shaders.sh` and `shaders/material.glsl` are read from it.
    host_dir: ?[]const u8 = null,
    glslang: ?[]const u8 = null,
    spirv_cross: ?[]const u8 = null,
    /// Where compiled artifacts land, one folder per material. Relative to the working directory.
    work_dir: []const u8 = ".zig-cache/gk-live-shaders",
    /// Milliseconds between looks at the source files.
    poll_ms: u32 = 100,
};

pub const Material = struct {
    id: drawer_mod.MaterialId,
    /// The `.frag` the compiled material was built from.
    source: []const u8,
    /// `MaterialDesc.samplers` of the shader (the same number `addMaterialShader` got).
    samplers: u8 = 1,
    /// Compile at the first `tick` instead of waiting for an edit (the embedded build may be older than the source).
    compile_now: bool = false,
};

/// What went wrong, as the shader compiler said it. The strings are owned by the reloader.
pub const Diagnostic = struct {
    file: []const u8,
    line: u32,
    message: []const u8,
};

const max_watch = 8;
const suffixes = [_][]const u8{ ".frag.spv", ".frag.msl", "-array.frag.spv", "-array.frag.msl", "-straight.frag.spv", "-straight.frag.msl", "-straight-array.frag.spv", "-straight-array.frag.msl" };

const Impl = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    io: std.Io,
    host_dir: []u8,
    script: []u8,
    prelude: []u8,
    glslang: ?[]u8 = null,
    spirv_cross: ?[]u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    job: ?*Job = null,
    generation: u32 = 0,
    failures: u32 = 0,
    /// Formatted text of the newest failure, cleared when a reload lands.
    last_error: ?[]u8 = null,

    const Entry = struct {
        id: drawer_mod.MaterialId,
        name: []u8,
        source: []u8,
        out_dir: []u8,
        samplers: u8,
        watches: [max_watch]Watch = undefined,
        watch_paths: [max_watch]?[]u8 = @splat(null),
        watch_count: usize = 0,
        dirty: bool = false,
        compiles: u32 = 0,
        failures: u32 = 0,
        last_ms: u32 = 0,
        failure: ?Failure = null,
    };

    const Failure = struct {
        file: []u8,
        line: u32,
        message: []u8,
    };

    /// One compile on a worker thread. Everything the worker touches comes from `std.heap.smp_allocator`.
    const Job = struct {
        entry: usize,
        argv: []const []const u8,
        state: std.atomic.Value(u8) = .init(0),
        thread: std.Thread = undefined,
        ok: bool = false,
        output: []u8 = &.{},
        elapsed_ms: u32 = 0,
    };

    pub fn init(gpa: std.mem.Allocator, options: Options) !Impl {
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = try findHostDir(gpa, io, options.host_dir);
        errdefer gpa.free(dir);
        const script = try std.fmt.allocPrint(gpa, "{s}/scripts/shaders.sh", .{dir});
        errdefer gpa.free(script);
        const prelude = try std.fmt.allocPrint(gpa, "{s}/shaders/material.glsl", .{dir});
        errdefer gpa.free(prelude);
        var r: Impl = .{
            .gpa = gpa,
            .opts = options,
            .io = io,
            .host_dir = dir,
            .script = script,
            .prelude = prelude,
        };
        errdefer r.deinit();
        r.glslang = try r.tool(options.glslang, "GABKIT_GLSLANG", "/glslang/StandAlone/glslang");
        r.spirv_cross = try r.tool(options.spirv_cross, "GABKIT_SPIRV_CROSS", "/cross/spirv-cross");
        return r;
    }

    /// An explicit path, else the environment variable (the child inherits it, so nothing is passed), else the tool
    /// `shaders.sh` built in the host tree.
    fn tool(r: *Impl, explicit: ?[]const u8, comptime env: [:0]const u8, comptime built: []const u8) !?[]u8 {
        if (explicit) |path| return try r.gpa.dupe(u8, path);
        if (std.c.getenv(env) != null) return null;
        const path = try std.fmt.allocPrint(r.gpa, "{s}/artifacts/shader-build{s}", .{ r.host_dir, built });
        errdefer r.gpa.free(path);
        std.Io.Dir.cwd().access(r.io, path, .{}) catch {
            r.gpa.free(path);
            return null;
        };
        return path;
    }

    pub fn deinit(r: *Impl) void {
        if (r.job) |job| {
            job.thread.join();
            freeJob(job);
        }
        for (r.entries.items) |*e| {
            r.gpa.free(e.name);
            r.gpa.free(e.source);
            r.gpa.free(e.out_dir);
            for (e.watch_paths) |p| if (p) |path| r.gpa.free(path);
            r.clearFailure(e);
        }
        r.entries.deinit(r.gpa);
        if (r.glslang) |p| r.gpa.free(p);
        if (r.spirv_cross) |p| r.gpa.free(p);
        if (r.last_error) |t| r.gpa.free(t);
        r.gpa.free(r.script);
        r.gpa.free(r.prelude);
        r.gpa.free(r.host_dir);
    }

    /// Makes `get shaders` answer with the state of every watched material (agent control).
    pub fn attachAgent(r: *Impl, a: *agent_mod.Agent) !void {
        try a.registerQuery("shaders", r, queryShaders);
    }

    /// Watches the source of a registered custom material (`Drawer.registerMaterial`) and its includes. The slice is copied.
    pub fn watchMaterial(r: *Impl, material: Material) !void {
        const base = std.fs.path.basename(material.source);
        const name = try r.gpa.dupe(u8, if (std.mem.endsWith(u8, base, ".frag")) base[0 .. base.len - ".frag".len] else base);
        errdefer r.gpa.free(name);
        const source = try r.gpa.dupe(u8, material.source);
        errdefer r.gpa.free(source);
        const out_dir = try std.fmt.allocPrint(r.gpa, "{s}/{s}", .{ r.opts.work_dir, name });
        errdefer r.gpa.free(out_dir);
        try r.entries.append(r.gpa, .{ .id = material.id, .name = name, .source = source, .out_dir = out_dir, .samplers = material.samplers, .dirty = material.compile_now });
        errdefer _ = r.entries.pop();
        const e = &r.entries.items[r.entries.items.len - 1];
        try r.setWatches(e);
    }

    /// Watches the host's own `shaders/sprite-material.frag`, the shader behind `Material.flash`, `tint`, `outline`,
    /// `dissolve`, `palette` and `grayscale`. `enableMaterials` must have run.
    pub fn watchBuiltin(r: *Impl, compile_now: bool) !void {
        const source = try std.fmt.allocPrint(r.gpa, "{s}/shaders/sprite-material.frag", .{r.host_dir});
        defer r.gpa.free(source);
        try r.watchMaterial(.{ .id = .flash, .source = source, .samplers = 2, .compile_now = compile_now });
    }

    /// The watched files of `e`: its source, the prelude every material includes, and the other files the source includes.
    fn setWatches(r: *Impl, e: *Entry) !void {
        for (e.watch_paths[0..e.watch_count]) |p| if (p) |path| r.gpa.free(path);
        e.watch_count = 0;
        e.watch_paths = @splat(null);
        try r.addWatch(e, e.source);
        try r.addWatch(e, r.prelude);
        const text = std.Io.Dir.cwd().readFileAlloc(r.io, e.source, r.gpa, .limited(1 << 20)) catch return;
        defer r.gpa.free(text);
        const dir = std.fs.path.dirname(e.source) orelse ".";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const include = includeOf(line) orelse continue;
            if (std.mem.eql(u8, include, "material.glsl")) continue;
            const path = try std.fs.path.join(r.gpa, &.{ dir, include });
            defer r.gpa.free(path);
            r.addWatch(e, path) catch |err| switch (err) {
                error.TooManyIncludes => break,
                else => return err,
            };
        }
    }

    fn addWatch(r: *Impl, e: *Entry, path: []const u8) !void {
        if (e.watch_count == max_watch) return error.TooManyIncludes;
        const owned = try r.gpa.dupe(u8, path);
        e.watch_paths[e.watch_count] = owned;
        e.watches[e.watch_count] = .init(r.io, owned);
        e.watches[e.watch_count].interval_ns = @as(u64, r.opts.poll_ms) * std.time.ns_per_ms;
        e.watch_count += 1;
    }

    /// Call once per frame from the game's `tick`, outside the compose window. Looks at the files every `poll_ms`, starts a
    /// compile for a changed one and applies a finished compile.
    pub fn tick(r: *Impl) void {
        if (r.job) |job| if (job.state.load(.acquire) == 2) {
            r.job = null;
            r.finish(job);
        };
        const now = sdl.SDL_GetTicksNS();
        for (r.entries.items) |*e| {
            for (e.watches[0..e.watch_count]) |*w| {
                if (w.poll(r.io, now)) e.dirty = true;
            }
        }
        if (r.job != null) return;
        for (r.entries.items, 0..) |*e, i| {
            if (!e.dirty) continue;
            e.dirty = false;
            r.start(i);
            return;
        }
    }

    /// The newest unresolved failure as text (file:line: message), or null. A reload that lands clears it.
    pub fn diagnostic(r: *const Impl) ?[]const u8 {
        return r.last_error;
    }

    /// Reloads that landed.
    pub fn reloads(r: *const Impl) u32 {
        return r.generation;
    }

    fn start(r: *Impl, index: usize) void {
        const e = &r.entries.items[index];
        if ((r.glslang == null and std.c.getenv("GABKIT_GLSLANG") == null) or (r.spirv_cross == null and std.c.getenv("GABKIT_SPIRV_CROSS") == null)) {
            r.fail(e, "", "cannot compile: set GABKIT_GLSLANG and GABKIT_SPIRV_CROSS to built glslang and SPIRV-Cross (docs/host.md \"Live shaders\")");
            return;
        }
        const smp = std.heap.smp_allocator;
        const argv = r.buildArgv(smp, e) catch {
            r.fail(e, "", "out of memory");
            return;
        };
        const job = smp.create(Job) catch {
            freeArgv(smp, argv);
            smp.free(argv);
            r.fail(e, "", "out of memory");
            return;
        };
        job.* = .{ .entry = index, .argv = argv };
        job.thread = std.Thread.spawn(.{}, work, .{job}) catch |err| {
            freeJob(job);
            var buf: [96]u8 = undefined;
            r.fail(e, "", std.fmt.bufPrint(&buf, "cannot start the compile thread: {s}", .{@errorName(err)}) catch "cannot start the compile thread");
            return;
        };
        r.job = job;
    }

    /// `sh shaders.sh --material SOURCE --out DIR`, behind `env` when a tool path is set here rather than in the environment.
    fn buildArgv(r: *Impl, a: std.mem.Allocator, e: *const Entry) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        errdefer {
            freeArgv(a, argv.items);
            argv.deinit(a);
        }
        try argv.ensureUnusedCapacity(a, 9);
        if (r.glslang != null or r.spirv_cross != null) argv.appendAssumeCapacity(try a.dupe(u8, "env"));
        if (r.glslang) |p| argv.appendAssumeCapacity(try std.fmt.allocPrint(a, "GABKIT_GLSLANG={s}", .{p}));
        if (r.spirv_cross) |p| argv.appendAssumeCapacity(try std.fmt.allocPrint(a, "GABKIT_SPIRV_CROSS={s}", .{p}));
        for ([_][]const u8{ "sh", r.script, "--material", e.source, "--out", e.out_dir }) |arg| argv.appendAssumeCapacity(try a.dupe(u8, arg));
        return argv.toOwnedSlice(a);
    }

    fn freeArgv(a: std.mem.Allocator, argv: []const []const u8) void {
        for (argv) |arg| a.free(arg);
    }

    fn freeJob(job: *Job) void {
        const smp = std.heap.smp_allocator;
        freeArgv(smp, job.argv);
        smp.free(job.argv);
        smp.free(job.output);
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
            job.state.store(2, .release);
        }
        const result = std.process.run(smp, io, .{ .argv = job.argv }) catch |err| {
            job.output = std.fmt.allocPrint(smp, "cannot run the shader compiler: {s}", .{@errorName(err)}) catch &.{};
            return;
        };
        defer smp.free(result.stdout);
        defer smp.free(result.stderr);
        // glslang reports on stdout, `shaders.sh` and the tools' own failures on stderr.
        job.ok = result.term == .exited and result.term.exited == 0;
        if (job.ok) return;
        const joined = std.fmt.allocPrint(smp, "{s}\n{s}", .{ result.stdout, result.stderr }) catch return;
        job.output = joined;
    }

    fn finish(r: *Impl, job: *Job) void {
        defer freeJob(job);
        job.thread.join();
        const e = &r.entries.items[job.entry];
        e.last_ms = job.elapsed_ms;
        if (!job.ok) {
            r.fail(e, job.output, "the shader compiler failed");
            return;
        }
        r.apply(e) catch |err| {
            var buf: [128]u8 = undefined;
            r.fail(e, "", std.fmt.bufPrint(&buf, "the compiled shader was refused: {s}", .{@errorName(err)}) catch "the compiled shader was refused");
            return;
        };
        e.compiles += 1;
        r.generation += 1;
        r.clearFailure(e);
        if (r.last_error) |t| r.gpa.free(t);
        r.last_error = null;
        std.log.scoped(.shader_reload).info("{s}: reloaded in {d} ms", .{ e.name, job.elapsed_ms });
    }

    /// Reads the compiled variants and swaps them in. Allocates at the frame boundary only.
    fn apply(r: *Impl, e: *Entry) !void {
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
            .name = e.name,
            .abi = abi,
            .samplers = e.samplers,
            .fragment = .{ files[0], files[1] },
            .fragment_array = .{ files[2], files[3] },
            .fragment_straight = .{ files[4], files[5] },
            .fragment_straight_array = .{ files[6], files[7] },
        });
    }

    fn fail(r: *Impl, e: *Entry, output: []const u8, fallback: []const u8) void {
        r.failures += 1;
        e.failures += 1;
        r.clearFailure(e);
        const diag = parseDiagnostic(output) orelse Diagnostic{ .file = e.source, .line = 0, .message = firstLine(output, fallback) };
        const file = r.gpa.dupe(u8, diag.file) catch return;
        const message = r.gpa.dupe(u8, diag.message) catch {
            r.gpa.free(file);
            return;
        };
        e.failure = .{ .file = file, .line = diag.line, .message = message };
        const text = std.fmt.allocPrint(r.gpa, "{s}:{d}: {s}", .{ file, diag.line, message }) catch return;
        if (r.last_error) |old| r.gpa.free(old);
        r.last_error = text;
        std.log.scoped(.shader_reload).warn("{s}: the previous shader keeps running: {s}", .{ e.name, text });
    }

    fn clearFailure(r: *Impl, e: *Entry) void {
        if (e.failure) |f| {
            r.gpa.free(f.file);
            r.gpa.free(f.message);
        }
        e.failure = null;
    }

    fn queryShaders(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const r: *Impl = @ptrCast(@alignCast(userdata.?));
        try w.print("{{\"generation\":{d},\"failures\":{d},\"compiling\":{},\"error\":", .{ r.generation, r.failures, r.job != null });
        if (r.last_error) |t| try std.json.Stringify.encodeJsonString(t, .{}, w) else try w.writeAll("null");
        try w.writeAll(",\"materials\":[");
        for (r.entries.items, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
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

/// This process's environment, which the compiler's child inherits (GABKIT_GLSLANG, PATH for `sh` and python).
fn processEnviron() std.process.Environ {
    if (@import("builtin").os.tag == .windows) return .{ .block = .global };
    var n: usize = 0;
    const env = std.c.environ;
    while (env[n] != null) n += 1;
    return .{ .block = .{ .slice = env[0..n :null] } };
}

/// The host directory: explicit, GABKIT_HOST_DIR, or the one this file was compiled from (relative to the working directory).
fn findHostDir(gpa: std.mem.Allocator, io: std.Io, explicit: ?[]const u8) ![]u8 {
    if (explicit) |dir| return gpa.dupe(u8, dir);
    if (std.c.getenv("GABKIT_HOST_DIR")) |dir| return gpa.dupe(u8, std.mem.span(dir));
    const src = comptime @src().file;
    const root = std.fs.path.dirname(std.fs.path.dirname(src) orelse ".") orelse ".";
    const probe = try std.fmt.allocPrint(gpa, "{s}/scripts/shaders.sh", .{root});
    defer gpa.free(probe);
    std.Io.Dir.cwd().access(io, probe, .{}) catch return error.NoScript;
    return gpa.dupe(u8, root);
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

fn firstLine(output: []const u8, fallback: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len != 0) return line[0..@min(line.len, 240)];
    }
    return fallback;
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
    try std.testing.expectEqualStrings("sh: glslang: not found", firstLine("\n sh: glslang: not found\n", "x"));
}

test "include lines are found" {
    try std.testing.expectEqualStrings("a.glsl", includeOf("  #include \"a.glsl\"  ").?);
    try std.testing.expect(includeOf("// #include \"a.glsl\"") == null);
    try std.testing.expect(includeOf("#include <a>") == null);
}
