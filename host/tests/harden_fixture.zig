//! The fixture of `zig build test-harden` (docs/host.md "Hardened builds"): a game on the engine App with names that exist only
//! here, built hardened. The test checks that the stripped binary holds none of the unsaved or error or log names and that a
//! forced failure decodes with `gk-crash`; the test also expects the decoded lines at the `harden_fixture_*_line` markers below.
const std = @import("std");
const host = @import("gk_host");
const engine = host.engine;

pub const panic = host.crash.panic;
/// A hardened build must not link std's segfault handler: it prints a symbolized stack (`Callbacks` refuses a root without this).
pub const std_options: std.Options = .{ .enable_segfault_handler = false };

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

/// The log call is the last statement, so the compiler would make it a tail call: the test looks for the line below.
noinline fn tailLog() void {
    host.log.line(.warn, "harden fixture unique tail %d", .{@as(c_int, 4)}); // harden_fixture_tail_line
}

/// A wrapper with its own format, like the host's `Health.report`: it must be `inline` to keep the address in its caller.
inline fn wrapper(comptime fmt: [:0]const u8, args: anytype) void {
    host.log.line(.warn, fmt, args);
}

noinline fn wrappedLog() void {
    wrapper("harden fixture unique wrapped %d", .{@as(c_int, 5)}); // harden_fixture_wrapped_line
}

/// Two messages of one function with the same argument types: the compiler must keep a call, and an address, for each.
noinline fn switchLog(which: u8) void {
    switch (which) {
        0 => host.log.line(.warn, "harden fixture unique switch a %d", .{@as(c_int, 6)}), // harden_fixture_switch_a_line
        1 => host.log.line(.warn, "harden fixture unique switch b %d", .{@as(c_int, 6)}), // harden_fixture_switch_b_line
        else => {},
    }
}

noinline fn ifLog(first: bool) void {
    if (first) {
        host.log.line(.warn, "harden fixture unique if a %d", .{@as(c_int, 7)}); // harden_fixture_if_a_line
    } else {
        host.log.line(.warn, "harden fixture unique if b %d", .{@as(c_int, 7)}); // harden_fixture_if_b_line
    }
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
    // Without a mode, or with a `--gk-` flag first, it is the game: `engine.main` in the stripped binary.
    if (args.len < 2 or std.mem.startsWith(u8, args[1], "--")) return engine.main(Game, init);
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
    tailLog();
    wrappedLog();
    // `args.len` is 2 here, but the compiler does not know it.
    switchLog(@intCast(args.len - 2));
    switchLog(@intCast(args.len - 1));
    ifLog(args.len == 2);
    ifLog(args.len != 2);
    host.log.line(.warn, "harden fixture unique crash log %d", .{@as(c_int, 3)});
    if (std.mem.eql(u8, mode, "panic")) {
        // The line below is the one the test looks for.
        const value = mayFail(args.len > 0) catch unreachable; // harden_fixture_panic_line
        std.process.exit(value);
    }
    if (std.mem.eql(u8, mode, "segv")) {
        const nowhere: *volatile u8 = @ptrFromInt(16);
        nowhere.* = 1; // harden_fixture_segv_line
    }
    return error.UnexpectedMode;
}
