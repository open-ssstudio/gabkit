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
    return error.UnexpectedMode;
}

noinline fn fault(addr: usize) void {
    const ptr: *volatile u8 = @ptrFromInt(addr);
    ptr.* = 42;
}
