//! The host's log lines. A normal build writes them as it always did. A hardened build (`HostOptions.harden`, docs/host.md
//! "Hardened builds") links none of their text: info and debug lines are gone, a warning or an error is one short line with the
//! address of its call and its arguments, and an error prints as `E<code>`. `gk-crash` decodes the addresses and the codes
//! with the build's unstripped binary.
const std = @import("std");
const sdl = @import("sdl");
const host_options = @import("host_options");

/// True in a hardened build.
pub const harden = host_options.harden;

/// The level of a line. `std.log.Level` has the same four names.
pub const Level = std.log.Level;

/// A line in SDL's C format (`%s`, `%d`, ...), at SDL's application category: `line(.info, "x %s", .{text})` is
/// `SDL_Log`, `.warn` is `SDL_LogWarn` and `.err` is `SDL_LogError`. A hardened build prints no format, so pass an error
/// through `errorText` and never as `@errorName(err)`: the name would stay in the binary.
pub const line = if (harden) hardenedLine else plainLine;

/// A failure that a player or a developer must act on, logged as `line(.info, ...)` is: a save that failed, a GPU feature that
/// is off. A hardened build keeps it, as a warning with the call address and the arguments, where it would drop an info line.
pub const fault = if (harden) hardenedFault else plainFault;

/// Like `line`, in another SDL log category.
pub const lineIn = if (harden) hardenedLineIn else plainLineIn;

fn plainLine(comptime level: Level, comptime fmt: [:0]const u8, args: anytype) void {
    plainLineIn(sdl.SDL_LOG_CATEGORY_APPLICATION, level, fmt, args);
}

fn plainLineIn(comptime category: c_int, comptime level: Level, comptime fmt: [:0]const u8, args: anytype) void {
    switch (level) {
        .err => @call(.auto, sdl.SDL_LogError, .{ category, fmt.ptr } ++ args),
        .warn => @call(.auto, sdl.SDL_LogWarn, .{ category, fmt.ptr } ++ args),
        .info => if (category == sdl.SDL_LOG_CATEGORY_APPLICATION) @call(.auto, sdl.SDL_Log, .{fmt.ptr} ++ args) else @call(.auto, sdl.SDL_LogInfo, .{ category, fmt.ptr } ++ args),
        .debug => @call(.auto, sdl.SDL_LogDebug, .{ category, fmt.ptr } ++ args),
    }
}

fn plainFault(comptime fmt: [:0]const u8, args: anytype) void {
    plainLine(.info, fmt, args);
}

noinline fn hardenedFault(comptime _: [:0]const u8, args: anytype) void {
    emit(.warn, sdl.SDL_LOG_CATEGORY_APPLICATION, @returnAddress(), args);
}

// `noinline` so that `@returnAddress` is the address after the call site.
noinline fn hardenedLine(comptime level: Level, comptime _: [:0]const u8, args: anytype) void {
    if (comptime level == .info or level == .debug) return;
    emit(level, sdl.SDL_LOG_CATEGORY_APPLICATION, @returnAddress(), args);
}

noinline fn hardenedLineIn(comptime category: c_int, comptime level: Level, comptime _: [:0]const u8, args: anytype) void {
    if (comptime level == .info or level == .debug) return;
    emit(level, category, @returnAddress(), args);
}

/// Text a caller formatted itself: `SDL_Log("%.*s", ...)` in a normal build. A hardened build prints the address of the call.
pub const text = if (harden) hardenedText else plainText;

fn plainText(comptime level: Level, message: []const u8) void {
    line(level, "%.*s", .{ @as(c_int, @intCast(message.len)), message.ptr });
}

noinline fn hardenedText(comptime level: Level, _: []const u8) void {
    if (comptime level == .info or level == .debug) return;
    emit(level, sdl.SDL_LOG_CATEGORY_APPLICATION, @returnAddress(), .{});
}

/// A `std.log.scoped(scope)` in a normal build, with its `err`, `warn`, `info` and `debug`. In a hardened build info and debug do
/// nothing and warn and err print as `line` does. Pass an error through `errorText`, never as `@errorName(err)` or `{t}`.
pub fn scoped(comptime scope: @EnumLiteral()) type {
    return if (harden) struct {
        pub noinline fn err(comptime _: []const u8, args: anytype) void {
            emit(.err, sdl.SDL_LOG_CATEGORY_APPLICATION, @returnAddress(), args);
        }
        pub noinline fn warn(comptime _: []const u8, args: anytype) void {
            emit(.warn, sdl.SDL_LOG_CATEGORY_APPLICATION, @returnAddress(), args);
        }
        pub fn info(comptime _: []const u8, _: anytype) void {}
        pub fn debug(comptime _: []const u8, _: anytype) void {}
    } else std.log.scoped(scope);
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

/// `<E or W> 0x<address> <argument>...` through SDL, so the crash report's log ring keeps it.
fn emit(comptime level: Level, comptime category: c_int, address: usize, args: anytype) void {
    var buf: [192]u8 = undefined;
    const written = lineText(&buf, level == .err, address, args);
    const n: c_int = @intCast(written.len);
    switch (level) {
        .err => sdl.SDL_LogError(category, "%.*s", n, written.ptr),
        else => sdl.SDL_LogWarn(category, "%.*s", n, written.ptr),
    }
}

/// The text of a hardened line. Integers, floats, booleans and C or Zig strings print as themselves; any other argument is skipped.
fn lineText(buf: []u8, is_error: bool, address: usize, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s} 0x{x}", .{ if (is_error) "E" else "W", address }) catch {};
    inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |field| {
        const value = @field(args, field);
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .int, .comptime_int, .float, .comptime_float => w.print(" {d}", .{value}) catch {},
            .bool => w.print(" {}", .{value}) catch {},
            .pointer => |p| if (p.size == .slice and p.child == u8) {
                w.print(" {s}", .{value}) catch {};
            } else if (p.child == u8 and (p.size == .c or p.sentinel_ptr != null)) {
                w.print(" {s}", .{std.mem.span(value)}) catch {};
            },
            else => {},
        }
    }
    return w.buffered();
}

test "a normal build names an error and a hardened one gives its code" {
    try std.testing.expectEqualStrings("OutOfMemory", errorText(error.OutOfMemory));
    try std.testing.expectEqualStrings("E7", codeText(7));
    try std.testing.expectEqualStrings("E65535", codeText(65535));
}

test "a hardened line is the address and the arguments, never a format" {
    var buf: [64]u8 = undefined;
    const code_text: [*:0]const u8 = "E7";
    try std.testing.expectEqualStrings("W 0x1f40 3 E7 2.5 true", lineText(&buf, false, 0x1f40, .{ @as(c_int, 3), code_text, @as(f32, 2.5), true }));
    try std.testing.expectEqualStrings("E 0xa", lineText(&buf, true, 0xa, .{}));
    try std.testing.expectEqualStrings("W 0x1 name", lineText(&buf, false, 1, .{@as([]const u8, "name")}));
}
