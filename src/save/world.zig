//! World saves in the envelope (E6): the `world` module (`gk_world.save`) and the App clock module `gk.app`
//! (GKIT-D106). Format: docs/formats/world-save.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gk_world = @import("gk_world");
const Doc = @import("doc.zig");
const migrate = @import("migrate.zig");
const module = @import("module.zig");
const shape = @import("shape.zig");

const save = gk_world.save;
pub const ApplyOptions = save.ApplyOptions;
pub const ApplyError = save.ApplyError;
pub const Clock = gk_world.app.Clock;

pub const WorldConfig = struct {
    /// Current version of the `world` module, >= 1. Bump it with a step only for what names cannot express: renames
    /// (`renamed`), added and dropped fields and widened types migrate by name with no step.
    version: u32 = 1,
    min_version: u32 = 1,
    /// Steps over the module's JSON, as for any module. A version below `version` with no step gets an empty one.
    steps: []const migrate.Step = &.{},
};

/// The `world` save module of `World`: `pub const RunSave = gk_save.WorldModule(World, .{ .version = 3 })`.
pub fn WorldModule(comptime W: type, comptime cfg: WorldConfig) type {
    const filled = comptime blk: {
        module.checkConfig("world", cfg.version, cfg.min_version, cfg.steps, false);
        var out: []const migrate.Step = cfg.steps;
        var v = cfg.min_version;
        while (v < cfg.version) : (v += 1) {
            const covered = for (cfg.steps) |s| {
                if (s.from == v) break true;
            } else false;
            if (!covered) out = out ++ [_]migrate.Step{.{ .from = v }};
        }
        break :blk out;
    };
    return struct {
        pub const World = W;
        pub const id = "world";
        pub const version = cfg.version;
        pub const min_version = cfg.min_version;
        pub const steps = filled;
        /// The saved view's signature (`gk_world.save.signature`): the shape lock holds its hash.
        pub const signature = save.signature(W);

        comptime {
            if (save.depth(W) > Doc.max_depth - Doc.data_outer)
                @compileError(std.fmt.comptimePrint("gk_save.WorldModule: the saved view of {s} nests {d} levels; module data may nest {d}", .{ @typeName(W), save.depth(W), Doc.max_depth - Doc.data_outer }));
        }

        pub fn lockEntry() shape.LockEntry {
            return .{ .id = id, .version = version, .shape = shape.hashOf(signature), .signature = signature };
        }
    };
}

/// The App clock module (GKIT-D106): the tick count and the run seed.
pub const AppModule = module.Module(Clock, .{ .id = "gk.app", .version = 1 });

/// Store `world`'s saved view as module `M` (a `WorldModule`), replacing any existing entry. `CorruptData` only when
/// the view nests deeper than module data may, which `WorldModule` rules out at compile time.
pub fn putWorld(d: *Doc, comptime M: type, world: *const M.World) Doc.PutError!void {
    var aw: std.Io.Writer.Allocating = .init(d.arena.child_allocator);
    defer aw.deinit();
    save.write(world, &aw.writer) catch return error.OutOfMemory;
    try d.putText(M.id, M.version, aw.written());
}

/// Migrate module `M` to its current version if needed, then apply it to `world` (`gk_world.save.apply`: all or
/// nothing, matched by name). False when the document has no such module. `gpa` is the World's allocator (the one
/// its App was given): the World's runtime-capacity containers are freed and allocated with it. It need not be the
/// document's.
pub fn applyWorld(d: *Doc, comptime M: type, gpa: Allocator, world: *M.World, report: *gk_world.RestoreReport, opts: ApplyOptions) (Doc.Error || ApplyError)!bool {
    const data = (try d.migrated(M)) orelse return false;
    try save.apply(gpa, data, world, report, opts);
    return true;
}

/// `app` as a `*gk_world.Ctx` or a `*gk_world.Headless(Game)`.
fn isCtx(comptime A: type) bool {
    return @typeInfo(A).pointer.child == gk_world.Ctx;
}

fn worldOf(comptime W: type, app: anytype) *W {
    if (comptime isCtx(@TypeOf(app))) return app.world(W);
    return app.world;
}

/// Store the World as module `M` and the App clock as `gk.app` (GKIT-D106). `app` is a game hook's `*Ctx` (any hook
/// that sees the World) or a headless App.
pub fn putApp(d: *Doc, comptime M: type, app: anytype) Doc.PutError!void {
    try putWorld(d, M, worldOf(M.World, app));
    try d.put(AppModule, app.clock());
}

pub const AppOptions = struct {
    on_field_error: gk_world.snapshot.OnFieldError = .fail,
    /// Restore the tick count and seed from `gk.app` (GKIT-D106). A document without `gk.app` is then `CorruptData`.
    clock: bool = true,
};

/// Apply module `M` to `app`'s World and, by default, restore the App clock from `gk.app`: all or nothing. False
/// when the document has no `M`. `app` is a headless App (`*gk_world.Headless(Game)`) or the `*Ctx` of the game's
/// `start`, whose clock the App takes over when `start` returns. With the clock restored, the Ctx of any other hook
/// panics, since the App would drop the clock; with `.clock = false` any hook's Ctx works (only the World changes).
/// The World's allocator comes from the App (`Headless.gpa`, `Ctx.gpa`), never the document.
pub fn applyApp(d: *Doc, comptime M: type, app: anytype, report: *gk_world.RestoreReport, opts: AppOptions) (Doc.Error || ApplyError)!bool {
    const gpa: Allocator = if (comptime isCtx(@TypeOf(app))) blk: {
        if (opts.clock and !app.starting) @panic("gk_save.applyApp: a Ctx restores the clock only in the game's start (another hook's Ctx is a copy the App drops); pass .clock = false to load the World alone");
        break :blk app.gpa orelse @panic("gk_save.applyApp: this Ctx has no World allocator (Ctx.gpa; Headless.context sets it)");
    } else app.gpa;
    if (d.find(M.id) == null) return false;
    var clock: ?Clock = null;
    if (opts.clock) {
        const parsed = (try d.get(AppModule, d.arena.child_allocator)) orelse return error.CorruptData;
        defer parsed.deinit();
        clock = parsed.value;
    }
    _ = try applyWorld(d, M, gpa, worldOf(M.World, app), report, .{ .on_field_error = opts.on_field_error });
    if (clock) |c| app.setClock(c);
    return true;
}

// -- tests ------------------------------------------------------------------------------------------------------------

const testing = std.testing;

const Mob = struct { hp: u32 = 0, born: u64 = 0 };
const Mobs = gk_world.Table(Mob, 64);
const Leader = struct { mob: Mobs.Id = .{} };

/// A small simulation whose ticks read the clock, a random stream kept in the World, and table ids.
const Sim = struct {
    pub const World = struct {
        pub const save = .{ .state, .mobs, .leader, .score };
        state: u64 = 0,
        mobs: Mobs = .{},
        leader: Leader = .{},
        score: u64 = 0,
        scratch: u32 = 0, // derived: not saved
    };

    fn next(w: *World) u64 {
        w.state ^= w.state << 13;
        w.state ^= w.state >> 7;
        w.state ^= w.state << 17;
        return w.state;
    }

    pub fn start(w: *World, ctx: *gk_world.Ctx) !void {
        w.state = ctx.seed | 1;
    }

    pub fn tick(w: *World, ctx: *gk_world.Ctx) !void {
        const r = next(w);
        if (r % 3 != 0 and w.mobs.count() < 60) {
            const id = try w.mobs.add(.{ .hp = @truncate(r % 100), .born = ctx.ticks });
            if (r % 5 == 0) w.leader.mob = id;
        }
        var it = w.mobs.rows();
        while (it.next()) |m| {
            m.hp.* +%= @truncate(r >> 32);
            if (m.hp.* % 7 == 0) it.removeCurrent();
        }
        w.score = w.score *% 31 +% ctx.ticks +% ctx.seed +% w.mobs.count();
        w.scratch = @truncate(r);
    }
};

const SimSave = WorldModule(Sim.World, .{ .version = 3, .min_version = 2 });

test "resume: 300 ticks, save, a new App, 300 more ticks equal a straight 600-tick run" {
    const gpa = testing.allocator;
    var straight = try gk_world.App.headless(gpa, .{ .seed = 7 }, Sim);
    defer straight.deinit();
    try straight.tick(600);

    var first = try gk_world.App.headless(gpa, .{ .seed = 7 }, Sim);
    defer first.deinit();
    try first.tick(300);
    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putApp(SimSave, &first);
    const bytes = try doc.write(gpa);
    defer gpa.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"gk.app\":{\"version\":1,\"data\":{\"ticks\":300,\"seed\":7}}") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "scratch") == null);

    // Another seed: the save brings back its own.
    var resumed = try gk_world.App.headless(gpa, .{ .seed = 99 }, Sim);
    defer resumed.deinit();
    var loaded = try Doc.parse(gpa, bytes);
    defer loaded.deinit();
    var report: gk_world.RestoreReport = .{};
    try testing.expect(try loaded.applyApp(SimSave, &resumed, &report, .{}));
    try testing.expect(report.isClean());
    try testing.expectEqual(@as(u64, 300), resumed.tick_count);
    try testing.expectEqual(@as(u64, 7), resumed.seed);
    try resumed.tick(300);
    try testing.expectEqual(straight.hash(), resumed.hash());
}

/// A game whose `start` loads the save given to it: the App takes the clock the Ctx carries back.
const LoadingSim = struct {
    pub const World = Sim.World;
    var pending: ?*Doc = null;
    pub fn start(w: *World, ctx: *gk_world.Ctx) !void {
        try Sim.start(w, ctx);
        if (pending) |d| {
            var report: gk_world.RestoreReport = .{};
            _ = try d.applyApp(SimSave, ctx, &report, .{});
        }
    }
    pub const tick = Sim.tick;
};

test "resume from start: the Ctx carries the saved clock to the App" {
    const gpa = testing.allocator;
    var first = try gk_world.App.headless(gpa, .{ .seed = 5 }, Sim);
    defer first.deinit();
    try first.tick(40);
    var doc = Doc.init(gpa);
    defer doc.deinit();
    var ctx = first.context();
    try doc.putApp(SimSave, &ctx);

    LoadingSim.pending = &doc;
    defer LoadingSim.pending = null;
    var resumed = try gk_world.App.headless(gpa, .{ .seed = 1 }, LoadingSim);
    defer resumed.deinit();
    try testing.expectEqual(@as(u64, 40), resumed.tick_count);
    try testing.expectEqual(@as(u64, 5), resumed.seed);
    try first.tick(10);
    try resumed.tick(10);
    try testing.expectEqual(first.hash(), resumed.hash());
}

test "applyApp: no world module is false; a missing gk.app fails unless the clock is not wanted" {
    const gpa = testing.allocator;
    var app = try gk_world.App.headless(gpa, .{ .seed = 3 }, Sim);
    defer app.deinit();
    try app.tick(5);
    var report: gk_world.RestoreReport = .{};
    var empty = Doc.init(gpa);
    defer empty.deinit();
    try testing.expect(!try empty.applyApp(SimSave, &app, &report, .{}));
    try testing.expect(!try empty.applyWorld(SimSave, gpa, app.world, &report, .{}));

    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putWorld(SimSave, app.world);
    const h = app.hash();
    try testing.expectError(error.CorruptData, doc.applyApp(SimSave, &app, &report, .{}));
    try testing.expectEqual(h, app.hash());
    try testing.expect(try doc.applyApp(SimSave, &app, &report, .{ .clock = false }));
    try testing.expectEqual(@as(u64, 5), app.tick_count);
}

test "world module: versions without a step migrate by name; the shape lock holds the saved view" {
    const gpa = testing.allocator;
    try testing.expectEqual(@as(usize, 1), SimSave.steps.len); // 2 -> 3, filled in
    try testing.expectEqual(@as(u32, 2), SimSave.steps[0].from);

    var app = try gk_world.App.headless(gpa, .{ .seed = 3 }, Sim);
    defer app.deinit();
    try app.tick(20);
    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putWorld(SimSave, app.world);
    doc.find("world").?.version = 2;
    var other = try gk_world.App.headless(gpa, .{ .seed = 3 }, Sim);
    defer other.deinit();
    var report: gk_world.RestoreReport = .{};
    try testing.expect(try doc.applyWorld(SimSave, gpa, other.world, &report, .{}));
    other.world.scratch = app.world.scratch; // not saved
    try testing.expectEqual(app.hash(), other.hash());
    try testing.expectEqual(@as(u32, 3), doc.find("world").?.version);

    doc.find("world").?.version = 1; // below min_version
    try testing.expectError(error.VersionMismatch, doc.applyWorld(SimSave, gpa, other.world, &report, .{}));

    // The lock entry is the saved view's signature: a field outside `save` is not part of it.
    const entry = SimSave.lockEntry();
    try testing.expectEqualStrings("world", entry.id);
    try testing.expectEqualStrings(gk_world.save.signature(Sim.World), entry.signature);
    try testing.expect(std.mem.indexOf(u8, entry.signature, "scratch") == null);
    const Wider = struct {
        pub const save = .{ .state, .mobs, .leader, .score };
        state: u64 = 0,
        mobs: Mobs = .{},
        leader: Leader = .{},
        score: u64 = 0,
        scratch: [8]u64 = @splat(0), // changed, but not saved
        extra: u8 = 0, // added, not saved
    };
    const Changed = struct {
        pub const save = .{ .state, .mobs, .leader, .score };
        state: u64 = 0,
        mobs: Mobs = .{},
        leader: Leader = .{},
        score: u32 = 0,
    };
    const lock = try shape.render(gpa, &.{entry});
    defer gpa.free(lock);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try testing.expect(try shape.check(gpa, lock, &.{WorldModule(Wider, .{ .version = 3, .min_version = 2 }).lockEntry()}, &aw.writer));
    try testing.expect(!try shape.check(gpa, lock, &.{WorldModule(Changed, .{ .version = 3, .min_version = 2 }).lockEntry()}, &aw.writer));
    try testing.expect(std.mem.indexOf(u8, aw.written(), "'world': shape changed but version is still 3") != null);
}

test "an edited save never panics and never half-applies: envelope depth and module damage" {
    const gpa = testing.allocator;
    var app = try gk_world.App.headless(gpa, .{ .seed = 11 }, Sim);
    defer app.deinit();
    try app.tick(50);
    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putApp(SimSave, &app);
    const bytes = try doc.write(gpa);
    defer gpa.free(bytes);
    const h = app.hash();

    // Nesting past the limit is refused before parsing, at any position.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendSlice(gpa, "{\"schemaVersion\":1,\"modules\":{\"world\":{\"version\":3,\"data\":{\"state\":");
    for (0..100_000) |_| try deep.append(gpa, '[');
    try testing.expectError(error.CorruptData, Doc.parse(gpa, deep.items));
    // Brackets inside strings do not count.
    try testing.expect(Doc.depthOk("[\"[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[\\\"\"]", 0));

    var rng: u64 = 0x1234;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..2_000) |_| {
        buf.clearRetainingCapacity();
        try buf.appendSlice(gpa, bytes);
        rng = rng *% 6364136223846793005 +% 1442695040888963407;
        const at: usize = @intCast((rng >> 33) % buf.items.len);
        buf.items[at] = "0123456789[]{}\",:-ex"[@intCast((rng >> 20) % 20)];
        var d = Doc.parse(gpa, buf.items) catch continue;
        defer d.deinit();
        var report: gk_world.RestoreReport = .{};
        _ = d.applyApp(SimSave, &app, &report, .{}) catch {
            try testing.expectEqual(h, app.hash());
            continue;
        };
        // An edit that still loads: put the good save back.
        var good = try Doc.parse(gpa, bytes);
        defer good.deinit();
        _ = try good.applyApp(SimSave, &app, &report, .{});
        try testing.expectEqual(h, app.hash());
    }
}

const Trail = struct { v: u64 = 0 };

/// A game whose World holds runtime-capacity containers, started with the App's allocator in `start`.
const RtSim = struct {
    pub const World = struct {
        pub const save = .all;
        state: u64 = 0,
        mobs: gk_world.TableOf(Mob, .runtime, .{ .warn = false }) = .{},
        trail: gk_world.ListOf(Trail, .runtime, .{ .warn = false }) = .{},
    };
    var pending: ?*Doc = null;

    pub fn start(w: *World, ctx: *gk_world.Ctx) !void {
        w.state = ctx.seed | 1;
        try w.mobs.start(ctx.gpa.?, 32);
        try w.trail.start(ctx.gpa.?, 16);
        if (pending) |d| {
            var report: gk_world.RestoreReport = .{};
            _ = try d.applyApp(RtSave, ctx, &report, .{});
        }
    }

    pub fn tick(w: *World, ctx: *gk_world.Ctx) !void {
        w.state ^= w.state << 13;
        w.state ^= w.state >> 7;
        w.state ^= w.state << 17;
        const r = w.state;
        if (w.mobs.count() < 30) _ = try w.mobs.add(.{ .hp = @truncate(r), .born = ctx.ticks });
        if (r % 4 == 0) {
            var it = w.mobs.rows();
            if (it.next() != null) it.removeCurrent();
        }
        if (w.trail.len() == 16) w.trail.clear();
        _ = try w.trail.push(.{ .v = r });
    }
};
const RtSave = WorldModule(RtSim.World, .{});

test "a load uses the World's allocator, never the document's" {
    const gpa = testing.allocator;
    var doc_gpa: std.heap.DebugAllocator(.{}) = .init;
    defer testing.expect(doc_gpa.deinit() == .ok) catch @panic("the document allocator leaked");

    var first = try gk_world.App.headless(gpa, .{ .seed = 9 }, RtSim);
    defer first.deinit();
    try first.tick(40);
    var doc = Doc.init(doc_gpa.allocator());
    defer doc.deinit();
    try doc.putApp(RtSave, &first);

    // On a headless App: its gpa frees the old containers and allocates the loaded ones.
    var second = try gk_world.App.headless(gpa, .{ .seed = 1 }, RtSim);
    defer second.deinit();
    try second.tick(3);
    var report: gk_world.RestoreReport = .{};
    try testing.expect(try doc.applyApp(RtSave, &second, &report, .{}));
    try testing.expectEqual(first.hash(), second.hash());

    // In `start`: the Ctx carries the App's gpa.
    RtSim.pending = &doc;
    defer RtSim.pending = null;
    var third = try gk_world.App.headless(gpa, .{ .seed = 2 }, RtSim);
    defer third.deinit();
    try testing.expectEqual(first.hash(), third.hash());
    const at_save = first.hash();
    try first.tick(25);
    try third.tick(25);
    try testing.expectEqual(first.hash(), third.hash());

    // applyWorld takes the World's allocator explicitly. `pending` is reset first, or `start` would load the save and
    // the call below would restore nothing new.
    RtSim.pending = null;
    var fourth = try gk_world.App.headless(gpa, .{ .seed = 3 }, RtSim);
    defer fourth.deinit();
    try testing.expect(fourth.hash() != at_save);
    try testing.expect(try doc.applyWorld(RtSave, gpa, fourth.world, &report, .{}));
    try testing.expectEqual(at_save, fourth.hash());
    try testing.expectEqual(@as(u64, 0), fourth.tick_count); // applyWorld leaves the clock alone
}

test "applyApp with .clock = false loads the World from any hook's Ctx" {
    const gpa = testing.allocator;
    var first = try gk_world.App.headless(gpa, .{ .seed = 9 }, RtSim);
    defer first.deinit();
    try first.tick(40);
    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putApp(RtSave, &first);

    var second = try gk_world.App.headless(gpa, .{ .seed = 5 }, RtSim);
    defer second.deinit();
    try second.tick(2);
    var ctx = second.context();
    try testing.expect(!ctx.starting); // not in `start`: restoring the clock here would panic
    var report: gk_world.RestoreReport = .{};
    try testing.expect(try doc.applyApp(RtSave, &ctx, &report, .{ .clock = false }));
    try testing.expectEqual(first.hash(), second.hash());
    try testing.expectEqual(@as(u64, 2), second.tick_count);
    try testing.expectEqual(@as(u64, 5), second.seed);
}

test "module data may nest max_depth - data_outer levels: what saves, loads" {
    const gpa = testing.allocator;
    const most = Doc.max_depth - Doc.data_outer;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..most) |_| try text.append(gpa, '[');
    try text.append(gpa, '1');
    for (0..most) |_| try text.append(gpa, ']');

    var doc = Doc.init(gpa);
    defer doc.deinit();
    try doc.putText("deep", 1, text.items);
    const bytes = try doc.write(gpa);
    defer gpa.free(bytes);
    var loaded = try Doc.parse(gpa, bytes);
    loaded.deinit();

    try text.insert(gpa, 0, '[');
    try text.append(gpa, ']');
    try testing.expectError(error.CorruptData, doc.putText("deeper", 1, text.items));
    try testing.expectError(error.CorruptData, doc.putText("bad", 1, "{"));
    try testing.expect(Doc.depthOk(text.items, 0));
    try testing.expect(!Doc.depthOk(text.items, Doc.data_outer));
    // The World module's nesting is checked when the module is declared.
    try testing.expect(gk_world.save.depth(Sim.World) <= most);
}
