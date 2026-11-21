//! Run-time loading and hot reload of effect `.zon` files (desktop development). Shipping code imports the same type
//! at compile time instead: `const hit_spark: Effect = @import("hit_spark.zon");`, which needs none of this.
//!
//! Allocation happens only when a file loads. A `Loaded` owns an arena holding the parsed effect, and its address
//! is stable, so emitters may point into it.

const std = @import("std");
const anim = @import("gk_anim");
const Effect = @import("effect.zig").Effect;
const system = @import("system.zig");
const validate_mod = @import("validate.zig");

const Allocator = std.mem.Allocator;

pub const LoadError = error{ OutOfMemory, ParseZon, InvalidEffect };

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    effect: Effect,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        l.arena.deinit();
        gpa.destroy(l);
    }
};

pub const LoadOptions = struct {
    sprites: ?anim.SpriteSet = null,
};

/// Parses and validates `source`. On failure `report` gets one diagnostic: `label:line:col: error: ...` for a ZON
/// syntax or type error, or `label: error: field: reason` for a value that fails `validate`.
pub fn load(gpa: Allocator, label: []const u8, source: [:0]const u8, report: *std.Io.Writer, o: LoadOptions) LoadError!*Loaded {
    const l = try gpa.create(Loaded);
    errdefer gpa.destroy(l);
    l.arena = .init(gpa);
    errdefer l.arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    l.effect = std.zon.parse.fromSlice(Effect, .{
        .gpa = gpa,
        .arena = l.arena.allocator(),
        .source = source,
        .diagnostics = &diag,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            report.print("{f}\n", .{diag.fmt(label)}) catch {};
            return error.ParseZon;
        },
    };
    var why: validate_mod.Diagnostic = .{};
    validate_mod.validate(&l.effect, .{ .sprites = o.sprites, .diag = &why }) catch {
        report.print("{s}: error: {s}\n", .{ label, why.message() }) catch {};
        return error.InvalidEffect;
    };
    return l;
}

/// Polls one effect file and swaps in its new definition.
///
/// Policy: a swap affects only later plays. Emitters already running keep the old definition until they finish; the
/// watcher keeps that generation alive until `collect` sees no emitter tagged with its owner. Play through `play` so
/// emitters carry the tag. A file that fails to parse or validate keeps the current definition and reports once per
/// change.
pub const Watcher = struct {
    gpa: Allocator,
    io: std.Io,
    /// Owned copy.
    path: []u8,
    options: LoadOptions,
    current: *Loaded,
    /// Owner tag of `current`; counts up from 1 with each successful load.
    generation: u32 = 1,
    retired: std.ArrayList(Retired) = .empty,
    stamp: Stamp,
    since_poll: f32 = 0,

    const Retired = struct { loaded: *Loaded, owner: u32 };
    const Stamp = struct { mtime: i96, size: u64 };
    pub const poll_interval: f32 = 1.0;

    /// Loads `path` once. A failure is returned after it was reported.
    pub fn init(gpa: Allocator, io: std.Io, path: []const u8, report: *std.Io.Writer, o: LoadOptions) !Watcher {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        const read = try readFile(gpa, io, owned);
        defer gpa.free(read.source);
        const loaded = try load(gpa, owned, read.source, report, o);
        return .{ .gpa = gpa, .io = io, .path = owned, .options = o, .current = loaded, .stamp = read.stamp };
    }

    pub fn deinit(w: *Watcher) void {
        for (w.retired.items) |r| r.loaded.deinit(w.gpa);
        w.retired.deinit(w.gpa);
        w.current.deinit(w.gpa);
        w.gpa.free(w.path);
    }

    pub fn effect(w: *const Watcher) *const Effect {
        return &w.current.effect;
    }

    /// `System.play` with the current definition, tagged with its generation.
    pub fn play(w: *const Watcher, sys: *system.System, at: [2]f32, o: system.PlayOptions) system.Handle {
        var tagged = o;
        tagged.owner = w.generation;
        return sys.play(&w.current.effect, at, tagged);
    }

    /// Call every frame with the frame time. Looks at the file at most once per `poll_interval`. Returns true when
    /// a new definition took over.
    pub fn update(w: *Watcher, dt: f32, report: *std.Io.Writer) bool {
        w.since_poll += dt;
        if (w.since_poll < poll_interval) return false;
        w.since_poll = 0;
        const stat = std.Io.Dir.cwd().statFile(w.io, w.path, .{}) catch return false;
        const stamp: Stamp = .{ .mtime = stat.mtime.nanoseconds, .size = stat.size };
        if (std.meta.eql(stamp, w.stamp)) return false;
        const read = readFile(w.gpa, w.io, w.path) catch return false;
        defer w.gpa.free(read.source);
        w.stamp = read.stamp;
        const loaded = load(w.gpa, w.path, read.source, report, w.options) catch return false;
        w.retired.append(w.gpa, .{ .loaded = w.current, .owner = w.generation }) catch {
            loaded.deinit(w.gpa);
            return false;
        };
        w.current = loaded;
        w.generation += 1;
        return true;
    }

    /// Frees retired definitions no emitter of `sys` uses any more.
    pub fn collect(w: *Watcher, sys: *const system.System) void {
        var i: usize = 0;
        while (i < w.retired.items.len) {
            const r = w.retired.items[i];
            if (sys.ownerAlive(r.owner)) {
                i += 1;
                continue;
            }
            r.loaded.deinit(w.gpa);
            _ = w.retired.swapRemove(i);
        }
    }

    const Read = struct { source: [:0]u8, stamp: Stamp };

    fn readFile(gpa: Allocator, io: std.Io, path: []const u8) !Read {
        const dir = std.Io.Dir.cwd();
        const stat = try dir.statFile(io, path, .{});
        const bytes = try dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        const source = try gpa.allocSentinel(u8, bytes.len, 0);
        @memcpy(source, bytes);
        return .{ .source = source, .stamp = .{ .mtime = stat.mtime.nanoseconds, .size = stat.size } };
    }
};
