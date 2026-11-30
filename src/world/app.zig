//! The headless App: a seed, a fixed tick, the World instance. `App.headless(gpa, .{ .seed = 42 }, Game)` runs the
//! game's `start` and `tick` with no SDL, for tests and simulations. The host App (E2) builds on the same contract.
//!
//! A game module declares `pub const World`, and optionally `pub const config = .{ .hz = 30 }`,
//! `pub const Streams = enum { ... }` (named rng streams, default one stream `main`),
//! `pub fn start(world: *World, ctx: *Ctx) !void` (once per new World, not after a restore) and
//! `pub fn tick(world: *World, ctx: *Ctx) !void`.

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

pub fn streamsOf(comptime Game: type) type {
    return if (@hasDecl(Game, "Streams")) Game.Streams else enum { main };
}

pub fn hzOf(comptime Game: type) u32 {
    if (@hasDecl(Game, "config") and @hasField(@TypeOf(Game.config), "hz")) return Game.config.hz;
    return default_hz;
}

/// What a hook sees besides the World.
pub fn Ctx(comptime Game: type) type {
    const Streams = streamsOf(Game);
    const n = @typeInfo(Streams).@"enum".field_names.len;
    return struct {
        const Self = @This();
        /// Ticks completed before this one.
        tick: u64,
        hz: u32,
        dt: f32,
        rngs: *[n]Rng,

        /// A seeded stream: `ctx.rng(.combat).below(10)`. Stream state is saved in the snapshot.
        pub inline fn rng(self: *Self, comptime stream: Streams) *Rng {
            return &self.rngs[@intFromEnum(stream)];
        }
    };
}

pub fn Headless(comptime Game: type) type {
    const World = Game.World;
    const Streams = streamsOf(Game);
    const n_streams = @typeInfo(Streams).@"enum".field_names.len;
    comptime registry.validate(World);

    return struct {
        const Self = @This();
        pub const Context = Ctx(Game);

        gpa: std.mem.Allocator,
        world: *World,
        seed: u64,
        tick_count: u64 = 0,
        rngs: [n_streams]Rng,
        gabkit_build: u64,
        game_build: u64,

        fn context(self: *Self) Context {
            const hz = comptime hzOf(Game);
            return .{ .tick = self.tick_count, .hz = hz, .dt = 1.0 / @as(f32, @floatFromInt(hz)), .rngs = &self.rngs };
        }

        fn seedStreams(seed: u64) [n_streams]Rng {
            var out: [n_streams]Rng = undefined;
            inline for (@typeInfo(Streams).@"enum".field_names, 0..) |name, i| out[i] = Rng.init(seed +% gk_hash.fnv64(name));
            return out;
        }

        pub fn init(gpa: std.mem.Allocator, opts: Options) !Self {
            const world = try gpa.create(World);
            errdefer gpa.destroy(world);
            world.* = .{};
            var self: Self = .{
                .gpa = gpa,
                .world = world,
                .seed = opts.seed,
                .rngs = seedStreams(opts.seed),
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
        const app_state_len = 8 + 8 + n_streams * 32;

        fn encodeState(self: *const Self, out: *[app_state_len]u8) void {
            std.mem.writeInt(u64, out[0..8], self.tick_count, .little);
            std.mem.writeInt(u64, out[8..16], self.seed, .little);
            for (self.rngs, 0..) |r, i| out[16 + i * 32 ..][0..32].* = r.save();
        }

        /// The image of the World plus tick count and rng streams.
        pub fn writeSnapshot(self: *const Self, out: []u8) error{BufferTooSmall}![]u8 {
            var st: [app_state_len]u8 = undefined;
            self.encodeState(&st);
            const states = [_]snapshot.State{.{ .name = app_state, .bytes = &st }};
            return snapshot.write(self.world, out, .{ .gabkit_build = self.gabkit_build, .game_build = self.game_build, .states = &states });
        }

        pub fn writeSnapshotAlloc(self: *const Self, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
            var st: [app_state_len]u8 = undefined;
            self.encodeState(&st);
            const states = [_]snapshot.State{.{ .name = app_state, .bytes = &st }};
            return snapshot.writeAlloc(gpa, self.world, .{ .gabkit_build = self.gabkit_build, .game_build = self.game_build, .states = &states });
        }

        /// Replace the World, tick count and rng streams from an image. On failure nothing changes.
        pub fn restore(self: *Self, image: []const u8, report: *snapshot.Report) snapshot.RestoreError!void {
            const info = try snapshot.restore(self.gpa, image, self.world, report);
            const st = info.state(app_state) orelse return;
            if (st.len != app_state_len) return;
            self.tick_count = std.mem.readInt(u64, st[0..8], .little);
            self.seed = std.mem.readInt(u64, st[8..16], .little);
            for (&self.rngs, 0..) |*r, i| r.* = Rng.load(st[16 + i * 32 ..][0..32].*);
        }
    };
}

pub const App = struct {
    pub fn headless(gpa: std.mem.Allocator, opts: Options, comptime Game: type) !Headless(Game) {
        return Headless(Game).init(gpa, opts);
    }
};
