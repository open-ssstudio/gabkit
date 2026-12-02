//! The `--gk-*` command-line flags. The host consumes them; the game never sees them in `argv`.
const std = @import("std");

const device_presets = @import("../device_presets.zig");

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
    /// Capture every drawn frame and the audio of the whole run into this directory (`--gk-capture DIR`); forces a fixed step.
    capture: ?[]const u8 = null,
    /// Starting window size in points (`--gk-window WxH`), replacing `Config.width` and `Config.height`.
    window: ?[2]u16 = null,
    /// Fake safe insets in window points, left, top, right, bottom (`--gk-safe-area L,T,R,B`). Wins over the preset's.
    safe_area: ?[4]f32 = null,
    /// `--gk-device NAME[:landscape]`: a phone preset's window size, safe and gesture insets and DPI (`device_presets.zig`).
    /// An explicit `--gk-window` or `--gk-safe-area` wins over the preset's.
    device: ?device_presets.Selection = null,
    /// Live control listens on 127.0.0.1 at this port; 0 picks one (`--gk-listen`, `--gk-listen=PORT`).
    listen: ?u16 = null,
    /// Shots with a relative path land here.
    out: []const u8 = ".",
    out_explicit: bool = false,
    /// `--gk-restore IMAGE`: start from a World image the live restart wrote (docs/dev-loop.md "Live restart with state").
    /// Builds with agent control only; release rejects it like any unknown flag.
    restore: ?[]const u8 = null,
    /// `--gk-history SECONDS`: the rewind history's depth for this run (D1, docs/dev-loop.md "Rewind"); 0 turns it off. Given,
    /// it also turns history on where it is off by default (headless and scripted runs). Builds with agent control only.
    history: ?u16 = null,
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
        } else if (std.mem.eql(u8, name, "capture")) {
            if (value.len == 0) return error.InvalidFlag;
            flags.capture = value;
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
        } else if (dev_enabled and std.mem.eql(u8, name, "history")) {
            flags.history = std.fmt.parseInt(u16, value, 10) catch return error.InvalidFlag;
        } else if (std.mem.eql(u8, name, "window")) {
            flags.window = parseWindow(value) orelse return error.InvalidFlag;
        } else if (std.mem.eql(u8, name, "safe-area")) {
            flags.safe_area = parseInsets(value) orelse return error.InvalidFlag;
        } else if (std.mem.eql(u8, name, "device")) {
            flags.device = device_presets.parse(value) orelse return error.InvalidFlag;
        } else return error.InvalidFlag;
    }
    return .{ .flags = flags, .rest = args[0..kept] };
}

/// What a rejected flag expects, for the message after the flag's name; empty for flags that need none.
pub fn hint(bad: []const u8) []const u8 {
    if (std.mem.eql(u8, bad, "--gk-safe-area")) return "expected L,T,R,B: four finite numbers, zero or more, in window points (for example 0,47,0,34)";
    if (std.mem.eql(u8, bad, "--gk-device")) return "expected NAME or NAME:landscape, NAME one of: " ++ device_presets.name_list;
    return "";
}

/// `L,T,R,B`: four finite, non-negative decimal numbers separated by commas.
pub fn parseInsets(value: []const u8) ?[4]f32 {
    var out: [4]f32 = undefined;
    var it = std.mem.splitScalar(u8, value, ',');
    for (&out) |*slot| {
        const text = it.next() orelse return null;
        const n = std.fmt.parseFloat(f32, text) catch return null;
        if (!std.math.isFinite(n) or n < 0) return null;
        slot.* = n;
    }
    if (it.next() != null) return null;
    return out;
}

/// `WxH`: two decimal integers in 64...16384 around a lowercase `x`.
fn parseWindow(value: []const u8) ?[2]u16 {
    const x = std.mem.indexOfScalar(u8, value, 'x') orelse return null;
    var size: [2]u16 = undefined;
    for ([_][]const u8{ value[0..x], value[x + 1 ..] }, &size) |text, *out| {
        if (text.len == 0) return null;
        for (text) |c| if (c < '0' or c > '9') return null;
        const n = std.fmt.parseInt(u16, text, 10) catch return null;
        if (n < 64 or n > 16384) return null;
        out.* = n;
    }
    return size;
}

test "agent flags are consumed and the rest keeps its order" {
    const storage = [_][:0]const u8{ "game", "--gk-script", "a.zon", "level", "--gk-headless", "--gk-fixed-step", "30", "--gk-seed", "0x10", "--gk-out", "o", "-v", "--gk-listen=4021", "--gk-window", "1280x720", "--gk-capture", "clip" };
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
    try std.testing.expectEqual(@as(?[2]u16, .{ 1280, 720 }), parsed.flags.window);
    try std.testing.expectEqualStrings("clip", parsed.flags.capture.?);
    try std.testing.expectEqual(@as(usize, 3), parsed.rest.len);
    try std.testing.expectEqualStrings("level", std.mem.span(parsed.rest[1]));
    try std.testing.expectEqualStrings("-v", std.mem.span(parsed.rest[2]));
}

test "--gk-history takes seconds, 0 included, in builds with agent control" {
    if (!dev_enabled) return error.SkipZigTest;
    const storage = [_][:0]const u8{ "game", "--gk-history", "12", "x" };
    var argv: [storage.len][*c]u8 = undefined;
    for (&argv, storage) |*p, s| p.* = @constCast(s.ptr);
    var bad: []const u8 = "";
    const parsed = try parse(&argv, &bad);
    try std.testing.expectEqual(@as(?u16, 12), parsed.flags.history);
    try std.testing.expectEqual(@as(usize, 2), parsed.rest.len);
    var off = [_][*c]u8{ @constCast("g"), @constCast("--gk-history"), @constCast("0") };
    try std.testing.expectEqual(@as(?u16, 0), (try parse(&off, &bad)).flags.history);
    var neg = [_][*c]u8{ @constCast("g"), @constCast("--gk-history"), @constCast("-1") };
    try std.testing.expectError(error.InvalidFlag, parse(&neg, &bad));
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

test "--gk-window accepts WxH in range and rejects anything else" {
    var bad: []const u8 = "";
    for ([_][]const u8{ "64x64", "16384x16384", "320x200", "1080x2160" }) |value| {
        var argv: [3][*c]u8 = undefined;
        var buf: [3][32:0]u8 = undefined;
        for ([_][]const u8{ "g", "--gk-window", value }, 0..) |s, i| {
            @memcpy(buf[i][0..s.len], s);
            buf[i][s.len] = 0;
            argv[i] = &buf[i];
        }
        const parsed = try parse(&argv, &bad);
        try std.testing.expect(parsed.flags.window != null);
        try std.testing.expectEqual(@as(usize, 1), parsed.rest.len);
    }
    // A missing separator, wrong separator, junk, signs, spaces, and values out of range.
    const rejects = [_][]const u8{ "", "1280", "1280x", "x720", "1280X720", "1280*720", "1280x720x1", "axb", "+1280x720", "-1280x720", "1280 x720", "1280x 720", "63x720", "1280x63", "16385x720", "1280x16385", "0x0", "99999999x720", "1_280x720", "0x500" };
    for (rejects) |value| {
        var argv: [3][*c]u8 = undefined;
        var buf: [3][32:0]u8 = undefined;
        for ([_][]const u8{ "g", "--gk-window", value }, 0..) |s, i| {
            @memcpy(buf[i][0..s.len], s);
            buf[i][s.len] = 0;
            argv[i] = &buf[i];
        }
        try std.testing.expectError(error.InvalidFlag, parse(&argv, &bad));
        try std.testing.expectEqualStrings("--gk-window", bad);
    }
    // A missing value.
    var argv: [2][*c]u8 = undefined;
    var buf: [2][16:0]u8 = undefined;
    for ([_][]const u8{ "g", "--gk-window" }, 0..) |s, i| {
        @memcpy(buf[i][0..s.len], s);
        buf[i][s.len] = 0;
        argv[i] = &buf[i];
    }
    try std.testing.expectError(error.InvalidFlag, parse(&argv, &bad));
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

test "--gk-safe-area takes four non-negative numbers and --gk-device a preset name" {
    var bad: []const u8 = "";
    var good = [_][*c]u8{ @constCast("g"), @constCast("--gk-safe-area"), @constCast("0,47.5,0,34"), @constCast("--gk-device"), @constCast("iphone_x:landscape"), @constCast("rest") };
    const parsed = try parse(&good, &bad);
    try std.testing.expectEqual(@as(?[4]f32, .{ 0, 47.5, 0, 34 }), parsed.flags.safe_area);
    try std.testing.expect(parsed.flags.device.?.landscape);
    try std.testing.expectEqualStrings("iphone_x", parsed.flags.device.?.preset.name);
    try std.testing.expectEqual(@as(usize, 2), parsed.rest.len);
}

test "bad --gk-safe-area and --gk-device values are named and the hint lists the valid names" {
    var bad: []const u8 = "";
    for ([_][]const u8{ "", "1,2,3", "1,2,3,4,5", "1,2,3,", "-1,0,0,0", "0,0,0,-0.5", "nan,0,0,0", "0,inf,0,0", "0,0,0,-inf", "a,b,c,d", "1 ,2,3,4", "1;2;3;4" }) |value| {
        var buf: [32:0]u8 = undefined;
        @memcpy(buf[0..value.len], value);
        buf[value.len] = 0;
        var argv = [_][*c]u8{ @constCast("g"), @constCast("--gk-safe-area"), &buf };
        try std.testing.expectError(error.InvalidFlag, parse(&argv, &bad));
        try std.testing.expectEqualStrings("--gk-safe-area", bad);
    }
    for ([_][:0]const u8{ "iphone", "iphone_x:portrait", "" }) |value| {
        var argv = [_][*c]u8{ @constCast("g"), @constCast("--gk-device"), @constCast(value.ptr) };
        try std.testing.expectError(error.InvalidFlag, parse(&argv, &bad));
        try std.testing.expectEqualStrings("--gk-device", bad);
    }
    var missing = [_][*c]u8{ @constCast("g"), @constCast("--gk-device") };
    try std.testing.expectError(error.InvalidFlag, parse(&missing, &bad));
    try std.testing.expect(std.mem.indexOf(u8, hint("--gk-device"), "iphone_xs_max") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint("--gk-device"), "pixel3xl_landscape_right") != null);
    try std.testing.expectEqualStrings("", hint("--gk-seed"));
}
