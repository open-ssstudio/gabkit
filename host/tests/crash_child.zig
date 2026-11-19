const std = @import("std");
const host = @import("gk_host");
pub const panic = host.crash.panic;

const FailingGame = struct {
    pub const config: host.app.Config = .{ .title = "Crash fixture", .app_version = "1.2.3", .hz = 0 };
    pub fn init(_: *@This(), _: *host.app.Context, _: [][*c]u8) !void {}
    pub fn event(_: *@This(), _: *host.app.Context, _: host.app.Event) !void {}
    pub fn tick(_: *@This(), _: *host.app.Context, _: f32) !void {}
    pub fn frame(_: *@This(), _: *host.app.Context, _: f32) !void {}
    pub fn quit(_: *@This(), _: *host.app.Context) void {}
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = args[1];
    if (std.mem.eql(u8, mode, "callback")) {
        var argv = [_][*c]u8{@constCast(args[0].ptr)};
        std.process.exit(@intCast(host.app.Callbacks(FailingGame).run(1, &argv)));
    }
    const recover = std.mem.eql(u8, mode, "recover");
    if (recover) {
        var action: std.c.Sigaction = .{ .handler = .{ .handler = returningHandler }, .mask = undefined, .flags = 0 };
        _ = std.c.sigemptyset(&action.mask);
        if (std.c.sigaction(.ABRT, &action, null) != 0 or std.c.sigaction(.FPE, &action, null) != 0)
            return error.InstallReturningHandler;
    }
    const cfg = FailingGame.config;
    try host.crash.init(cfg.org, cfg.title, cfg.app_version);
    defer host.crash.deinit();
    if (std.mem.eql(u8, mode, "pending")) {
        var buf: [host.crash.max_report_bytes]u8 = undefined;
        const bytes = host.crash.pending(&buf) orelse return error.MissingReport;
        if (host.crash.pending(buf[0 .. bytes.len - 1]) != null) return error.TruncatedReport;
        try std.Io.File.stdout().writeStreamingAll(init.io, bytes);
        host.crash.clear();
        if (host.crash.pending(&buf) != null) return error.ReportNotCleared;
        return;
    }
    for (0..20) |i| {
        var line: [40]u8 = undefined;
        host.sdl.SDL_Log("%s", (try std.fmt.bufPrintSentinel(&line, "fixture log {d}", .{i}, 0)).ptr);
    }
    if (std.mem.eql(u8, mode, "panic")) @panic("fixture panic\nstack:");
    if (std.mem.eql(u8, mode, "segfault")) fault(0x1234);
    if (std.mem.eql(u8, mode, "abort")) std.c.abort();
    if (std.mem.eql(u8, mode, "trap")) {
        const library = std.c.dlopen(args[2].ptr, .{ .NOW = true }) orelse return error.OpenCrashFixture;
        const trap: *const fn () callconv(.c) void = @ptrCast(std.c.dlsym(library, "fixtureTrap") orelse return error.MissingTrap);
        host.crash.refreshModules();
        host.crash.refreshModules();
        trap();
        return error.TrapReturned;
    }
    if (recover) {
        if (std.c.raise(.ABRT) != 0 or handled_thread.load(.acquire) != std.os.linux.gettid())
            return error.AbortHandlerDidNotReturn;
        var buf: [host.crash.max_report_bytes]u8 = undefined;
        if (host.crash.pending(&buf) != null) return error.CurrentReportVisible;
        host.crash.clear();

        const worker = try std.Thread.spawn(.{}, raiseFpe, .{});
        worker.join();
        return;
    }
    return error.UnexpectedMode;
}

noinline fn fault(addr: usize) void {
    const ptr: *volatile u8 = @ptrFromInt(addr);
    ptr.* = 42;
}

var handled_thread: std.atomic.Value(std.os.linux.pid_t) = .init(0);

fn returningHandler(_: std.c.SIG) callconv(.c) void {
    handled_thread.store(std.os.linux.gettid(), .release);
}

fn raiseFpe() void {
    if (std.c.raise(.FPE) != 0 or handled_thread.load(.acquire) != std.os.linux.gettid())
        std.c._exit(2);
}
