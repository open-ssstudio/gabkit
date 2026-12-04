const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const linux = std.os.linux;
const io = std.Io.Threaded.global_single_threaded.io();
const hostlog = @import("log.zig");

const log_count = 16;
const line_bytes = 192;
pub const trace_count = 32;
const module_capacity = 512;
const image_name_bytes = 192;
const module_index_mask: u8 = 1;
// Each pinned report adds this; the table is republished only while no report holds it.
const module_reader: u8 = 2;
const build_id_missing = "unavailable";
pub const max_report_bytes = 16 * 1024;
const elf_signals = builtin.os.tag == .linux;
const Line = struct { bytes: [line_bytes]u8 = undefined, len: usize = 0 };

var path: [std.fs.max_path_bytes:0]u8 = undefined;
var temp_path: [std.fs.max_path_bytes:0]u8 = undefined;
var path_len: usize = 0;
var previous_path: [std.fs.max_path_bytes]u8 = undefined;
var previous_len: usize = 0;
var header: [512]u8 = undefined;
var header_len: usize = 0;
var output: [max_report_bytes]u8 = undefined;
var module_tables: [2]ModuleTable = undefined;
var module_state: std.atomic.Value(u8) = .init(0);
var module_refresh_lock: std.Io.Mutex = .init;
var init_thread: std.Thread.Id = undefined;
var enabled: std.atomic.Value(bool) = .init(false);
// Positive values identify the writer. -1 means the report attempt finished.
var writer: std.atomic.Value(i32) = .init(0);
var log_lock: std.atomic.Value(bool) = .init(false);
var lines: [log_count]Line = @splat(.{});
var next_line: usize = 0;
var previous_log: sdl.SDL_LogOutputFunction = null;
var previous_log_data: ?*anyopaque = null;

/// The game's panic handler. A hardened build (`HostOptions.harden`) has its own: the std handlers print error and union tag
/// names and a symbolized stack trace, none of which a hardened binary may carry. The report has the failure and the raw stack;
/// `gk-crash` decodes them (docs/host.md "Hardened builds").
pub const panic = if (hostlog.harden) HardenedPanic else std.debug.FullPanic(onPanic);

/// Returns null when there is no report, it cannot be read, or buf is too small.
pub fn pending(buf: []u8) ?[]const u8 {
    if (previous_len == 0) return null;
    const file = std.Io.Dir.cwd().openFile(io, previous_path[0..previous_len], .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return null;
    var extra: [1]u8 = undefined;
    if ((file.readPositionalAll(io, &extra, n) catch return null) != 0) return null;
    return buf[0..n];
}

pub fn clear() void {
    if (previous_len != 0) std.Io.Dir.cwd().deleteFile(io, previous_path[0..previous_len]) catch {};
}

pub fn init(org: [:0]const u8, app: [:0]const u8, version: []const u8) !void {
    if (enabled.load(.acquire)) return error.CrashCaptureAlreadyInitialized;
    previous_len = 0;
    const pref = sdl.SDL_GetPrefPath(org.ptr, app.ptr) orelse return error.CrashPrefPath;
    defer sdl.SDL_free(pref);
    const dir = try std.fmt.bufPrint(&path, "{s}crash", .{std.mem.span(pref)});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const last = "/last.txt";
    const prior = "/previous.txt";
    if (dir.len + prior.len > previous_path.len) return error.NameTooLong;
    @memcpy(previous_path[0..dir.len], dir);
    @memcpy(previous_path[dir.len..][0..prior.len], prior);
    @memcpy(temp_path[0..dir.len], dir);
    @memcpy(temp_path[dir.len..][0..last.len], "/last.tmp");
    @memcpy(path[dir.len..][0..last.len], last);
    path_len = dir.len + last.len;
    path[path_len] = 0;
    temp_path[path_len] = 0;
    const prior_len = dir.len + prior.len;
    cwd.rename(path[0..path_len], cwd, previous_path[0..prior_len], io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    previous_len = prior_len;

    var main_image: Image = .{};
    if (elf_signals) {
        refreshModuleTable();
        main_image = module_tables[module_state.load(.acquire)].images[0];
    }
    if (builtin.os.tag.isDarwin()) main_image.base = @bitCast(std.c._dyld_get_image_vmaddr_slide(0));
    if (builtin.os.tag == .windows) main_image.base = @intFromPtr(std.os.windows.peb().ImageBaseAddress);
    var version_line: [256]u8 = undefined;
    var id_hex: [Image.id_bytes * 2]u8 = undefined;
    const version_bytes = singleLine(&version_line, version);
    header_len = (try std.fmt.bufPrint(&header, "GabKit crash report v2\nbuild-id: {s}\nload-base: 0x{x}\nos: {s}\narch: {s}\nabi: {s}\napp-version: {s}\n", .{ main_image.buildId(&id_hex), main_image.base, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.abi), version_bytes })).len;
    init_thread = std.Thread.getCurrentId();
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
    if (!enabled.load(.acquire)) return;
    std.debug.assert(std.Thread.getCurrentId() == init_thread);
    enabled.store(false, .release);
    if (elf_signals) Signals.restore();
    sdl.SDL_SetLogOutputFunction(previous_log, previous_log_data);
}

/// Refresh the ELF image snapshot after loading or unloading a shared library.
pub fn refreshModules() void {
    if (elf_signals and enabled.load(.acquire)) refreshModuleTable();
}

fn refreshModuleTable() void {
    module_refresh_lock.lockUncancelable(io);
    defer module_refresh_lock.unlock(io);
    const active = module_state.load(.acquire) & module_index_mask;
    const next = active ^ module_index_mask;
    const table = &module_tables[next];
    table.count = 1;
    table.truncated = false;
    table.names_len = image_name_bytes;
    table.images[0] = .{};
    var exe: [std.fs.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().readLink(io, "/proc/self/exe", &exe) catch 0;
    var context: ModuleScan = .{ .table = table, .exe_name = if (len == 0) "<executable>" else exe[0..len] };
    _ = std.c.dl_iterate_phdr(collectImage, @ptrCast(&context));

    // While the report pins the active slot, leave this refresh unpublished.
    _ = module_state.cmpxchgStrong(active, next, .acq_rel, .acquire);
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
    if (previous_log) |previous| previous(previous_log_data, category, priority, message);
}

pub noinline fn callbackFailure(failure: anyerror) void {
    recordStack("callback", hostlog.errorText(failure), @returnAddress());
}

noinline fn onPanic(message: []const u8, first: ?usize) noreturn {
    recordStack("panic", message, first orelse @returnAddress());
    std.debug.defaultPanic(message, first);
}

noinline fn onHardenedPanic(message: []const u8, first: ?usize) noreturn {
    recordStack("panic", message, first orelse @returnAddress());
    std.process.abort();
}

/// `std.debug.FullPanic`'s functions with messages that carry no names: an error is its code, a union tag its number.
const HardenedPanic = struct {
    pub const call = onHardenedPanic;

    fn fail(comptime fmt: []const u8, args: anytype, first: usize) noreturn {
        @branchHint(.cold);
        var buf: [96]u8 = undefined;
        onHardenedPanic(std.fmt.bufPrint(&buf, fmt, args) catch fmt, first);
    }

    pub fn sentinelMismatch(_: anytype, _: anytype) noreturn {
        @branchHint(.cold);
        onHardenedPanic("sentinel mismatch", @returnAddress());
    }
    pub fn unwrapError(err: anyerror) noreturn {
        @branchHint(.cold);
        fail("attempt to unwrap error: {s}", .{hostlog.errorText(err)}, @returnAddress());
    }
    pub fn outOfBounds(index: usize, len: usize) noreturn {
        @branchHint(.cold);
        fail("index out of bounds: index {d}, len {d}", .{ index, len }, @returnAddress());
    }
    pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
        @branchHint(.cold);
        fail("start index {d} is larger than end index {d}", .{ start, end }, @returnAddress());
    }
    pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
        @branchHint(.cold);
        fail("access of union field {d} while field {d} is active", .{ @backingInt(accessed), @backingInt(active) }, @returnAddress());
    }
    pub fn sliceCastLenRemainder(src_len: usize) noreturn {
        @branchHint(.cold);
        fail("slice length '{d}' does not divide exactly into destination elements", .{src_len}, @returnAddress());
    }
    pub fn unexpectedErrorCode(err: anyerror) noreturn {
        @branchHint(.cold);
        fail("unexpected error code, found {s}", .{hostlog.errorText(err)}, @returnAddress());
    }
    pub fn reachedUnreachable() noreturn {
        @branchHint(.cold);
        onHardenedPanic("reached unreachable code", @returnAddress());
    }
    pub fn unwrapNull() noreturn {
        @branchHint(.cold);
        onHardenedPanic("attempt to use null value", @returnAddress());
    }
    pub fn castToNull() noreturn {
        @branchHint(.cold);
        onHardenedPanic("cast causes pointer to be null", @returnAddress());
    }
    pub fn incorrectAlignment() noreturn {
        @branchHint(.cold);
        onHardenedPanic("incorrect alignment", @returnAddress());
    }
    pub fn invalidErrorCode() noreturn {
        @branchHint(.cold);
        onHardenedPanic("invalid error code", @returnAddress());
    }
    pub fn integerOutOfBounds() noreturn {
        @branchHint(.cold);
        onHardenedPanic("integer does not fit in destination type", @returnAddress());
    }
    pub fn integerOverflow() noreturn {
        @branchHint(.cold);
        onHardenedPanic("integer overflow", @returnAddress());
    }
    pub fn shlOverflow() noreturn {
        @branchHint(.cold);
        onHardenedPanic("left shift overflowed bits", @returnAddress());
    }
    pub fn shrOverflow() noreturn {
        @branchHint(.cold);
        onHardenedPanic("right shift overflowed bits", @returnAddress());
    }
    pub fn divideByZero() noreturn {
        @branchHint(.cold);
        onHardenedPanic("division by zero", @returnAddress());
    }
    pub fn exactDivisionRemainder() noreturn {
        @branchHint(.cold);
        onHardenedPanic("exact division produced remainder", @returnAddress());
    }
    pub fn integerPartOutOfBounds() noreturn {
        @branchHint(.cold);
        onHardenedPanic("integer part of floating point value out of bounds", @returnAddress());
    }
    pub fn corruptSwitch() noreturn {
        @branchHint(.cold);
        onHardenedPanic("switch on corrupt value", @returnAddress());
    }
    pub fn shiftRhsTooBig() noreturn {
        @branchHint(.cold);
        onHardenedPanic("shift amount is greater than the type size", @returnAddress());
    }
    pub fn invalidEnumValue() noreturn {
        @branchHint(.cold);
        onHardenedPanic("invalid enum value", @returnAddress());
    }
    pub fn forLenMismatch() noreturn {
        @branchHint(.cold);
        onHardenedPanic("for loop over objects with non-equal lengths", @returnAddress());
    }
    pub fn copyLenMismatch() noreturn {
        @branchHint(.cold);
        onHardenedPanic("source and destination arguments have non-equal lengths", @returnAddress());
    }
    pub fn memcpyAlias() noreturn {
        @branchHint(.cold);
        onHardenedPanic("@memcpy arguments alias", @returnAddress());
    }
    pub fn noreturnReturned() noreturn {
        @branchHint(.cold);
        onHardenedPanic("'noreturn' function returned", @returnAddress());
    }
    pub fn loadUninstantiableType() noreturn {
        @branchHint(.cold);
        onHardenedPanic("attempt to load uninstantiable type", @returnAddress());
    }
};

noinline fn recordStack(kind: []const u8, message: []const u8, first: usize) void {
    if (!claim(if (elf_signals) linux.gettid() else 1)) return;
    defer writer.store(-1, .release);
    var addresses: [trace_count]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{ .first_address = first }, &addresses);
    record(kind, message, null, if (trace.return_addresses.len != 0) trace.return_addresses else &.{first});
    if (forward_supported) forwardReport(kind, message);
}

/// Hands a panic or callback failure to another reporter (Crashlytics through `host.firebase`) after GabKit's report is
/// on disk. `lines` is the log ring, oldest first. Never called from a signal handler: a forward may call code that is
/// not async-signal-safe. Set once at init, before anything can fail.
pub const Forward = *const fn (kind: []const u8, message: []const u8, lines: []const []const u8) void;
pub var forward: ?Forward = null;
/// Only Firebase builds and debug builds (the hook's test) look at `forward`, so a release build without Firebase is
/// unchanged.
const forward_supported = @import("host_options").firebase or builtin.mode == .debug;

fn forwardReport(kind: []const u8, message: []const u8) void {
    const hook = forward orelse return;
    var ring: Ring = .{};
    hook(kind, message, ring.take());
}

/// A copy of the log ring (`host.firebase.recordError` attaches it to a non-fatal). No allocation; about 3 KiB, so keep
/// it on the stack of the call that uses it.
pub const Ring = struct {
    copies: [log_count]Line = undefined,
    views: [log_count][]const u8 = undefined,

    /// The ring's lines, oldest first; empty while another thread writes a line.
    pub fn take(self: *Ring) []const []const u8 {
        var n: usize = 0;
        if (!log_lock.swap(true, .acquire)) {
            for (0..log_count) |i| {
                const line = &lines[(next_line + i) % log_count];
                if (line.len == 0) continue;
                self.copies[n] = line.*;
                n += 1;
            }
            log_lock.store(false, .release);
        }
        for (self.copies[0..n], self.views[0..n]) |*c, *v| v.* = c.bytes[0..c.len];
        return self.views[0..n];
    }
};

/// The GNU build ID of the main image in hex, as the report's `build-id:` line has it; empty before `init`.
pub fn buildId() []const u8 {
    const key = "build-id: ";
    const h = header[0..header_len];
    const at = std.mem.indexOf(u8, h, key) orelse return "";
    const rest = h[at + key.len ..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
}

fn claim(thread: i32) bool {
    return enabled.load(.acquire) and writer.cmpxchgStrong(0, thread, .acq_rel, .acquire) == null;
}

/// A fatal report is being written or was written: the process is ending.
pub fn writing() bool {
    return writer.load(.acquire) != 0;
}

/// Report text in a caller's buffer; bytes past its end are dropped. Async-signal-safe.
pub const Report = struct {
    buf: []u8,
    len: usize = 0,

    pub fn text(r: *const Report) []const u8 {
        return r.buf[0..r.len];
    }

    pub fn append(r: *Report, bytes: []const u8) void {
        const n = @min(bytes.len, r.buf.len - r.len);
        @memcpy(r.buf[r.len..][0..n], bytes[0..n]);
        r.len += n;
    }

    /// At most `max` bytes of `bytes` on one line, escaped as the report's text fields are.
    pub fn escaped(r: *Report, bytes: []const u8, max: usize) void {
        r.len += singleLine(r.buf[r.len..][0..@min(max, r.buf.len - r.len)], bytes).len;
    }

    pub fn decimal(r: *Report, value: u64) void {
        var buf: [20]u8 = undefined;
        var i: usize = buf.len;
        var v = value;
        while (true) {
            i -= 1;
            buf[i] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        r.append(buf[i..]);
    }

    pub fn hex(r: *Report, value: usize) void {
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
    var report: Report = .{ .buf = &output };
    report.append(header[0..header_len]);
    report.append("kind: ");
    report.append(kind);
    report.append("\nmessage: ");
    report.escaped(message, 1024);
    if (fault) |addr| {
        report.append("\nfault-address: ");
        report.hex(addr);
    }
    appendTrace(&report, stack, .modules_first);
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

/// The report header's lines after its title (build ID, load base, OS, CPU, ABI, app version); nothing before `init`.
pub fn appendHeader(report: *Report) void {
    const h = header[0..header_len];
    const title = std.mem.indexOfScalar(u8, h, '\n') orelse return;
    report.append(h[title + 1 ..]);
}

pub const TraceOrder = enum { modules_first, stack_first };

/// The `modules` and `stack` sections for `stack` (at most `trace_count` addresses), each starting on a new line.
/// Async-signal-safe.
pub fn appendTrace(report: *Report, stack: []const usize, order: TraceOrder) void {
    std.debug.assert(stack.len <= trace_count);
    var indices: [trace_count]?usize = @splat(null);
    // The tables are filled by `init`, before it sets `enabled`.
    const pinned = elf_signals and enabled.load(.acquire);
    // Pin the snapshot until the frame tags and module rows are written (a crash and a freeze report can overlap).
    const state = if (pinned) module_state.fetchAdd(module_reader, .acq_rel) else 0;
    defer if (pinned) {
        _ = module_state.fetchSub(module_reader, .release);
    };
    const table: ?*const ModuleTable = if (pinned) &module_tables[state & module_index_mask] else null;
    var used: std.StaticBitSet(module_capacity) = .empty;
    if (table) |t| {
        if (t.images[0].end != 0) used.set(0);
        for (stack, indices[0..stack.len]) |addr, *index| {
            for (t.images[0..t.count], 0..) |*image, i| {
                if (addr < image.start or addr >= image.end) continue;
                index.* = i;
                used.set(i);
                break;
            }
        }
    }
    if (order == .modules_first) appendModules(report, table, &used);
    section(report, "stack:\n");
    for (stack, indices[0..stack.len]) |addr, index| {
        report.hex(addr);
        report.append(" ");
        if (index) |i| report.hex(i) else report.append("?");
        report.append("\n");
    }
    if (order == .stack_first) appendModules(report, table, &used);
}

/// A section title on a line of its own.
fn section(report: *Report, title: []const u8) void {
    if (report.len == 0 or report.buf[report.len - 1] != '\n') report.append("\n");
    report.append(title);
}

fn appendModules(report: *Report, table: ?*const ModuleTable, used: *const std.StaticBitSet(module_capacity)) void {
    section(report, "modules:\n");
    const t = table orelse return;
    var selected = used.iterator(.{});
    while (selected.next()) |i| {
        const image = &t.images[i];
        var id_hex: [Image.id_bytes * 2]u8 = undefined;
        report.hex(i);
        report.append(" ");
        report.hex(image.start);
        report.append(" ");
        report.hex(image.end);
        report.append(" ");
        report.hex(image.base);
        report.append(" ");
        report.append(image.buildId(&id_hex));
        report.append(" ");
        report.append(t.names[image.name_offset..][0..image.name_len]);
        report.append("\n");
    }
    if (t.truncated) report.append("(module table truncated)\n");
}

/// Each address of `stack` as `module+0xOFFSET BUILD` (the module's file name, the address less its load bias, and the
/// first 8 hex digits of its GNU build ID, empty when it has none), or `?+0xADDRESS ` outside every module, with
/// `separator` between frames. ELF hosts only; elsewhere every frame is outside.
pub fn appendFrames(report: *Report, stack: []const usize, separator: u8) void {
    const pinned = elf_signals and enabled.load(.acquire);
    const state = if (pinned) module_state.fetchAdd(module_reader, .acq_rel) else 0;
    defer if (pinned) {
        _ = module_state.fetchSub(module_reader, .release);
    };
    const table: ?*const ModuleTable = if (pinned) &module_tables[state & module_index_mask] else null;
    for (stack, 0..) |addr, n| {
        if (n != 0) report.append(&.{separator});
        const image: ?*const Image = if (table) |t| for (t.images[0..t.count]) |*image| {
            if (addr >= image.start and addr < image.end) break image;
        } else null else null;
        const found = image orelse {
            report.append("?+");
            report.hex(addr);
            report.append(" ");
            continue;
        };
        const name = table.?.names[found.name_offset..][0..found.name_len];
        report.append(name[if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| slash + 1 else 0..]);
        report.append("+");
        report.hex(addr -% found.base);
        report.append(" ");
        var id_hex: [Image.id_bytes * 2]u8 = undefined;
        if (found.id_len != 0) report.append(found.buildId(&id_hex)[0..@min(8, @as(usize, found.id_len) * 2)]);
    }
}

const Image = struct {
    const id_bytes = 20;

    base: usize = 0,
    start: usize = std.math.maxInt(usize),
    end: usize = 0,
    name_offset: u32 = 0,
    name_len: u8 = 0,
    id_len: u8 = 0,
    id: [id_bytes]u8 = @splat(0),

    fn buildId(image: *const Image, buf: *[id_bytes * 2]u8) []const u8 {
        if (image.id_len == 0) return build_id_missing;
        buf.* = std.fmt.bytesToHex(image.id, .lower);
        return buf[0 .. @as(usize, image.id_len) * 2];
    }
};

const ModuleTable = struct {
    images: [module_capacity]Image,
    names: [module_capacity * image_name_bytes]u8,
    count: usize,
    names_len: usize,
    truncated: bool,
};

const ModuleScan = struct {
    table: *ModuleTable,
    exe_name: []const u8,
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
    const scan: *const ModuleScan = @ptrCast(@alignCast(data.?));
    const table = scan.table;
    if (!is_main and table.count == table.images.len) {
        table.truncated = true;
        return 0;
    }

    const loaded_name = if (info.name) |name| std.mem.span(name) else "";
    const offset = if (is_main) 0 else table.names_len;
    const name = singleLine(table.names[offset..][0..image_name_bytes], if (loaded_name.len != 0) loaded_name else scan.exe_name);
    image.name_offset = @intCast(offset);
    image.name_len = @intCast(name.len);
    findBuildId(&image, headers);
    if (is_main) {
        table.images[0] = image;
    } else {
        table.images[table.count] = image;
        table.count += 1;
        table.names_len += name.len;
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
            if (tag == std.elf.NT_GNU_BUILD_ID and std.mem.eql(u8, notes[0..name_len], "GNU\x00") and desc_len > 0 and desc_len <= image.id.len) {
                @memcpy(image.id[0..desc_len], notes[desc_start..][0..desc_len]);
                image.id_len = @intCast(desc_len);
                return;
            }
            const next = std.mem.alignForward(usize, desc_start + desc_len, 4);
            if (next > notes.len) break;
            notes = notes[next..];
        }
    }
}

const Signals = struct {
    const signals: []const std.c.SIG = &.{ .SEGV, .BUS, .ILL, .FPE, .ABRT, .TRAP };
    var previous: [signals.len]std.c.Sigaction = undefined;
    var installed: usize = 0;
    var handoff_thread: std.atomic.Value(linux.pid_t) = .init(0);
    var old_stack: linux.stack_t = undefined;
    var alternate: [64 * 1024]u8 align(16) = undefined;
    var stack_installed = false;
    var stack: StackBounds = .{};
    /// How many 1 ms polls a handler waits for another thread's handoff or write before it chains anyway. A test lowers it
    /// so a handler that never gets its owner's release costs a few polls, not seconds that a loaded machine stretches.
    var owner_wait_polls: u32 = 2000;

    fn install() !void {
        handoff_thread.store(0, .release);
        stack = .current();
        if (linux.sigaltstack(null, &old_stack) != 0) return error.CrashSignalStack;
        // Preserve a larger stack installed by Zig for the handler we chain to.
        if (old_stack.flags & linux.SS.DISABLE != 0 or old_stack.size < alternate.len) {
            if (linux.sigaltstack(&.{ .sp = &alternate, .size = alternate.len, .flags = 0 }, null) != 0)
                return error.CrashSignalStack;
            stack_installed = true;
        }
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
        stack = .{};
    }

    fn handle(sig: std.c.SIG, info: *const std.c.siginfo_t, ctx: ?*anyopaque) callconv(.c) void {
        const thread = linux.gettid();
        const owns_handoff = handoff_thread.cmpxchgStrong(0, thread, .acq_rel, .acquire) == null;
        const synchronous = info.code > 0 and sig != .ABRT;
        const refaults = synchronous and !(sig == .TRAP and builtin.cpu.arch == .x86_64);
        const writes_report = owns_handoff and claim(thread);
        if (!owns_handoff) {
            // An interrupted writer cannot finish while waiting in this handler.
            _ = writer.cmpxchgStrong(thread, -1, .acq_rel, .acquire);
            waitForOwner(&handoff_thread, thread);
        } else if (writes_report) {
            var addresses: [trace_count]usize = undefined;
            const count = signalTrace(ctx, stack, &addresses);
            const fault = if (refaults) @intFromPtr(info.fields.sigfault.addr) else null;
            record("signal", switch (sig) {
                .SEGV => "SIGSEGV",
                .BUS => "SIGBUS",
                .ILL => "SIGILL",
                .FPE => "SIGFPE",
                .ABRT => "SIGABRT",
                .TRAP => "SIGTRAP",
                else => "unknown",
            }, fault, addresses[0..count]);
        } else {
            waitForOwner(&writer, thread);
        }
        if (writes_report) writer.store(-1, .release);

        for (signals, &previous) |caught, *old| {
            if (sig != caught) continue;
            if (std.c.sigaction(sig, old, null) != 0) exitForSignal(sig);
            break;
        }
        // Return to repeating faults with the original PC. On x86-64, int3 advances the PC.
        if (!refaults and std.c.raise(sig) != 0) exitForSignal(sig);
        if (owns_handoff) handoff_thread.store(0, .release);
    }

    fn waitForOwner(owner: *const std.atomic.Value(i32), thread: i32) void {
        const pause: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
        for (0..owner_wait_polls) |_| {
            const tid = owner.load(.acquire);
            if (tid <= 0 or tid == thread) break;
            _ = std.c.nanosleep(&pause, null);
        }
    }

    fn exitForSignal(sig: std.c.SIG) noreturn {
        std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
    }
};

/// A thread's stack, which bounds `signalTrace`'s frame-pointer walk.
pub const StackBounds = struct {
    low: usize = 0,
    high: usize = 0,
    /// 0: unknown, no walk.
    thread: i32 = 0,

    extern "c" fn pthread_getattr_np(std.c.pthread_t, *std.c.pthread_attr_t) c_int;
    extern "c" fn pthread_attr_getstack(*const std.c.pthread_attr_t, *?*anyopaque, *usize) c_int;

    /// The calling thread's stack; unknown off Linux and Android or when pthread cannot tell.
    pub fn current() StackBounds {
        if (!elf_signals) return .{};
        var attr: std.c.pthread_attr_t = undefined;
        if (pthread_getattr_np(std.c.pthread_self(), &attr) != 0) return .{};
        defer _ = std.c.pthread_attr_destroy(&attr);
        var addr: ?*anyopaque = null;
        var len: usize = 0;
        if (pthread_attr_getstack(&attr, &addr, &len) != 0) return .{};
        return .{ .low = @intFromPtr(addr), .high = @intFromPtr(addr) + len, .thread = linux.gettid() };
    }
};

/// The interrupted thread's PC (and LR on arm64), then its frame-pointer chain while it stays inside `bounds` and the
/// handler runs on `bounds.thread`. `ctx` is a signal handler's ucontext. Async-signal-safe.
pub fn signalTrace(ctx: ?*anyopaque, bounds: StackBounds, out: []usize) usize {
    if (!elf_signals or out.len == 0) return 0;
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
    if (lr != 0 and count < out.len) {
        out[count] = lr;
        count += 1;
    }
    if (bounds.thread == 0 or linux.gettid() != bounds.thread or sp < bounds.low or sp >= bounds.high) return count;
    var skip_lr_duplicate = lr != 0;
    while (count < out.len and fp >= sp and fp <= bounds.high - 2 * @sizeOf(usize) and fp % @alignOf(usize) == 0) {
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

test "fatal signal chains when another thread holds the handoff or writer" {
    if (!elf_signals or builtin.abi.isAndroid()) return error.SkipZigTest;
    const Fake = struct {
        var calls: std.atomic.Value(u32) = .init(0);

        fn handle(_: std.c.SIG) callconv(.c) void {
            _ = calls.fetchAdd(1, .monotonic);
        }
    };
    var action: std.c.Sigaction = .{ .handler = .{ .handler = Fake.handle }, .mask = undefined, .flags = 0 };
    _ = std.c.sigemptyset(&action.mask);
    const caught: []const std.c.SIG = &.{ .ABRT, .FPE };
    var old: [caught.len]std.c.Sigaction = undefined;
    var installed: usize = 0;
    defer for (caught[0..installed], old[0..installed]) |sig, *prior| {
        _ = std.c.sigaction(sig, prior, null);
    };
    for (caught, &old) |sig, *prior| {
        try std.testing.expectEqual(0, std.c.sigaction(sig, &action, prior));
        installed += 1;
    }
    try Signals.install();
    defer Signals.restore();
    defer {
        Signals.handoff_thread.store(0, .release);
        writer.store(0, .release);
    }
    // The owners here never release, so each handler gives up after the poll bound. A short bound keeps the test's duration
    // independent of how long a loaded machine takes to wake a 1 ms sleep; the alarm only guards against a hang.
    const saved_polls = Signals.owner_wait_polls;
    Signals.owner_wait_polls = 20;
    defer Signals.owner_wait_polls = saved_polls;
    _ = std.c.alarm(60);
    defer _ = std.c.alarm(0);

    const other_thread = linux.gettid() + 1;
    Signals.handoff_thread.store(other_thread, .release);
    try std.testing.expectEqual(0, std.c.raise(.ABRT));
    try std.testing.expectEqual(1, Fake.calls.load(.monotonic));
    try std.testing.expectEqual(other_thread, Signals.handoff_thread.load(.acquire));

    Signals.handoff_thread.store(0, .release);
    writer.store(other_thread, .release);
    try std.testing.expectEqual(0, std.c.raise(.FPE));
    try std.testing.expectEqual(2, Fake.calls.load(.monotonic));
    try std.testing.expectEqual(0, Signals.handoff_thread.load(.acquire));
    try std.testing.expectEqual(other_thread, writer.load(.acquire));
}
