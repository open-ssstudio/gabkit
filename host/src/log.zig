//! The host's log lines. A normal build writes them as it always did. A hardened build (`HostOptions.harden`, docs/host.md
//! "Hardened builds") links none of their text: info and debug lines are gone, a warning or an error is one short line with the
//! address of its call, a hash of its format and its arguments, and an error prints as `E<code>`. `gk-crash` decodes the addresses and the codes
//! with the build's unstripped binary.
const std = @import("std");
const sdl = @import("sdl");
const host_options = @import("host_options");

/// True in a hardened build.
pub const harden = host_options.harden;

/// The level of a line. `std.log.Level` has the same four names.
pub const Level = std.log.Level;

/// A line in SDL's C format (`%s`, `%d`, ...), at SDL's application category: `line(.info, "x %s", .{text})` is
/// `SDL_Log`, `.warn` is `SDL_LogWarn` and `.err` is `SDL_LogError`. Log a failure as `.warn` or `.err`, because a hardened build
/// drops info and debug lines. A hardened build prints no format, so pass an error through `errorText` and never as
/// `@errorName(err)`: the name would stay in the binary.
///
/// This is `inline` and its hardened call is `never_tail`, so the address of the call is in the function that wrote the line, and
/// `gk-crash` finds the line through the inline information. A function that wraps it (a `report` that takes a format and
/// arguments) must be `inline` too, or every message through it decodes to the wrapper.
pub inline fn line(comptime level: Level, comptime fmt: [:0]const u8, args: anytype) void {
    if (comptime !harden) {
        switch (level) {
            .err => @call(.auto, sdl.SDL_LogError, .{ sdl.SDL_LOG_CATEGORY_APPLICATION, fmt.ptr } ++ args),
            .warn => @call(.auto, sdl.SDL_LogWarn, .{ sdl.SDL_LOG_CATEGORY_APPLICATION, fmt.ptr } ++ args),
            .info => @call(.auto, sdl.SDL_Log, .{fmt.ptr} ++ args),
            .debug => @call(.auto, sdl.SDL_LogDebug, .{ sdl.SDL_LOG_CATEGORY_APPLICATION, fmt.ptr } ++ args),
        }
        return;
    }
    if (comptime level == .info or level == .debug) return;
    @call(.never_tail, emitAtCaller, .{ level, fmt, args });
}

/// A `std.log.scoped(scope)` in a normal build, with its `err`, `warn`, `info` and `debug`. In a hardened build info and debug do
/// nothing and warn and err print as `line` does, so a function that wraps them must be `inline`. Pass an error through
/// `errorText`, never as `@errorName(err)` or `{t}`.
pub fn scoped(comptime scope: @EnumLiteral()) type {
    return if (harden) struct {
        /// Logs an error. A hardened build prints it as `E` and the call address.
        pub inline fn err(comptime fmt: []const u8, args: anytype) void {
            @call(.never_tail, emitAtCaller, .{ .err, fmt, args });
        }
        /// Logs a warning. A hardened build prints it as `W` and the call address.
        pub inline fn warn(comptime fmt: []const u8, args: anytype) void {
            @call(.never_tail, emitAtCaller, .{ .warn, fmt, args });
        }
        /// Does nothing in a hardened build.
        pub inline fn info(comptime _: []const u8, _: anytype) void {}
        /// Does nothing in a hardened build.
        pub inline fn debug(comptime _: []const u8, _: anytype) void {}
    } else std.log.scoped(scope);
}

// `noinline`: its return address is the instruction after the call, inside the function the line was written in. The format is a
// comptime parameter only for its hash, which the line prints: each message is then a function of its own, and the compiler
// cannot merge two messages of one function (a switch, an if and an else) into one call with one address. The text is not kept.
noinline fn emitAtCaller(comptime level: Level, comptime fmt: []const u8, args: anytype) void {
    emit(level, @returnAddress(), comptime hashOf(fmt), args);
}

fn hashOf(comptime fmt: []const u8) u32 {
    @setEvalBranchQuota(fmt.len * 20 + 1000);
    return std.hash.Fnv1a_32.hash(fmt);
}

/// An error's name, or `E<code>` in a hardened build. The text lives in a per-thread buffer until the next call on that thread.
pub inline fn errorText(err: anyerror) [:0]const u8 {
    if (comptime !harden) return @errorName(err);
    return codeText(@intFromError(err));
}

threadlocal var code_buffer: [8:0]u8 = undefined;

fn codeText(code: u16) [:0]const u8 {
    return std.fmt.bufPrintSentinel(&code_buffer, "E{d}", .{code}, 0) catch unreachable;
}

/// `<E or W> 0x<address> <hash of the format> <argument>...` through SDL, so the crash report's log ring keeps it.
fn emit(comptime level: Level, address: usize, hash: u32, args: anytype) void {
    var buf: [192]u8 = undefined;
    const written = lineText(&buf, level == .err, address, hash, args);
    const n: c_int = @intCast(written.len);
    switch (level) {
        .err => sdl.SDL_LogError(sdl.SDL_LOG_CATEGORY_APPLICATION, "%.*s", n, written.ptr),
        else => sdl.SDL_LogWarn(sdl.SDL_LOG_CATEGORY_APPLICATION, "%.*s", n, written.ptr),
    }
}

/// The text of a hardened line. Integers, floats, booleans and C or Zig strings print as themselves, and so does the text of a
/// `%.*s` (its `c_int` length, then a `[*]const u8`); any other argument is skipped.
fn lineText(buf: []u8, is_error: bool, address: usize, hash: u32, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s} 0x{x} {x}", .{ if (is_error) "E" else "W", address, hash }) catch {};
    const fields = @typeInfo(@TypeOf(args)).@"struct".field_names;
    var length: ?usize = null;
    inline for (fields, 0..) |field, i| {
        const value = @field(args, field);
        const T = @TypeOf(value);
        const before_text = comptime i + 1 < fields.len and isManyBytes(@TypeOf(@field(args, fields[i + 1])));
        switch (@typeInfo(T)) {
            .int, .comptime_int => if (before_text and T == c_int) {
                length = @intCast(@max(value, 0));
            } else w.print(" {d}", .{value}) catch {},
            .float, .comptime_float => w.print(" {d}", .{value}) catch {},
            .bool => w.print(" {}", .{value}) catch {},
            .pointer => |p| if (p.size == .slice and p.child == u8) {
                w.print(" {s}", .{value}) catch {};
            } else if (p.child == u8 and (p.size == .c or p.sentinel_ptr != null)) {
                w.print(" {s}", .{std.mem.span(value)}) catch {};
            } else if (p.size == .many and p.child == u8) {
                if (length) |n| w.print(" {s}", .{value[0..n]}) catch {};
                length = null;
            } else if (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8) {
                w.print(" {s}", .{value}) catch {};
            },
            else => {},
        }
    }
    return w.buffered();
}

fn isManyBytes(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .many and p.child == u8 and p.sentinel_ptr == null,
        else => false,
    };
}

test "a normal build names an error and a hardened one gives its code" {
    try std.testing.expectEqualStrings("OutOfMemory", errorText(error.OutOfMemory));
    try std.testing.expectEqualStrings("E7", codeText(7));
    try std.testing.expectEqualStrings("E65535", codeText(65535));
}

test "a hardened line is the address and the arguments, never a format" {
    var buf: [64]u8 = undefined;
    const code_text: [*:0]const u8 = "E7";
    try std.testing.expectEqualStrings("W 0x1f40 abc 3 E7 2.5 true", lineText(&buf, false, 0x1f40, 0xabc, .{ @as(c_int, 3), code_text, @as(f32, 2.5), true }));
    try std.testing.expectEqualStrings("E 0xa 1", lineText(&buf, true, 0xa, 1, .{}));
    try std.testing.expectEqualStrings("W 0x1 2 name", lineText(&buf, false, 1, 2, .{@as([]const u8, "name")}));
    const message: []const u8 = "no cache";
    try std.testing.expectEqualStrings("W 0x2 2 no cache 5", lineText(&buf, false, 2, 2, .{ @as(c_int, @intCast(message.len)), message.ptr, @as(c_int, 5) }));
    try std.testing.expectEqualStrings("W 0x3 2 literal", lineText(&buf, false, 3, 2, .{"literal"}));
}
