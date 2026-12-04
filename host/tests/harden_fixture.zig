//! The fixture of `zig build test-harden` (docs/host.md "Hardened builds"): a game on the engine App with names that exist only
//! here, built hardened. The test checks that the stripped binary holds none of the unsaved or error or log names and that a
//! forced failure decodes with `gk-crash`; the test also expects the decoded panic at the line that holds the marker below.
const std = @import("std");
const host = @import("gk_host");
const engine = host.engine;

pub const panic = host.crash.panic;

const Crate = struct { hp_unique_crate_hp_h3: u16 = 10 };
const SavedRow = struct { saved_row_field_h3_fixture: u16 = 1 };

pub const Game = struct {
    pub const config: engine.Config = .{ .title = "Harden fixture", .app_name = "harden-fixture", .app_version = "1.2.3", .width = 64, .height = 64, .hz = 30 };

    pub const World = struct {
        pub const save = .{ .saved_counter_h3_fixture, .saved_rows };
        saved_counter_h3_fixture: u32 = 0,
        unsaved_secret_ticker_h3_fixture: u32 = 0,
        saved_rows: engine.world.Table(SavedRow, 8) = .{},
        unsaved_crates: engine.world.Table(Crate, 8) = .{},
    };

    pub const Save = engine.save.WorldModule(World, .{});

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        _ = ctx;
        world.unsaved_secret_ticker_h3_fixture = 7;
        host.log.line(.info, "harden fixture unique info line %d", .{@as(c_int, 1)});
        host.log.line(.warn, "harden fixture unique warn line %d", .{@as(c_int, 2)});
    }

    pub fn tick(world: *World, ctx: *engine.Ctx) !void {
        _ = ctx;
        world.saved_counter_h3_fixture += world.unsaved_secret_ticker_h3_fixture;
        if (world.saved_counter_h3_fixture == std.math.maxInt(u32)) return error.HardenFixtureUniqueTickError;
    }

    pub fn draw(world: *const World, f: *engine.Frame) !void {
        _ = world;
        f.clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    }
};

/// A game with an invalid config (`hz = 0`), for the callback path: `host.app.Callbacks` refuses it with `error.InvalidAppConfig` and reports
/// the failure. `init` is never reached.
const Failing = struct {
    pub const config: host.app.Config = .{ .title = "Harden fixture", .app_version = "1.2.3", .hz = 0 };
    pub fn init(_: *@This(), _: *host.app.Context, _: [][*c]u8) !void {}
    pub fn event(_: *@This(), _: *host.app.Context, _: host.app.Event) !void {}
    pub fn tick(_: *@This(), _: *host.app.Context, _: f32) !void {}
    pub fn frame(_: *@This(), _: *host.app.Context, _: f32) !void {}
    pub fn quit(_: *@This(), _: *host.app.Context) void {}
};

fn mayFail(fail: bool) !u8 {
    if (fail) return error.HardenFixtureUniqueError;
    return 1;
}

/// A hardened game's `main` takes `std.process.Init.Minimal` and returns no error: with `std.process.Init`, or with an error
/// return, std prints an error's name itself, and that links the name of every error in the program.
pub fn main(init: std.process.Init.Minimal) void {
    run(init) catch |err| {
        host.log.line(.err, "harden fixture unique main failure %s", .{host.log.errorText(err).ptr});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init.Minimal) !void {
    const args = try init.args.toSlice(std.heap.page_allocator);
    if (args.len < 2) return engine.main(Game, init);
    const mode = args[1];
    if (std.mem.eql(u8, mode, "callback")) {
        var argv = [_][*c]u8{@constCast(args[0].ptr)};
        std.process.exit(@intCast(host.app.Callbacks(Failing).run(1, &argv)));
    }
    const cfg = Failing.config;
    try host.crash.init(cfg.org, cfg.title, cfg.app_version);
    defer host.crash.deinit();
    if (std.mem.eql(u8, mode, "pending")) {
        var buf: [host.crash.max_report_bytes]u8 = undefined;
        const bytes = host.crash.pending(&buf) orelse return error.MissingReport;
        try std.Io.File.stdout().writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), bytes);
        host.crash.clear();
        return;
    }
    host.log.line(.warn, "harden fixture unique crash log %d", .{@as(c_int, 3)});
    if (std.mem.eql(u8, mode, "panic")) {
        // The line below is the one the test looks for.
        const value = mayFail(args.len > 0) catch unreachable; // harden_fixture_panic_line
        std.process.exit(value);
    }
    return error.UnexpectedMode;
}
