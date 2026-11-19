const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const linux = std.os.linux;
const io = std.Io.Threaded.global_single_threaded.io();

const log_count = 16;
const line_bytes = 192;
const trace_count = 32;
const elf_signals = builtin.os.tag == .linux;
const Line = struct { bytes: [line_bytes]u8 = undefined, len: usize = 0 };

var path: [std.fs.max_path_bytes:0]u8 = undefined;
var path_len: usize = 0;
var header: [512]u8 = undefined;
var header_len: usize = 0;
var output: [8192]u8 = undefined;
var enabled: std.atomic.Value(bool) = .init(false);
var claimed: std.atomic.Value(bool) = .init(false);
var log_lock: std.atomic.Value(bool) = .init(false);
var lines: [log_count]Line = @splat(.{});
var next_line: usize = 0;
var previous_log: sdl.SDL_LogOutputFunction = null;
var previous_log_data: ?*anyopaque = null;

pub const panic = std.debug.FullPanic(onPanic);

/// Returns null when there is no report, it cannot be read, or buf is too small.
pub fn pending(buf: []u8) ?[]const u8 {
    if (path_len == 0) return null;
    const file = std.Io.Dir.cwd().openFile(io, path[0..path_len], .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return null;
    var extra: [1]u8 = undefined;
    if ((file.readPositionalAll(io, &extra, n) catch return null) != 0) return null;
    return buf[0..n];
}

pub fn clear() void {
    if (path_len != 0) std.Io.Dir.cwd().deleteFile(io, path[0..path_len]) catch {};
}

pub fn init(org: [:0]const u8, app: [:0]const u8, version: []const u8) !void {
    if (enabled.load(.acquire)) return error.CrashCaptureAlreadyInitialized;
    path_len = 0;
    const pref = sdl.SDL_GetPrefPath(org.ptr, app.ptr) orelse return error.CrashPrefPath;
    defer sdl.SDL_free(pref);
    const dir = try std.fmt.bufPrint(&path, "{s}crash", .{std.mem.span(pref)});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const suffix = "/last.txt";
    if (dir.len + suffix.len >= path.len) return error.NameTooLong;
    @memcpy(path[dir.len..][0..suffix.len], suffix);
    path_len = dir.len + suffix.len;
    path[path_len] = 0;

    var image: Image = .{};
    if (elf_signals) _ = std.c.dl_iterate_phdr(findImage, &image);
    if (builtin.os.tag.isDarwin()) image.base = @bitCast(std.c._dyld_get_image_vmaddr_slide(0));
    if (builtin.os.tag == .windows) image.base = @intFromPtr(std.os.windows.peb().ImageBaseAddress);
    var version_line: [256]u8 = undefined;
    const version_bytes = singleLine(&version_line, version);
    header_len = (try std.fmt.bufPrint(&header, "GabKit crash report v1\nbuild-id: {s}\nload-base: 0x{x}\nos: {s}\narch: {s}\nabi: {s}\napp-version: {s}\n", .{ image.id[0..image.id_len], image.base, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.abi), version_bytes })).len;
    lines = @splat(.{});
    next_line = 0;
    claimed.store(false, .release);
    sdl.SDL_GetLogOutputFunction(&previous_log, &previous_log_data);
    sdl.SDL_SetLogOutputFunction(captureLog, null);
    errdefer sdl.SDL_SetLogOutputFunction(previous_log, previous_log_data);
    enabled.store(true, .release);
    errdefer enabled.store(false, .release);
    if (elf_signals) try Signals.install();
}

pub fn deinit() void {
    if (!enabled.swap(false, .acq_rel)) return;
    if (elf_signals) Signals.restore();
    sdl.SDL_SetLogOutputFunction(previous_log, previous_log_data);
}

/// A game with a custom logger can supply lines directly.
pub fn log(line: []const u8) void {
    if (!enabled.load(.acquire) or log_lock.swap(true, .acquire)) return;
    defer log_lock.store(false, .release);
    const slot = &lines[next_line];
    slot.len = singleLine(&slot.bytes, line).len;
    next_line = (next_line + 1) % log_count;
}

fn singleLine(dst: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    for (src) |byte| {
        const printable = byte >= 0x20 and byte < 0x7f and byte != '\\';
        if (printable) {
            if (n == dst.len) break;
            dst[n] = byte;
            n += 1;
        } else {
            if (dst.len - n < 4) break;
            const digits = "0123456789abcdef";
            dst[n..][0..4].* = .{ '\\', 'x', digits[byte >> 4], digits[byte & 15] };
            n += 4;
        }
    }
    return dst[0..n];
}

fn captureLog(_: ?*anyopaque, category: c_int, priority: sdl.SDL_LogPriority, message: [*c]const u8) callconv(.c) void {
    if (message != null) log(std.mem.span(message));
    if (previous_log) |forward| forward(previous_log_data, category, priority, message);
}

pub noinline fn callbackFailure(failure: anyerror) void {
    recordStack("callback", @errorName(failure), @returnAddress());
}

noinline fn onPanic(message: []const u8, first: ?usize) noreturn {
    recordStack("panic", message, first orelse @returnAddress());
    std.debug.defaultPanic(message, first);
}

noinline fn recordStack(kind: []const u8, message: []const u8, first: usize) void {
    if (!claim()) return;
    var addresses: [trace_count]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{ .first_address = first }, &addresses);
    record(kind, message, null, if (trace.return_addresses.len != 0) trace.return_addresses else &.{first});
}

fn claim() bool {
    return enabled.load(.acquire) and !claimed.swap(true, .acq_rel);
}

const Report = struct {
    len: usize = 0,

    fn append(r: *Report, bytes: []const u8) void {
        const n = @min(bytes.len, output.len - r.len);
        @memcpy(output[r.len..][0..n], bytes[0..n]);
        r.len += n;
    }

    fn hex(r: *Report, value: usize) void {
        const digits = "0123456789abcdef";
        var buf: [2 + @sizeOf(usize) * 2]u8 = undefined;
        buf[0..2].* = "0x".*;
        for (buf[2..], 0..) |*c, i| {
            const shift: std.math.Log2Int(usize) = @intCast((buf.len - 3 - i) * 4);
            c.* = digits[(value >> shift) & 15];
        }
        r.append(&buf);
    }
};

fn record(kind: []const u8, message: []const u8, fault: ?usize, stack: []const usize) void {
    var report: Report = .{};
    report.append(header[0..header_len]);
    report.append("kind: ");
    report.append(kind);
    report.append("\nmessage: ");
    report.len += singleLine(output[report.len..][0..1024], message).len;
    if (fault) |addr| {
        report.append("\nfault-address: ");
        report.hex(addr);
    }
    report.append("\nstack:\n");
    for (stack) |addr| {
        report.hex(addr);
        report.append("\n");
    }
    report.append("logs:\n");
    if (!log_lock.swap(true, .acquire)) {
        for (0..log_count) |i| {
            const line = &lines[(next_line + i) % log_count];
            if (line.len == 0) continue;
            report.append(line.bytes[0..line.len]);
            report.append("\n");
        }
        log_lock.store(false, .release);
    }

    if (elf_signals) {
        const fd = std.c.open(path[0..path_len :0], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
        if (fd < 0) return;
        var offset: usize = 0;
        while (offset < report.len) {
            const n = std.c.write(fd, output[offset..].ptr, report.len - offset);
            if (n <= 0) break;
            offset += @intCast(n);
        }
        _ = std.c.close(fd);
    } else {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path[0..path_len], .data = output[0..report.len] }) catch {};
    }
}

const Image = struct {
    base: usize = 0,
    id: [128]u8 = "unavailable".* ++ @as([117]u8, @splat(0)),
    id_len: usize = "unavailable".len,
};

fn findImage(info: *std.c.dl_phdr_info, _: usize, data: ?*anyopaque) callconv(.c) c_int {
    const image: *Image = @ptrCast(@alignCast(data.?));
    const headers = info.phdr[0..info.phnum];
    const anchor = @intFromPtr(&findImage);
    for (headers) |ph| {
        if (ph.type != .LOAD or !ph.flags.X) continue;
        const start = info.addr + ph.vaddr;
        if (anchor >= start and anchor - start < ph.memsz) break;
    } else return 0;
    image.base = info.addr;
    for (headers) |ph| {
        if (ph.type != .NOTE or ph.filesz == 0) continue;
        const ptr: [*]const u8 = @ptrFromInt(info.addr + ph.vaddr);
        var notes = ptr[0..ph.filesz];
        while (notes.len >= 12) {
            const endian = builtin.cpu.arch.endian();
            const name_len: usize = std.mem.readInt(u32, notes[0..4], endian);
            const desc_len: usize = std.mem.readInt(u32, notes[4..8], endian);
            const tag = std.mem.readInt(u32, notes[8..12], endian);
            notes = notes[12..];
            if (name_len > notes.len) break;
            const desc_start = std.mem.alignForward(usize, name_len, 4);
            if (desc_start > notes.len or desc_len > notes.len - desc_start) break;
            if (tag == 3 and std.mem.eql(u8, notes[0..name_len], "GNU\x00") and desc_len > 0 and desc_len <= image.id.len / 2) {
                const digits = "0123456789abcdef";
                for (notes[desc_start..][0..desc_len], 0..) |byte, i| {
                    image.id[i * 2] = digits[byte >> 4];
                    image.id[i * 2 + 1] = digits[byte & 15];
                }
                image.id_len = desc_len * 2;
                return 1;
            }
            const next = std.mem.alignForward(usize, desc_start + desc_len, 4);
            if (next > notes.len) break;
            notes = notes[next..];
        }
    }
    return 1;
}

const Signals = struct {
    const signals: []const std.c.SIG = &.{ .SEGV, .BUS, .ILL, .FPE, .ABRT };
    var previous: [signals.len]std.c.Sigaction = undefined;
    var installed: usize = 0;
    var old_stack: linux.stack_t = undefined;
    var alternate: [64 * 1024]u8 align(16) = undefined;
    var stack_installed = false;
    var stack_low: usize = 0;
    var stack_high: usize = 0;
    var stack_thread: linux.pid_t = 0;

    extern "c" fn pthread_getattr_np(std.c.pthread_t, *std.c.pthread_attr_t) c_int;
    extern "c" fn pthread_attr_getstack(*const std.c.pthread_attr_t, *?*anyopaque, *usize) c_int;

    fn install() !void {
        var attr: std.c.pthread_attr_t = undefined;
        if (pthread_getattr_np(std.c.pthread_self(), &attr) == 0) {
            defer _ = std.c.pthread_attr_destroy(&attr);
            var addr: ?*anyopaque = null;
            var len: usize = 0;
            if (pthread_attr_getstack(&attr, &addr, &len) == 0) {
                stack_low = @intFromPtr(addr);
                stack_high = stack_low + len;
                stack_thread = linux.gettid();
            }
        }
        if (linux.sigaltstack(&.{ .sp = &alternate, .size = alternate.len, .flags = 0 }, &old_stack) != 0)
            return error.CrashSignalStack;
        stack_installed = true;
        errdefer restore();
        var mask: std.c.sigset_t = undefined;
        _ = std.c.sigemptyset(&mask);
        for (signals) |sig| _ = std.c.sigaddset(&mask, sig);
        const action: std.c.Sigaction = .{
            .handler = .{ .sigaction = handle },
            .mask = mask,
            .flags = linux.SA.SIGINFO | linux.SA.ONSTACK | linux.SA.RESETHAND,
        };
        for (signals, &previous) |sig, *old| {
            if (std.c.sigaction(sig, &action, old) != 0) return error.CrashSignalHandler;
            installed += 1;
        }
    }

    fn restore() void {
        for (signals[0..installed], previous[0..installed]) |sig, *old| _ = std.c.sigaction(sig, old, null);
        installed = 0;
        if (stack_installed) _ = linux.sigaltstack(&old_stack, null);
        stack_installed = false;
        stack_thread = 0;
    }

    fn handle(sig: std.c.SIG, info: *const std.c.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
        if (claim()) {
            var addresses: [trace_count]usize = undefined;
            const count = signalTrace(ctx, &addresses);
            const fault = if (info.code > 0 and sig != .ABRT) @intFromPtr(info.fields.sigfault.addr) else null;
            record("signal", switch (sig) {
                .SEGV => "SIGSEGV",
                .BUS => "SIGBUS",
                .ILL => "SIGILL",
                .FPE => "SIGFPE",
                .ABRT => "SIGABRT",
                else => "unknown",
            }, fault, addresses[0..count]);
        }
        // SA_RESETHAND already restored the default disposition. The signal is
        // blocked until this handler returns, so delivery resumes on this thread.
        if (std.c.raise(@fromBackingInt(@intCast(@backingInt(sig)))) != 0) std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
    }

    fn signalTrace(ctx: ?*anyopaque, out: *[trace_count]usize) usize {
        const ptr = ctx orelse return 0;
        // The kernel signal frame uses these prefixes on both glibc and Bionic.
        const pc, const sp, var fp = switch (builtin.cpu.arch) {
            .x86_64 => blk: {
                const Context = extern struct {
                    flags: usize,
                    link: usize,
                    stack: linux.stack_t,
                    registers: [17]usize,
                };
                const u: *const Context = @ptrCast(@alignCast(ptr));
                break :blk .{ u.registers[16], u.registers[15], u.registers[10] };
            },
            .aarch64 => blk: {
                const Context = extern struct {
                    flags: usize,
                    link: usize,
                    stack: linux.stack_t,
                    mask: [128]u8,
                    fault: usize align(16),
                    x: [31]usize,
                    sp: usize,
                    pc: usize,
                };
                const u: *const Context = @ptrCast(@alignCast(ptr));
                break :blk .{ u.pc, u.sp, u.x[29] };
            },
            else => return 0,
        };
        out[0] = pc;
        var count: usize = 1;
        if (linux.gettid() != stack_thread or sp < stack_low or sp >= stack_high) return count;
        while (count < out.len and fp >= sp and fp <= stack_high - 2 * @sizeOf(usize) and fp % @alignOf(usize) == 0) {
            const frame: *const volatile [2]usize = @ptrFromInt(fp);
            const next = frame[0];
            const ra = frame[1];
            if (ra == 0) break;
            out[count] = ra;
            count += 1;
            if (next <= fp) break;
            fp = next;
        }
        return count;
    }
};
