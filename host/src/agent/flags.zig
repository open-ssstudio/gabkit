//! The `--gk-*` command-line flags. The host consumes them; the game never sees them in `argv`.
const std = @import("std");

const dev_enabled = @import("host_options").agent_control;

pub const Flags = struct {
    tune_file: if (dev_enabled) ?[]const u8 else void = if (dev_enabled) null else {},
    script: ?[]const u8 = null,
    record: ?[]const u8 = null,
    /// Offscreen video and dummy audio: no window is shown.
    headless: bool = false,
    /// One tick per frame at this rate, whatever the wall clock says.
    fixed_hz: ?u16 = null,
    seed: ?u64 = null,
    /// Live control listens on 127.0.0.1 at this port; 0 picks one (`--gk-listen`, `--gk-listen=PORT`).
    listen: ?u16 = null,
    /// Shots with a relative path land here.
    out: []const u8 = ".",
    out_explicit: bool = false,
    /// `--gk-restore IMAGE`: start from a World image the live restart wrote (docs/dev-loop.md "Live restart with state").
    /// Builds with agent control only; release rejects it like any unknown flag.
    restore: ?[]const u8 = null,
};

pub const Parsed = struct {
    flags: Flags,
    /// `args` without the agent flags, in order. Aliases the input array.
    rest: [][*c]u8,
};

/// Removes the `--gk-*` flags and their values from `args` in place. On `error.InvalidFlag`, `bad` names the argument.
pub fn parse(args: [][*c]u8, bad: *[]const u8) error{InvalidFlag}!Parsed {
    var flags: Flags = .{};
    var kept: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = std.mem.span(args[i]);
        if (dev_enabled and i != 0 and
            (std.mem.eql(u8, arg, "--tune-file") or std.mem.startsWith(u8, arg, "--tune-file=")))
        {
            bad.* = arg;
            const path = if (arg.len > "--tune-file".len) arg["--tune-file=".len..] else blk: {
                i += 1;
                if (i == args.len) return error.InvalidFlag;
                break :blk std.mem.span(args[i]);
            };
            if (path.len == 0 or std.mem.startsWith(u8, path, "--")) return error.InvalidFlag;
            flags.tune_file = path;
            continue;
        }
        if (i == 0 or !std.mem.startsWith(u8, arg, "--gk-")) {
            args[kept] = args[i];
            kept += 1;
            continue;
        }
        bad.* = arg;
        const name = arg["--gk-".len..];
        if (std.mem.eql(u8, name, "headless")) {
            flags.headless = true;
            continue;
        }
        if (std.mem.startsWith(u8, name, "listen")) {
            const rest = name["listen".len..];
            if (rest.len == 0) {
                flags.listen = 0;
            } else if (rest[0] == '=') {
                flags.listen = std.fmt.parseInt(u16, rest[1..], 10) catch return error.InvalidFlag;
            } else return error.InvalidFlag;
            continue;
        }
        i += 1;
        if (i == args.len) return error.InvalidFlag;
        const value = std.mem.span(args[i]);
        if (std.mem.eql(u8, name, "script")) {
            flags.script = value;
        } else if (std.mem.eql(u8, name, "record")) {
            flags.record = value;
        } else if (std.mem.eql(u8, name, "out")) {
            flags.out = value;
            flags.out_explicit = true;
        } else if (std.mem.eql(u8, name, "fixed-step")) {
            const hz = std.fmt.parseInt(u16, value, 10) catch return error.InvalidFlag;
            if (hz == 0) return error.InvalidFlag;
            flags.fixed_hz = hz;
        } else if (std.mem.eql(u8, name, "seed")) {
            flags.seed = std.fmt.parseInt(u64, value, 0) catch return error.InvalidFlag;
        } else if (dev_enabled and std.mem.eql(u8, name, "restore")) {
            if (value.len == 0) return error.InvalidFlag;
            flags.restore = value;
        } else return error.InvalidFlag;
    }
    return .{ .flags = flags, .rest = args[0..kept] };
}

test "agent flags are consumed and the rest keeps its order" {
    const storage = [_][:0]const u8{ "game", "--gk-script", "a.zon", "level", "--gk-headless", "--gk-fixed-step", "30", "--gk-seed", "0x10", "--gk-out", "o", "-v", "--gk-listen=4021" };
    var argv: [storage.len][*c]u8 = undefined;
    for (&argv, storage) |*p, s| p.* = @constCast(s.ptr);
    var bad: []const u8 = "";
    const parsed = try parse(&argv, &bad);
    try std.testing.expectEqualStrings("a.zon", parsed.flags.script.?);
    try std.testing.expect(parsed.flags.headless);
    try std.testing.expectEqual(@as(?u16, 30), parsed.flags.fixed_hz);
    try std.testing.expectEqual(@as(?u64, 16), parsed.flags.seed);
    try std.testing.expectEqualStrings("o", parsed.flags.out);
    try std.testing.expectEqual(@as(?u16, 4021), parsed.flags.listen);
    try std.testing.expectEqual(@as(usize, 3), parsed.rest.len);
    try std.testing.expectEqualStrings("level", std.mem.span(parsed.rest[1]));
    try std.testing.expectEqualStrings("-v", std.mem.span(parsed.rest[2]));
}

test "a bad agent flag is named" {
    var bad: []const u8 = "";
    for ([_][]const []const u8{ &.{ "g", "--gk-nope", "1" }, &.{ "g", "--gk-seed" }, &.{ "g", "--gk-fixed-step", "0" }, &.{ "g", "--gk-seed", "x" } }, [_][]const u8{ "--gk-nope", "--gk-seed", "--gk-fixed-step", "--gk-seed" }) |case, want| {
        var argv: [4][*c]u8 = undefined;
        var buf: [4][32:0]u8 = undefined;
        for (case, 0..) |s, i| {
            @memcpy(buf[i][0..s.len], s);
            buf[i][s.len] = 0;
            argv[i] = &buf[i];
        }
        try std.testing.expectError(error.InvalidFlag, parse(argv[0..case.len], &bad));
        try std.testing.expectEqualStrings(want, bad);
    }
}

test "devtools tune-file accepts both forms and rejects missing or flag-like values" {
    if (!dev_enabled) return error.SkipZigTest;
    var bad: []const u8 = "";
    for ([_][]const [:0]const u8{ &.{ "game", "--tune-file", "tune.json", "level" }, &.{ "game", "--tune-file=tune.json", "level" } }) |args| {
        var argv: [4][*c]u8 = undefined;
        for (args, 0..) |arg, i| argv[i] = @constCast(arg.ptr);
        const parsed = try parse(argv[0..args.len], &bad);
        try std.testing.expectEqualStrings("tune.json", parsed.flags.tune_file.?);
        try std.testing.expectEqual(@as(usize, 2), parsed.rest.len);
        try std.testing.expectEqualStrings("level", std.mem.span(parsed.rest[1]));
    }
    for ([_][]const [:0]const u8{ &.{ "game", "--tune-file" }, &.{ "game", "--tune-file", "--gk-headless" }, &.{ "game", "--tune-file=" }, &.{ "game", "--tune-file=--gk-headless" } }) |args| {
        var argv: [3][*c]u8 = undefined;
        for (args, 0..) |arg, i| argv[i] = @constCast(arg.ptr);
        try std.testing.expectError(error.InvalidFlag, parse(argv[0..args.len], &bad));
        try std.testing.expectEqualStrings(args[1], bad);
    }
}

test "--gk-restore takes an image in builds with agent control and is a bad flag without" {
    const storage = [_][:0]const u8{ "game", "--gk-restore", "a.gkimg", "level" };
    var argv: [storage.len][*c]u8 = undefined;
    for (&argv, storage) |*p, s| p.* = @constCast(s.ptr);
    var bad: []const u8 = "";
    if (!dev_enabled) {
        try std.testing.expectError(error.InvalidFlag, parse(&argv, &bad));
        try std.testing.expectEqualStrings("--gk-restore", bad);
        return;
    }
    const parsed = try parse(&argv, &bad);
    try std.testing.expectEqualStrings("a.gkimg", parsed.flags.restore.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.rest.len);
}
