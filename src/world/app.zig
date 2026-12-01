//! The headless App: a seed, a fixed tick, the World instance. `App.headless(gpa, .{ .seed = 42 }, Game)` runs the
//! game's `start` and `tick` with no SDL, for tests and simulations. The host App (E2) builds on the same contract.
//!
//! A game module declares `pub const World`, and optionally `pub const config = .{ .hz = 30 }`,
//! `pub fn start(world: *World, ctx: *Ctx) !void` (once per new World, not after a restore) and
//! `pub fn tick(world: *World, ctx: *Ctx) !void`. Random streams are not the App's: keep each `Rng` in the World
//! (`world.loot = ctx.rng(.loot)` in `start`), so snapshots carry it.

const std = @import("std");
const gk_hash = @import("gk_hash");
const Rng = @import("gk_rng").Rng;
const registry = @import("registry.zig");
const snapshot = @import("snapshot.zig");
const memory = @import("memory.zig");

pub const Options = struct {
    seed: u64 = 0,
    gabkit_build: u64 = 0,
    game_build: u64 = 0,
    /// Ticks per second; the game's `config.hz` (30 when it declares none) when null.
    hz: ?u32 = null,
    /// What `ctx.get` reaches in this run (the host App's plugins); null for a plain headless run.
    ext: ?*const Ext = null,
};

const default_hz: u32 = 30;

pub fn hzOf(comptime Game: type) u32 {
    if (@hasDecl(Game, "config") and @hasField(@TypeOf(Game.config), "hz")) return Game.config.hz;
    return default_hz;
}

/// A comptime-unique key per type: the address of a per-type variable.
pub const TypeId = *const anyopaque;

pub fn typeId(comptime T: type) TypeId {
    return &struct {
        const tag = T;
        var unique: u8 = 0;
    }.unique;
}

/// How a host App lets a hook reach what the core cannot name (plugins, the host context): `get` returns the object
/// registered under `id`, or null. `ptr` is the host's own and is passed back unchanged.
pub const Ext = struct {
    ptr: *anyopaque,
    get: *const fn (ptr: *anyopaque, id: TypeId) ?*anyopaque,
};

/// The App clock a save keeps beside the World (GKIT-D106, the `gk.app` module): ticks completed and the run seed.
pub const Clock = struct {
    ticks: u64 = 0,
    seed: u64 = 0,
};

/// What a hook sees besides the World.
pub const Ctx = struct {
    /// The run seed.
    seed: u64,
    /// Ticks completed before this one: inside a tick, the index of that tick.
    ticks: u64 = 0,
    /// Ticks per second.
    hz: u32 = default_hz,
    /// The fixed tick length in seconds.
    dt: f32 = 1.0 / @as(f32, default_hz),
    /// Simulated seconds: `ticks / hz`.
    time: f64 = 0,
    /// How far this frame is into the next tick, 0 to 1, for interpolating drawn positions. The host App sets it
    /// before `frame`; it is 0 everywhere else (headless, `start`, `tick`).
    alpha: f32 = 0,
    /// Real seconds since the previous drawn frame, for presentation work in `frame` hooks (a UI tween); never for
    /// game rules, which use `dt`. The host App sets it before `frame`; 0 everywhere else, like `alpha`.
    frame_dt: f32 = 0,
    /// The host's extension, null in a plain headless run.
    ext: ?*const Ext = null,
    /// The World the App owns and its type id, type-erased so plugins stay World-agnostic; `Headless.context` sets
    /// them. Read it with `ctx.world(W)`. The engine clears the pointer in the Ctx a `draw` or `present` hook sees.
    world_ptr: ?*anyopaque = null,
    world_id: ?TypeId = null,
    /// The allocator of the App's World (its runtime-capacity containers); `Headless.context` sets it. A save load
    /// frees and allocates the World's storage with it.
    gpa: ?std.mem.Allocator = null,
    /// Set only in the Ctx the game's `start` gets: the one Ctx whose clock (`setClock`) the App takes over.
    starting: bool = false,

    /// What the host registered for `T`, or null: null unless `Options.ext` gives one (a plain
    /// headless run gives none). In the engine `T` is a plugin type (the result is its `State`) or a registered state type. A type with
    /// a `State` declaration stands for that state.
    pub fn get(ctx: *const Ctx, comptime T: type) ?*Target(T) {
        const ext = ctx.ext orelse return null;
        const found = ext.get(ext.ptr, typeId(T)) orelse return null;
        return @ptrCast(@alignCast(found));
    }

    /// The App's World as `*W`. `W` is checked against the World's type id and a wrong type panics (in every build: a
    /// mistyped pointer would corrupt the World). Panics too where there is no World: before the App has one, and in
    /// a `draw` or `present` hook's `f.ctx`, which has it cleared so drawing cannot write the simulation; those hooks
    /// read it as `f.readWorld(W)`, a `*const W`.
    pub fn world(ctx: *const Ctx, comptime W: type) *W {
        const ptr = ctx.world_ptr orelse @panic("ctx.world: no World here (a draw or present hook reads it with Frame.readWorld)");
        if (ctx.world_id != typeId(W)) @panic("ctx.world: wrong World type " ++ @typeName(W));
        return @ptrCast(@alignCast(ptr));
    }

    fn Target(comptime T: type) type {
        return switch (@typeInfo(T)) {
            .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "State")) T.State else T,
            else => T,
        };
    }

    /// The App clock: ticks completed and the seed.
    pub fn clock(ctx: *const Ctx) Clock {
        return .{ .ticks = ctx.ticks, .seed = ctx.seed };
    }

    /// Set the clock, and `time` with it. Only in a game's `start` (a loaded save), where the App takes it over once
    /// `start` returns: the run goes on from that tick and seed. Any other hook's Ctx is a copy the App drops, so a
    /// call there panics instead of losing the clock.
    pub fn setClock(ctx: *Ctx, c: Clock) void {
        if (!ctx.starting) @panic("ctx.setClock: only in the game's start; elsewhere the App drops the Ctx (set the clock on the App)");
        ctx.ticks = c.ticks;
        ctx.seed = c.seed;
        ctx.time = @as(f64, @floatFromInt(c.ticks)) / @as(f64, @floatFromInt(ctx.hz));
    }

    /// A generator for the named stream, by value: `var r = ctx.rng(.loot)`. It is seeded `seed ^ fnv64(name)`, so
    /// the same seed and name always give the same sequence and different names give independent ones. The state
    /// is the caller's to keep, normally in a World field (`gk.Rng` is plain data).
    pub fn rng(ctx: *const Ctx, comptime name: anytype) Rng {
        return Rng.init(ctx.seed ^ comptime gk_hash.fnv64(@tagName(name)));
    }
};

pub fn Headless(comptime Game: type) type {
    const World = Game.World;
    comptime registry.validate(World);

    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        world: *World,
        seed: u64,
        tick_count: u64 = 0,
        gabkit_build: u64,
        game_build: u64,
        hz: u32,
        ext: ?*const Ext,

        /// The Ctx for the next hook call (a fresh value each time; `alpha` is 0).
        pub fn context(self: *const Self) Ctx {
            return .{
                .seed = self.seed,
                .ticks = self.tick_count,
                .hz = self.hz,
                .dt = 1.0 / @as(f32, @floatFromInt(self.hz)),
                .time = @as(f64, @floatFromInt(self.tick_count)) / @as(f64, @floatFromInt(self.hz)),
                .ext = self.ext,
                .world_ptr = self.world,
                .world_id = typeId(World),
                .gpa = self.gpa,
            };
        }

        pub fn init(gpa: std.mem.Allocator, opts: Options) !Self {
            const world = try gpa.create(World);
            errdefer gpa.destroy(world);
            world.* = .{};
            var self: Self = .{
                .gpa = gpa,
                .world = world,
                .seed = opts.seed,
                .gabkit_build = opts.gabkit_build,
                .game_build = opts.game_build,
                .hz = opts.hz orelse hzOf(Game),
                .ext = opts.ext,
            };
            errdefer memory.releaseRuntime(gpa, world);
            if (@hasDecl(Game, "start")) {
                var ctx = self.context();
                ctx.starting = true;
                try Game.start(world, &ctx);
                // A `start` that loaded a save set the clock it saved (`Ctx.setClock`).
                self.tick_count = ctx.ticks;
                self.seed = ctx.seed;
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            memory.releaseRuntime(self.gpa, self.world);
            self.gpa.destroy(self.world);
        }

        /// Run `n` fixed ticks. A hook error stops the run with the tick count at the failed tick.
        pub fn tick(self: *Self, n: u32) !void {
            for (0..n) |_| {
                if (@hasDecl(Game, "tick")) {
                    var ctx = self.context();
                    try Game.tick(self.world, &ctx);
                }
                self.tick_count += 1;
            }
        }

        /// The App clock: ticks completed and the seed (GKIT-D106).
        pub fn clock(self: *const Self) Clock {
            return .{ .ticks = self.tick_count, .seed = self.seed };
        }

        pub fn setClock(self: *Self, c: Clock) void {
            self.tick_count = c.ticks;
            self.seed = c.seed;
        }

        /// The world hash: the same calls in the same order from the same seed give the same value.
        pub fn hash(self: *const Self) u64 {
            return snapshot.hash(self.world);
        }

        const app_state = "gk.app";
        const app_state_len = 8 + 8;

        fn encodeState(self: *const Self, out: *[app_state_len]u8) void {
            std.mem.writeInt(u64, out[0..8], self.tick_count, .little);
            std.mem.writeInt(u64, out[8..16], self.seed, .little);
        }

        /// The image of the World plus tick count and seed.
        pub fn writeSnapshot(self: *const Self, out: []u8) snapshot.WriteError![]u8 {
            var st: [app_state_len]u8 = undefined;
            self.encodeState(&st);
            const states = [_]snapshot.State{.{ .name = app_state, .bytes = &st }};
            return snapshot.write(self.world, out, .{ .gabkit_build = self.gabkit_build, .game_build = self.game_build, .states = &states });
        }

        pub fn writeSnapshotAlloc(self: *const Self, gpa: std.mem.Allocator) (std.mem.Allocator.Error || error{ImageTooLarge})![]u8 {
            var st: [app_state_len]u8 = undefined;
            self.encodeState(&st);
            const states = [_]snapshot.State{.{ .name = app_state, .bytes = &st }};
            return snapshot.writeAlloc(gpa, self.world, .{ .gabkit_build = self.gabkit_build, .game_build = self.game_build, .states = &states });
        }

        /// `writeSnapshotAlloc` with `extra` state entries after `gk.app` (names other than "gk.app"; the live restart stores its window there).
        pub fn writeSnapshotAllocWith(self: *const Self, gpa: std.mem.Allocator, extra: []const snapshot.State) (std.mem.Allocator.Error || error{ImageTooLarge})![]u8 {
            var st: [app_state_len]u8 = undefined;
            self.encodeState(&st);
            const states = try gpa.alloc(snapshot.State, extra.len + 1);
            defer gpa.free(states);
            states[0] = .{ .name = app_state, .bytes = &st };
            for (extra, states[1..]) |e, *d| {
                std.debug.assert(!std.mem.eql(u8, e.name, app_state));
                d.* = e;
            }
            return snapshot.writeAlloc(gpa, self.world, .{ .gabkit_build = self.gabkit_build, .game_build = self.game_build, .states = states });
        }

        /// Replace the World, tick count and seed from an image with the default restore options (see `restoreWith`).
        pub fn restore(self: *Self, image: []const u8, report: *snapshot.Report) snapshot.RestoreError!void {
            return self.restoreWith(image, report, .{});
        }

        /// Replace the World, tick count and seed from an image, under `opts` (the restore budget and type-section
        /// limit). All or nothing: an image without a well-formed `gk.app` state is `BadImage`, and on any failure
        /// nothing changes. The exception is `opts.on_field_error = .default`, where a field that cannot migrate resets
        /// to its default (listed in `report.reset`) instead of failing the restore.
        pub fn restoreWith(self: *Self, image: []const u8, report: *snapshot.Report, opts: snapshot.RestoreOptions) snapshot.RestoreError!void {
            const st = (try snapshot.inspect(image)).state(app_state) orelse return error.BadImage;
            if (st.len != app_state_len) return error.BadImage;
            _ = try snapshot.restoreWith(self.gpa, image, self.world, report, opts);
            self.tick_count = std.mem.readInt(u64, st[0..8], .little);
            self.seed = std.mem.readInt(u64, st[8..16], .little);
        }
    };
}

pub const App = struct {
    pub fn headless(gpa: std.mem.Allocator, opts: Options, comptime Game: type) !Headless(Game) {
        return Headless(Game).init(gpa, opts);
    }
};
