const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const linux = std.os.linux;
const io = std.Io.Threaded.global_single_threaded.io();

const log_count = 16;
const line_bytes = 192;
const trace_count = 32;
const module_capacity = 24;
const build_id_missing = "unavailable";
pub const max_report_bytes = 16 * 1024;
const elf_signals = builtin.os.tag == .linux;
const Line = struct { bytes: [line_bytes]u8 = undefined, len: usize = 0 };

var path: [std.fs.max_path_bytes:0]u8 = undefined;
var temp_path: [std.fs.max_path_bytes:0]u8 = undefined;
var path_len: usize = 0;
var header: [512]u8 = undefined;
var header_len: usize = 0;
var output: [max_report_bytes]u8 = undefined;
var modules: [module_capacity]Image = undefined;
var module_count: usize = 0;
var modules_truncated = false;
var main_image: Image = .{};
var enabled: std.atomic.Value(bool) = .init(false);
// Positive values identify the writer. -1 means the report attempt finished.
var writer: std.atomic.Value(i32) = .init(0);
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
    @memcpy(temp_path[0..dir.len], dir);
    @memcpy(temp_path[dir.len..][0..suffix.len], "/last.tmp");
    @memcpy(path[dir.len..][0..suffix.len], suffix);
    path_len = dir.len + suffix.len;
    path[path_len] = 0;
    temp_path[path_len] = 0;

    main_image = .{};
    module_count = 0;
    modules_truncated = false;
    if (elf_signals) {
        var exe: [std.fs.max_path_bytes]u8 = undefined;
        const len = std.Io.Dir.cwd().readLink(io, "/proc/self/exe", &exe) catch 0;
        var exe_name: []const u8 = if (len == 0) "<executable>" else exe[0..len];
        _ = std.c.dl_iterate_phdr(collectImage, @ptrCast(&exe_name));
    }
    if (builtin.os.tag.isDarwin()) main_image.base = @bitCast(std.c._dyld_get_image_vmaddr_slide(0));
    if (builtin.os.tag == .windows) main_image.base = @intFromPtr(std.os.windows.peb().ImageBaseAddress);
    var version_line: [256]u8 = undefined;
    const version_bytes = singleLine(&version_line, version);
    header_len = (try std.fmt.bufPrint(&header, "GabKit crash report v2\nbuild-id: {s}\nload-base: 0x{x}\nos: {s}\narch: {s}\nabi: {s}\napp-version: {s}\n", .{ main_image.buildId(), main_image.base, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.abi), version_bytes })).len;
    lines = @splat(.{});
    next_line = 0;
    writer.store(0, .release);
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
    if (!claim(if (elf_signals) linux.gettid() else 1)) return;
    defer writer.store(-1, .release);
    var addresses: [trace_count]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{ .first_address = first }, &addresses);
    record(kind, message, null, if (trace.return_addresses.len != 0) trace.return_addresses else &.{first});
}

fn claim(thread: i32) bool {
    return enabled.load(.acquire) and writer.cmpxchgStrong(0, thread, .acq_rel, .acquire) == null;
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
    report.append("\nmodules:\n");
    for (modules[0..module_count], 0..) |*image, i| {
        report.hex(i);
        report.append(" ");
        report.hex(image.start);
        report.append(" ");
        report.hex(image.end);
        report.append(" ");
        report.hex(image.base);
        report.append(" ");
        report.append(image.buildId());
        report.append(" ");
        report.append(image.name[0..image.name_len]);
        report.append("\n");
    }
    if (modules_truncated) report.append("(module table truncated)\n");
    report.append("stack:\n");
    for (stack) |addr| {
        report.hex(addr);
        report.append(" ");
        for (modules[0..module_count], 0..) |*image, i| {
            if (addr >= image.start and addr < image.end) {
                report.hex(i);
                break;
            }
        } else report.append("?");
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
        const fd = std.c.open(temp_path[0..path_len :0], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
        if (fd < 0) return;
        var offset: usize = 0;
        while (offset < report.len) {
            const n = std.c.write(fd, output[offset..].ptr, report.len - offset);
            if (n < 0 and std.c.errno(n) == .INTR) continue;
            if (n <= 0) break;
            offset += @intCast(n);
        }
        if (std.c.close(fd) == 0 and offset == report.len) _ = std.c.rename(&temp_path, &path);
    } else {
        const dir = std.Io.Dir.cwd();
        dir.writeFile(io, .{ .sub_path = temp_path[0..path_len], .data = output[0..report.len] }) catch return;
        dir.rename(temp_path[0..path_len], dir, path[0..path_len], io) catch {};
    }
}

const Image = struct {
    base: usize = 0,
    start: usize = std.math.maxInt(usize),
    end: usize = 0,
    id: [128]u8 = undefined,
    id_len: usize = 0,
    name: [192]u8 = undefined,
    name_len: usize = 0,

    fn buildId(image: *const Image) []const u8 {
        return if (image.id_len != 0) image.id[0..image.id_len] else build_id_missing;
    }
};

fn collectImage(info: *std.c.dl_phdr_info, _: usize, data: ?*anyopaque) callconv(.c) c_int {
    const headers = info.phdr[0..info.phnum];
    var image: Image = .{ .base = info.addr };
    var is_main = false;
    const anchor = @intFromPtr(&collectImage);
    for (headers) |ph| {
        if (ph.type != .LOAD or ph.memsz == 0) continue;
        const start = info.addr + ph.vaddr;
        image.start = @min(image.start, start);
        image.end = @max(image.end, start + ph.memsz);
        if (ph.flags.X and anchor >= start and anchor - start < ph.memsz) is_main = true;
    }
    if (image.end <= image.start) return 0;
    if (module_count == modules.len and !is_main) {
        modules_truncated = true;
        return 0;
    }

    const exe_name: *const []const u8 = @ptrCast(@alignCast(data.?));
    const loaded_name = if (info.name) |name| std.mem.span(name) else "";
    image.name_len = singleLine(&image.name, if (loaded_name.len != 0) loaded_name else exe_name.*).len;
    findBuildId(&image, headers);
    if (is_main) main_image = image;
    if (module_count == modules.len) {
        // Keep the app image even when the loader enumerates it late.
        modules_truncated = true;
        modules[modules.len - 1] = image;
    } else {
        modules[module_count] = image;
        module_count += 1;
    }
    return 0;
}

fn findBuildId(image: *Image, headers: []const std.elf.ElfN.Phdr) void {
    for (headers) |ph| {
        if (ph.type != .NOTE or ph.filesz == 0) continue;
        for (headers) |load| {
            if (load.type != .LOAD or !load.flags.R or ph.vaddr < load.vaddr) continue;
            const offset = ph.vaddr - load.vaddr;
            if (offset <= load.filesz and ph.filesz <= load.filesz - offset) break;
        } else continue;
        const ptr: [*]const u8 = @ptrFromInt(image.base + ph.vaddr);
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
            if (tag == std.elf.NT_GNU_BUILD_ID and std.mem.eql(u8, notes[0..name_len], "GNU\x00") and desc_len > 0 and desc_len <= image.id.len / 2) {
                const digits = "0123456789abcdef";
                for (notes[desc_start..][0..desc_len], 0..) |byte, i| {
                    image.id[i * 2] = digits[byte >> 4];
                    image.id[i * 2 + 1] = digits[byte & 15];
                }
                image.id_len = desc_len * 2;
                return;
            }
            const next = std.mem.alignForward(usize, desc_start + desc_len, 4);
            if (next > notes.len) break;
            notes = notes[next..];
        }
    }
}

const Signals = struct {
    const signals: []const std.c.SIG = &.{ .SEGV, .BUS, .ILL, .FPE, .ABRT };
    var previous: [signals.len]std.c.Sigaction = undefined;
    var installed: usize = 0;
    var handoff_thread: std.atomic.Value(linux.pid_t) = .init(0);
    var old_stack: linux.stack_t = undefined;
    var alternate: [64 * 1024]u8 align(16) = undefined;
    var stack_installed = false;
    var stack_low: usize = 0;
    var stack_high: usize = 0;
    var stack_thread: linux.pid_t = 0;

    extern "c" fn pthread_getattr_np(std.c.pthread_t, *std.c.pthread_attr_t) c_int;
    extern "c" fn pthread_attr_getstack(*const std.c.pthread_attr_t, *?*anyopaque, *usize) c_int;

    fn install() !void {
        handoff_thread.store(0, .release);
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
            .flags = linux.SA.SIGINFO | linux.SA.ONSTACK,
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
        const thread = linux.gettid();
        const pause: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        if (handoff_thread.cmpxchgStrong(0, thread, .acq_rel, .acquire)) |owner| {
            // Let the original thread reach the native crash handler first. That
            // handler can in turn raise a fatal signal on the same thread.
            if (owner != thread) {
                // If this fault interrupted report writing, the handoff thread
                // must proceed without waiting for the abandoned temporary file.
                _ = writer.cmpxchgStrong(thread, -1, .acq_rel, .acquire);
                while (true) _ = std.c.nanosleep(&pause, null);
            }
        }
        const synchronous = info.code > 0 and sig != .ABRT;
        const writes_report = claim(thread);
        if (writes_report) {
            var addresses: [trace_count]usize = undefined;
            const count = signalTrace(ctx, &addresses);
            const fault = if (synchronous) @intFromPtr(info.fields.sigfault.addr) else null;
            record("signal", switch (sig) {
                .SEGV => "SIGSEGV",
                .BUS => "SIGBUS",
                .ILL => "SIGILL",
                .FPE => "SIGFPE",
                .ABRT => "SIGABRT",
                else => "unknown",
            }, fault, addresses[0..count]);
        } else {
            while (true) {
                const owner = writer.load(.acquire);
                // A fault during this thread's panic reporting cannot wait for itself.
                if (owner <= 0 or owner == thread) break;
                _ = std.c.nanosleep(&pause, null);
            }
        }

        for (signals, &previous) |caught, *old| {
            if (sig != caught) continue;
            if (std.c.sigaction(sig, old, null) != 0) exitForSignal(sig);
            break;
        }
        // Re-fault with the original context so native crash handlers see the real PC.
        if (!synchronous and std.c.raise(sig) != 0) exitForSignal(sig);
        if (writes_report) writer.store(-1, .release);
    }

    fn exitForSignal(sig: std.c.SIG) noreturn {
        std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
    }

    fn signalTrace(ctx: ?*anyopaque, out: *[trace_count]usize) usize {
        const ptr = ctx orelse return 0;
        // The kernel signal frame uses these prefixes on both glibc and Bionic.
        const pc, const sp, var fp, const lr = switch (builtin.cpu.arch) {
            .x86_64 => blk: {
                const Context = extern struct {
                    flags: usize,
                    link: usize,
                    stack: linux.stack_t,
                    registers: [17]usize,
                };
                const u: *const Context = @ptrCast(@alignCast(ptr));
                break :blk .{ u.registers[16], u.registers[15], u.registers[10], 0 };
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
                break :blk .{ u.pc, u.sp, u.x[29], u.x[30] };
            },
            else => return 0,
        };
        out[0] = pc;
        var count: usize = 1;
        if (lr != 0) {
            out[count] = lr;
            count += 1;
        }
        if (linux.gettid() != stack_thread or sp < stack_low or sp >= stack_high) return count;
        var skip_lr_duplicate = lr != 0;
        while (count < out.len and fp >= sp and fp <= stack_high - 2 * @sizeOf(usize) and fp % @alignOf(usize) == 0) {
            const frame: *const volatile [2]usize = @ptrFromInt(fp);
            const next = frame[0];
            const ra = frame[1];
            if (ra == 0) break;
            if (!skip_lr_duplicate or lr != ra) {
                out[count] = ra;
                count += 1;
            }
            skip_lr_duplicate = false;
            if (next <= fp) break;
            fp = next;
        }
        return count;
    }
};
