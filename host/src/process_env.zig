//! Reads the host's own environment variables (GKIT-30).
//!
//! `SDL_getenv` does not read the process environment. SDL3 copies it into an `SDL_Environment` the first time anything asks, and
//! `SDL_getenv` reads that copy, so a variable put there with plain `setenv` afterwards is invisible to it (`SDL_setenv_unsafe` keeps
//! both in step). A dev-profile binary made by Zig's incremental linker also starts with a null `environ`, which `environ_fix.zig`
//! repairs. The host's checks read the process environment with libc's `getenv` instead, which is right in both cases.
//!
//! Windows is the one exception and uses `SDL_getenv`: SDL reads the Win32 environment there, and `SetEnvironmentVariable` does not
//! update the C runtime's `getenv` copy. Android takes the libc path: SDL sets the manifest's variables with plain `setenv` and leaves
//! its own copy alone, so bionic's `getenv` sees them.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");

const libc_environ = builtin.link_libc and builtin.os.tag != .windows;

/// The value of a variable, or null when it is not set. The slice is environment storage and may change on the next `setenv`.
pub fn get(name: [:0]const u8) ?[:0]const u8 {
    const value = if (comptime libc_environ) std.c.getenv(name) else sdl.SDL_getenv(name);
    return if (value) |v| std.mem.span(v) else null;
}

/// True when the variable is set and equal to `expected`.
pub fn is(name: [:0]const u8, expected: []const u8) bool {
    return if (get(name)) |value| std.mem.eql(u8, value, expected) else false;
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "a variable set with plain setenv after SDL's copy is seen by get, not by SDL_getenv" {
    if (comptime !libc_environ) return error.SkipZigTest;
    const name = "GK_TEST_PROCESS_ENV";
    _ = unsetenv(name);
    // SDL makes its copy on the first call.
    try std.testing.expect(get(name) == null);
    try std.testing.expect(sdl.SDL_getenv(name) == null);
    try std.testing.expectEqual(@as(c_int, 0), setenv(name, "1", 1));
    defer _ = unsetenv(name);
    // A setup check, not a requirement: if SDL now sees the variable, SDL changed and this module may no longer be needed.
    try std.testing.expect(sdl.SDL_getenv(name) == null);
    try std.testing.expectEqualStrings("1", get(name).?);
    try std.testing.expect(is(name, "1"));
    try std.testing.expect(!is(name, "0"));
}
