//! Repairs the C environment of a dev-profile binary on Linux (GKIT-81).
//!
//! Zig's own ELF linker, which `zig build dev` uses with `-fincremental`, links glibc's `environ` as a copy relocation
//! (`R_X86_64_COPY`) whose dynamic symbol is left undefined, so the executable's `environ` is a null pointer for the whole
//! run while libc keeps filling its own object (glibc's `getenv` is correct). Everything in the executable and in the
//! libraries that read `environ` directly then sees no variables: `SDL_getenv` (so `SDL_GetPrefPath` fails, and with it the
//! crash reports and the pipeline cache) and the GPU driver (which cannot find its shader disk cache). A one-shot build links
//! `environ` through the GOT and is not affected. Building the dev executable as PIE does not help. See
//! `docs/dev-loop.md` "Where a restart's time goes".
//!
//! The repair is a snapshot taken once at startup. A later `setenv` (for example `SDL_setenv_unsafe` in `applyHeadless`) does not
//! reach `std.c.environ`, which `shader_reload.zig` reads.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");

const have_libc_environ = builtin.os.tag == .linux and builtin.link_libc and !builtin.abi.isAndroid();

/// Points the executable's `environ` at libc's real one and copies every variable into SDL's environment (which SDL may
/// already have created empty). Does nothing when `environ` is fine. Call before SDL reads any variable.
pub fn repair() void {
    if (comptime !have_libc_environ) return;
    // A nullable view of the variable: the stale copy is a null pointer, not an empty list.
    const current = @extern(*const ?[*:null]?[*:0]u8, .{ .name = "environ" });
    if (current.* != null) return;
    // RTLD_NEXT: the next object after the executable, which is libc. The executable's own `environ` is the stale copy.
    const rtld_next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    const slot: *const ?[*:null]?[*:0]u8 = @ptrCast(@alignCast(std.c.dlsym(rtld_next, "environ") orelse return));
    const real = slot.* orelse return;
    if (real[0] == null) return;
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
