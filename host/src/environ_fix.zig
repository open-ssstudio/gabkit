//! Repairs the C environment of a dev-profile binary on Linux (GKIT-81).
//!
//! Zig's incremental linker, which `zig build dev` uses, links a copy of glibc's `environ` into the executable without its
//! `__environ` alias. ld.so fills the copy before glibc has set up the environment, so the executable reads an empty
//! environment for the whole run: `std.c.environ` and SDL's `SDL_getenv` see no variables. Both `SDL_GetPrefPath` (HOME,
//! XDG_DATA_HOME) and the code that reads `SDL_*` variables then fail. Without it the crash reports and the pipeline cache
//! were silently off in the dev loop, so every restart compiled every pipeline again. A one-shot build links `environ` through the GOT and is not
//! affected. glibc's own `getenv` is, so the real value is read from libc's symbol itself.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");

const have_libc_environ = builtin.os.tag == .linux and builtin.link_libc and !builtin.abi.isAndroid();

/// Points the executable's `environ` at libc's real one and copies every variable into SDL's environment (which SDL may
/// already have created empty). Does nothing when `environ` is fine. Call before SDL reads any variable.
pub fn repair() void {
    if (comptime !have_libc_environ) return;
    // The stale copy is a null pointer, not an empty list.
    if (@intFromPtr(std.c.environ) != 0) return;
    // RTLD_NEXT: the next object after the executable, which is libc. The executable's own `environ` is the stale copy.
    const rtld_next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    const slot: *[*:null]?[*:0]u8 = @ptrCast(@alignCast(std.c.dlsym(rtld_next, "environ") orelse return));
    const real = slot.*;
    if (@intFromPtr(real) == 0 or real[0] == null) return;
    std.c.environ = real;
    const env = sdl.SDL_GetEnvironment() orelse return;
    var name: [256]u8 = undefined;
    var i: usize = 0;
    while (real[i]) |entry| : (i += 1) {
        const text = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, text, '=') orelse continue;
        if (eq == 0 or eq >= name.len) continue;
        @memcpy(name[0..eq], text[0..eq]);
        name[eq] = 0;
        _ = sdl.SDL_SetEnvironmentVariable(env, @ptrCast(&name), entry + eq + 1, false);
    }
}

test "repair leaves a working environment alone" {
    if (comptime !have_libc_environ) return error.SkipZigTest;
    repair();
    const path = std.c.getenv("PATH") orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings(std.mem.span(path), std.mem.span(sdl.SDL_getenv("PATH") orelse return error.TestUnexpectedResult));
}
