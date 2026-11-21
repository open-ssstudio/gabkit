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

/// std's ZON parser recurses per level and overflows its stack on deeply nested input, so the source is refused
/// beyond this many `{` levels before it is parsed. Real effects nest to about a dozen (sub-emitters included).
pub const max_nesting = 64;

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
    if (tooDeep(source)) |at| {
        report.print("{s}:{d}:{d}: error: nesting is deeper than {d} levels\n", .{ label, at[0], at[1], max_nesting }) catch {};
        return error.ParseZon;
    }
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

/// Line and column (1-based) of the first `{` that nests deeper than `max_nesting`, skipping comments and strings.
fn tooDeep(source: []const u8) ?[2]usize {
    var depth: usize = 0;
    var line: usize = 1;
    var col: usize = 0;
    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        col += 1;
        switch (c) {
            '\n' => {
                line += 1;
                col = 0;
            },
            '/' => if (i + 1 < source.len and source[i + 1] == '/') {
                while (i + 1 < source.len and source[i + 1] != '\n') i += 1;
            },
            '"' => {
                while (i + 1 < source.len and source[i + 1] != '"' and source[i + 1] != '\n') {
                    i += 1;
                    if (source[i] == '\\' and i + 1 < source.len) i += 1;
                }
                if (i + 1 < source.len and source[i + 1] == '"') i += 1;
            },
            '{' => {
                depth += 1;
                if (depth > max_nesting) return .{ line, col };
            },
            '}' => depth -|= 1,
            else => {},
        }
    }
    return null;
}

/// Polls one effect file and swaps in its new definition.
///
/// Policy: a swap affects only later plays. Emitters already running keep the old definition until they finish; the
/// watcher keeps that generation alive until `collect` sees no emitter tagged with its owner. Play through `play`
/// so emitters carry the tag (it takes no `owner`: the tag is the watcher's). A file that cannot be read, parsed or
/// validated keeps the current definition and is reported once per change.
pub const Watcher = struct {
    gpa: Allocator,
    io: std.Io,
    /// Owned copy.
    path: []u8,
    options: LoadOptions,
    current: *Loaded,
    /// Per-watcher id in the high 16 bits of every owner tag, so watchers sharing a system never collide.
    id: u16,
    /// Counts up from 1 with each successful load; the low 16 bits of the owner tag.
    generation: u16 = 1,
    retired: std.ArrayList(Retired) = .empty,
    stamp: Stamp,
    since_poll: f32 = 0,
    /// The file could not be read at the last poll (already reported).
    unreadable: bool = false,

    const Retired = struct { loaded: *Loaded, owner: u32 };
    const Stamp = struct { mtime: i96, size: u64 };
    pub const poll_interval: f32 = 1.0;

    /// `System.PlayOptions` without `owner`.
    pub const PlayOptions = struct {
        seed: ?u64 = null,
        scale: f32 = 1,
        tint: @import("value.zig").Color = .{ 1, 1, 1, 1 },
    };

    var next_id = std.atomic.Value(u32).init(1);

    /// Loads `path` once. A failure is reported to `report` and returned.
    pub fn init(gpa: Allocator, io: std.Io, path: []const u8, report: *std.Io.Writer, o: LoadOptions) !Watcher {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        const read = readFile(gpa, io, owned) catch |err| {
            report.print("{s}: error: cannot read the file: {s}\n", .{ path, @errorName(err) }) catch {};
            return err;
        };
        defer gpa.free(read.source);
        const loaded = try load(gpa, owned, read.source, report, o);
        return .{
            .gpa = gpa,
            .io = io,
            .path = owned,
            .options = o,
            .current = loaded,
            .id = @intCast(next_id.fetchAdd(1, .monotonic) % 65535 + 1),
            .stamp = read.stamp,
        };
    }

    pub fn deinit(w: *Watcher) void {
        for (w.retired.items) |r| r.loaded.deinit(w.gpa);
        w.retired.deinit(w.gpa);
        w.current.deinit(w.gpa);
        w.gpa.free(w.path);
    }

    /// The current definition. The pointer is valid only until the next `update` that returns true and while
    /// emitters using it are tagged: prefer `play`, which tags them.
    pub fn effect(w: *const Watcher) *const Effect {
        return &w.current.effect;
    }

    fn tag(w: *const Watcher) u32 {
        return @as(u32, w.id) << 16 | w.generation;
    }

    /// Plays the current definition on `sys`, tagged with this watcher and generation.
    pub fn play(w: *const Watcher, sys: *system.System, at: [2]f32, o: PlayOptions) system.Handle {
        return sys.play(&w.current.effect, at, .{ .seed = o.seed, .scale = o.scale, .tint = o.tint, .owner = w.tag() });
    }

    /// Call every frame with the frame time. Looks at the file at most once per `poll_interval`. Returns true when
    /// a new definition took over.
    pub fn update(w: *Watcher, dt: f32, report: *std.Io.Writer) bool {
        w.since_poll += dt;
        if (w.since_poll < poll_interval) return false;
        w.since_poll = 0;
        const read = readFile(w.gpa, w.io, w.path) catch |err| {
            if (!w.unreadable) report.print("{s}: error: cannot read the file: {s}\n", .{ w.path, @errorName(err) }) catch {};
            w.unreadable = true;
            return false;
        };
        defer w.gpa.free(read.source);
        w.unreadable = false;
        if (std.meta.eql(read.stamp, w.stamp)) return false;
        w.stamp = read.stamp;
        const loaded = load(w.gpa, w.path, read.source, report, w.options) catch return false;
        w.retired.append(w.gpa, .{ .loaded = w.current, .owner = w.tag() }) catch {
            loaded.deinit(w.gpa);
            return false;
        };
        w.current = loaded;
        w.generation +%= 1;
        if (w.generation == 0) w.generation = 1;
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
        const source = try dir.readFileAllocOptions(io, path, gpa, .limited(1 << 20), .of(u8), 0);
        return .{ .source = source, .stamp = .{ .mtime = stat.mtime.nanoseconds, .size = stat.size } };
    }
};
