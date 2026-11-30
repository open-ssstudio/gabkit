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
};

const default_hz: u32 = 30;

pub fn hzOf(comptime Game: type) u32 {
    if (@hasDecl(Game, "config") and @hasField(@TypeOf(Game.config), "hz")) return Game.config.hz;
    return default_hz;
}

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

        fn context(self: *const Self) Ctx {
            const hz = comptime hzOf(Game);
            return .{
                .seed = self.seed,
                .ticks = self.tick_count,
                .hz = hz,
                .dt = 1.0 / @as(f32, @floatFromInt(hz)),
                .time = @as(f64, @floatFromInt(self.tick_count)) / @as(f64, @floatFromInt(hz)),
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
            };
            errdefer memory.releaseRuntime(gpa, world);
            if (@hasDecl(Game, "start")) {
                var ctx = self.context();
                try Game.start(world, &ctx);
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

        /// Replace the World, tick count and seed from an image with the default restore options (see `restoreWith`).
        pub fn restore(self: *Self, image: []const u8, report: *snapshot.Report) snapshot.RestoreError!void {
            return self.restoreWith(image, report, .{});
        }

        /// Replace the World, tick count and seed from an image, under `opts` (the restore budget and type-section
        /// limit). All or nothing: an image without a well-formed `gk.app` state is `BadImage`, and on any failure
        /// nothing changes.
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
