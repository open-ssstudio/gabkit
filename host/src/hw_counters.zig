//! Hardware performance counters for the frame profiler: cycles, instructions, branches, L1d, last-level cache and
//! dTLB, counted in user space for the frame thread. Linux and Android only (perf_event_open); every other OS reports
//! "unavailable". Frames and scopes read the counters with `rdpmc` through the event's mmap page when the CPU allows it
//! (no syscall), else frames read the event groups with one `read` per group.
//!
//! A hybrid CPU has one PMU per core type and a thread counts only on the PMU of the core it runs on, so one event set is
//! opened per PMU and the deltas are summed. A group that the PMU cannot keep scheduled (E-cores have fewer counters) is
//! multiplexed by the kernel; its deltas are scaled by the time the pinned group ran over the time that group ran.
const std = @import("std");
const builtin = @import("builtin");
const topology = @import("cache_topology.zig");

const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const log = std.log.scoped(.gk_hw);

pub const Event = enum(u8) { cycles, instructions, branches, branch_misses, llc_ref, llc_miss, dtlb_miss, l1d_loads, l1d_miss };
pub const event_count = std.enums.values(Event).len;
pub const Counts = [event_count]u64;
pub const no_counts: Counts = @splat(0);

pub fn bit(e: Event) u16 {
    return @as(u16, 1) << @as(u4, @intCast(@intFromEnum(e)));
}

const group_count = 3;
const max_pmus = 4;
const max_depth = 64;
const refresh_frames = 30;
const unity: u32 = 1 << 16;
const max_scale: u32 = 64 * unity;
const min_window_ns = 2_000_000;

const Spec = struct { kind: u32, config: u64, group: u8 };
const hw_type = 0;
const cache_type = 3;
fn cacheConfig(id: u64, result: u64) u64 {
    return id | (result << 16);
}
// Group 0 is pinned (it holds the fixed counters, so it always fits and is the time reference); groups 1 and 2 may
// be multiplexed on a PMU with few counters.
const specs = [event_count]Spec{
    .{ .kind = hw_type, .config = 0, .group = 0 }, // cycles
    .{ .kind = hw_type, .config = 1, .group = 0 }, // instructions
    .{ .kind = hw_type, .config = 4, .group = 0 }, // branches
    .{ .kind = hw_type, .config = 5, .group = 0 }, // branch misses
    .{ .kind = hw_type, .config = 2, .group = 1 }, // cache references (last level)
    .{ .kind = hw_type, .config = 3, .group = 1 }, // cache misses (last level)
    .{ .kind = cache_type, .config = cacheConfig(3, 1), .group = 1 }, // dTLB read misses
    .{ .kind = cache_type, .config = cacheConfig(0, 0), .group = 2 }, // L1d read accesses
    .{ .kind = cache_type, .config = cacheConfig(0, 1), .group = 2 }, // L1d read misses
};

/// A CPU list such as "0-11" or "0,2-3": how many CPUs and the first one.
pub const CpuList = struct { first: u32 = 0, count: u32 = 0 };

pub fn parseCpuList(text: []const u8) ?CpuList {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return null;
    var list: CpuList = .{};
    var parts = std.mem.splitScalar(u8, t, ',');
    var first = true;
    while (parts.next()) |part| {
        const dash = std.mem.indexOfScalar(u8, part, '-');
        const lo = std.fmt.parseUnsigned(u32, if (dash) |d| part[0..d] else part, 10) catch return null;
        const hi = if (dash) |d| std.fmt.parseUnsigned(u32, part[d + 1 ..], 10) catch return null else lo;
        if (hi < lo) return null;
        if (first) list.first = lo;
        first = false;
        list.count += hi - lo + 1;
    }
    return list;
}

pub const PmuDesc = struct {
    name: [24]u8 = @splat(0),
    name_len: u8 = 0,
    type_id: u32 = 0,
    cpus: CpuList = .{},

    pub fn nameSlice(d: *const PmuDesc) []const u8 {
        return d.name[0..d.name_len];
    }
};

/// One `/sys/bus/event_source/devices/<name>` entry from its `type` and `cpus` file contents.
pub fn describePmu(name: []const u8, type_text: []const u8, cpus_text: ?[]const u8) ?PmuDesc {
    if (name.len > 24) return null;
    var d: PmuDesc = .{ .type_id = topology.parseNumber(u32, type_text) orelse return null, .name_len = @intCast(name.len) };
    @memcpy(d.name[0..name.len], name);
    if (cpus_text) |t| d.cpus = parseCpuList(t) orelse .{};
    return d;
}

// PMUs that count core events. A hybrid x86 CPU has cpu_core and cpu_atom (and cpu_lowpower); other x86 CPUs have cpu;
// Arm has armv8_pmuv3 or one numbered PMU per cluster.
const pmu_names = [_][]const u8{ "cpu", "cpu_core", "cpu_atom", "cpu_lowpower", "armv8_pmuv3", "armv8_pmuv3_0", "armv8_pmuv3_1", "armv8_pmuv3_2", "armv8_pmuv3_3" };

/// Q16.16 factor that scales a multiplexed group's counts to the time the pinned reference group ran. 0 means the
/// group never ran while the reference did, so its counts are unknown.
pub fn scaleFactor(reference_ns: u64, running_ns: u64) u32 {
    if (running_ns == 0) return 0;
    if (running_ns >= reference_ns) return unity;
    const q = (@as(u128, reference_ns) << 16) / running_ns;
    return @intCast(@min(q, max_scale));
}

pub inline fn applyScale(count: u64, factor: u32) u64 {
    if (factor == unity) return count;
    return @intCast(@min((@as(u128, count) * factor) >> 16, std.math.maxInt(u64)));
}

pub fn isScaled(factor: u32) bool {
    // Below 1% extra is scheduling noise rather than multiplexing.
    return factor == 0 or factor > unity + unity / 100;
}

pub const State = enum { closed, unavailable, open };

const Page = if (is_linux) linux.perf_event_mmap_page else extern struct { x: u32 };

const Pmu = struct {
    desc: PmuDesc = .{},
    ext: u64 = 0,
    fd: [event_count]i32 = @splat(-1),
    leader: [group_count]i32 = @splat(-1),
    page: [event_count]?*volatile Page = @splat(null),
    scale: [event_count]u32 = @splat(unity),
    run: [group_count]u64 = @splat(0),
    prev_run: [group_count]u64 = @splat(0),
    opened: u16 = 0,
};

pub const Sample = struct { v: [max_pmus][event_count]u64 = undefined };

var state: State = .closed;
var pmus: [max_pmus]Pmu = undefined;
var n_pmu: usize = 0;
var rdpmc_ok = false;
var partial_mask: u16 = 0;
var avail_mask: u16 = 0;
var reason_buf: [320]u8 = undefined;
var reason_len: usize = 0;
var multiplex_logged = false;

var frame_base: Sample = .{};
var frame_gen: u16 = 0;
var since_refresh: u32 = 0;
var stack_depth: usize = 0;
var stack: [max_depth]Sample = undefined;

pub fn status() State {
    return state;
}

/// Why the counters are unavailable, or "" when they work.
pub fn reason() []const u8 {
    return reason_buf[0..reason_len];
}

pub const Info = struct {
    state: State,
    rdpmc: bool,
    multiplexed: bool,
    pmu_count: usize,
    avail: u16,
    partial: u16,
};

pub fn info() Info {
    var mux = false;
    for (pmus[0..n_pmu]) |p| for (p.scale) |f| {
        if (isScaled(f)) mux = true;
    };
    return .{ .state = state, .rdpmc = rdpmc_ok, .multiplexed = mux, .pmu_count = n_pmu, .avail = avail_mask, .partial = partial_mask };
}

pub fn pmuDesc(i: usize) ?*const PmuDesc {
    return if (i < n_pmu) &pmus[i].desc else null;
}

fn fail(comptime fmt: []const u8, args: anytype) void {
    state = .unavailable;
    const text = std.fmt.bufPrint(&reason_buf, fmt, args) catch reason_buf[0..0];
    reason_len = text.len;
    log.warn("hardware counters unavailable: {s}", .{text});
}

/// Opens the calling thread's counters once; the thread that calls it is the one that is counted. Never fails the app.
pub fn open() void {
    if (state != .closed) return;
    if (comptime !is_linux) return fail("not implemented on this OS (Linux and Android only)", .{});
    openLinux();
}

pub fn close() void {
    if (comptime !is_linux) {
        state = .closed;
        return;
    }
    for (pmus[0..n_pmu]) |*p| {
        for (p.page) |maybe| if (maybe) |pg| {
            _ = linux.munmap(@ptrCast(@volatileCast(pg)), 4096);
        };
        for (p.fd) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
    }
    state = .closed;
    n_pmu = 0;
    rdpmc_ok = false;
    avail_mask = 0;
    partial_mask = 0;
    reason_len = 0;
    multiplex_logged = false;
    stack_depth = 0;
    since_refresh = 0;
}

/// Turns the counters off for the rest of the run (benchmarks and tests that compare with and without).
pub fn disable() void {
    close();
    state = .unavailable;
    reason_len = 0;
}

fn openLinux() void {
    var descs: [max_pmus]PmuDesc = undefined;
    var found: usize = 0;
    var path: [96]u8 = undefined;
    var type_buf: [32]u8 = undefined;
    var cpus_buf: [64]u8 = undefined;
    for (pmu_names) |name| {
        if (found == max_pmus) break;
        const type_text = topology.readFile(std.fmt.bufPrint(&path, "/sys/bus/event_source/devices/{s}/type", .{name}) catch continue, &type_buf) orelse continue;
        const cpus_text = topology.readFile(std.fmt.bufPrint(&path, "/sys/bus/event_source/devices/{s}/cpus", .{name}) catch continue, &cpus_buf);
        descs[found] = describePmu(name, type_text, cpus_text) orelse continue;
        found += 1;
    }
    // No sysfs listing (some Android builds): one plain core PMU.
    if (found == 0) {
        descs[0] = describePmu("cpu", "0", null).?;
        found = 1;
    }
    const extended = found > 1;

    var first_err: linux.E = .SUCCESS;
    n_pmu = 0;
    for (descs[0..found]) |d| {
        var p: Pmu = .{ .desc = d, .ext = if (extended) d.type_id else 0 };
        for (specs, 0..) |spec, e| {
            const group = spec.group;
            var attr: linux.perf_event_attr = .{
                .type = @enumFromInt(spec.kind),
                .config = spec.config | (p.ext << 32),
                .read_format = 0b1011, // group, time enabled, time running
            };
            attr.flags = .{
                .disabled = p.leader[group] < 0,
                .pinned = group == 0 and p.leader[group] < 0,
                .exclude_kernel = true,
                .exclude_hv = true,
            };
            const rc = linux.perf_event_open(&attr, 0, -1, p.leader[group], 0);
            if (linux.errno(rc) != .SUCCESS) {
                if (first_err == .SUCCESS) first_err = linux.errno(rc);
                continue;
            }
            const fd: i32 = @intCast(rc);
            p.fd[e] = fd;
            p.opened |= @as(u16, 1) << @intCast(e);
            if (p.leader[group] < 0) p.leader[group] = fd;
        }
        if (p.opened == 0) continue;
        pmus[n_pmu] = p;
        n_pmu += 1;
    }
    if (n_pmu == 0) return failOpen(first_err);

    avail_mask = 0;
    var all: u16 = std.math.maxInt(u16);
    for (pmus[0..n_pmu]) |p| {
        avail_mask |= p.opened;
        all &= p.opened;
    }
    partial_mask = avail_mask & ~all;

    var user_rdpmc = builtin.cpu.arch == .x86_64;
    for (pmus[0..n_pmu]) |*p| for (p.fd, 0..) |fd, e| {
        if (fd < 0) continue;
        const addr = linux.mmap(null, 4096, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (linux.errno(addr) != .SUCCESS) {
            user_rdpmc = false;
            continue;
        }
        const pg: *volatile Page = @ptrFromInt(addr);
        p.page[e] = pg;
        if (!pg.capabilities.user_rdpmc) user_rdpmc = false;
    };
    rdpmc_ok = user_rdpmc;

    for (pmus[0..n_pmu]) |p| for (p.leader) |leader| if (leader >= 0) {
        _ = linux.ioctl(leader, 0x2403, 1); // PERF_EVENT_IOC_RESET, whole group
        _ = linux.ioctl(leader, 0x2400, 1); // PERF_EVENT_IOC_ENABLE, whole group
    };
    state = .open;
    reason_len = 0;
    frame_gen = 0;
    if (!rdpmc_ok) {
        // Prime the times so the first frame scales from a real window.
        var scratch: Sample = .{};
        sampleRead(&scratch);
    }
    log.info("hardware counters: {d} PMU{s}, {s}", .{ n_pmu, if (n_pmu == 1) "" else "s (hybrid CPU)", if (rdpmc_ok) "rdpmc" else "read() per frame, no per-scope counters" });
}

fn failOpen(err: linux.E) void {
    var paranoid_buf: [16]u8 = undefined;
    const paranoid = if (topology.readFile("/proc/sys/kernel/perf_event_paranoid", &paranoid_buf)) |t| std.mem.trim(u8, t, " \n") else "?";
    switch (err) {
        .ACCES, .PERM => fail("perf_event_open denied (kernel.perf_event_paranoid is {s}); {s}", .{
            paranoid,
            if (builtin.abi.isAndroid())
                "on a development phone set `setprop security.perf_harden 0` as root or lower perf_event_paranoid"
            else
                "allow user-space counting with `sudo sysctl kernel.perf_event_paranoid=2`",
        }),
        .NOENT, .NODEV, .OPNOTSUPP, .NOSYS, .INVAL => fail("no hardware PMU for this thread ({s}); a virtual machine needs vPMU enabled", .{@tagName(err)}),
        else => fail("perf_event_open failed ({s})", .{@tagName(err)}),
    }
}

/// Reads counter `pg`: the kernel's offset plus the live counter when the event is scheduled on this core.
inline fn readPage(pg: *volatile Page) u64 {
    while (true) {
        const seq = @atomicLoad(u32, &pg.lock, .acquire);
        const index = pg.index;
        var count: i64 = pg.offset;
        if (index != 0) {
            const width: u6 = @intCast(64 - @as(u7, @intCast(pg.pcm_width)));
            var pmc: i64 = @bitCast(rdpmc(index - 1));
            pmc = (pmc << width) >> width;
            count +%= pmc;
        }
        asm volatile ("" ::: .{ .memory = true });
        if (@atomicLoad(u32, &pg.lock, .acquire) == seq) return @bitCast(count);
    }
}

inline fn rdpmc(counter: u32) u64 {
    if (comptime builtin.cpu.arch != .x86_64) unreachable;
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdpmc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
        : [counter] "{ecx}" (counter),
    );
    return (@as(u64, hi) << 32) | lo;
}

fn sampleRdpmc(s: *Sample) void {
    for (pmus[0..n_pmu], 0..) |*p, i| {
        inline for (0..event_count) |e| {
            s.v[i][e] = if (p.page[e]) |pg| readPage(pg) else 0;
        }
    }
}

/// One `read` per group: fills the counts and refreshes the multiplex scales from the same reading.
fn sampleRead(s: *Sample) void {
    for (pmus[0..n_pmu], 0..) |*p, i| {
        s.v[i] = @splat(0);
        for (0..group_count) |g| {
            const leader = p.leader[g];
            if (leader < 0) continue;
            var buf: [3 + event_count]u64 = undefined;
            const got = linux.read(leader, @ptrCast(&buf), @sizeOf(@TypeOf(buf)));
            if (linux.errno(got) != .SUCCESS or got < 3 * 8) continue;
            const nr: usize = @intCast(@min(buf[0], event_count));
            p.run[g] = buf[2];
            var member: usize = 0;
            for (specs, 0..) |spec, e| {
                if (spec.group != g or p.fd[e] < 0) continue;
                if (member < nr) s.v[i][e] = buf[3 + member];
                member += 1;
            }
        }
        updateScales(p);
    }
}

/// Folds the groups' running times since the last update into the per-event scales.
fn updateScales(p: *Pmu) void {
    if (p.leader[0] < 0) return;
    const reference = p.run[0] -% p.prev_run[0];
    // A short window cannot tell multiplexing from scheduling jitter: keep accumulating it.
    if (reference < min_window_ns) return;
    for (1..group_count) |g| {
        if (p.leader[g] < 0) continue;
        const factor = scaleFactor(reference, p.run[g] -% p.prev_run[g]);
        for (specs, 0..) |spec, e| if (spec.group == g) {
            p.scale[e] = factor;
        };
    }
    p.prev_run = p.run;
    var any = false;
    for (p.scale) |f| any = any or isScaled(f);
    if (any and !multiplex_logged) {
        multiplex_logged = true;
        log.info("hardware counters: {s} cannot keep every group scheduled; multiplexed counts are scaled by running time", .{p.desc.nameSlice()});
    }
}

fn sampleFrame(s: *Sample) void {
    if (rdpmc_ok) sampleRdpmc(s) else sampleRead(s);
}

/// Per-event deltas from `a` to `b`, summed over the PMUs and scaled for multiplexing.
pub fn delta(a: *const Sample, b: *const Sample) Counts {
    var out: Counts = no_counts;
    for (pmus[0..n_pmu], 0..) |*p, i| {
        inline for (0..event_count) |e| {
            const d = b.v[i][e] -% a.v[i][e];
            if (d != 0) out[e] +|= applyScale(d, p.scale[e]);
        }
    }
    return out;
}

/// Start of a frame on the frame thread: resets the scope stack and takes the baseline.
pub fn frameBegin() void {
    if (state != .open) return;
    stack_depth = 0;
    frame_gen +%= 1;
    sampleFrame(&frame_base);
}

/// End of the frame: the counts since `frameBegin`, or null when nothing was counted.
pub fn frameEnd() ?Counts {
    if (state != .open) return null;
    var now: Sample = undefined;
    sampleFrame(&now);
    const counts = delta(&frame_base, &now);
    if (rdpmc_ok) {
        since_refresh += 1;
        if (since_refresh >= refresh_frames) {
            since_refresh = 0;
            var scratch: Sample = undefined;
            sampleRead(&scratch);
        }
    }
    for (counts) |c| if (c != 0) return counts;
    return null;
}

pub const Slot = struct { index: u8 = 0, gen: u16 = 0 };

/// Per-scope counting needs rdpmc: a `read` syscall per scope would cost more than the scope.
pub inline fn scopeBegin() Slot {
    if (state != .open or !rdpmc_ok or stack_depth == max_depth) return .{};
    sampleRdpmc(&stack[stack_depth]);
    stack_depth += 1;
    return .{ .index = @intCast(stack_depth), .gen = frame_gen };
}

pub inline fn scopeEnd(slot: Slot) ?Counts {
    if (slot.index == 0 or slot.gen != frame_gen or slot.index > stack_depth) return null;
    var now: Sample = undefined;
    sampleRdpmc(&now);
    stack_depth = slot.index - 1;
    return delta(&stack[stack_depth], &now);
}

// Derived values, shared by the profiler's metrics, overlay and queries.

pub fn ratio(num: u64, den: u64) f64 {
    return if (den == 0) 0 else @as(f64, @floatFromInt(num)) / @as(f64, @floatFromInt(den));
}

pub fn ipc(c: *const Counts) f64 {
    return ratio(c[@intFromEnum(Event.instructions)], c[@intFromEnum(Event.cycles)]);
}

pub fn percent(c: *const Counts, miss: Event, total: Event) f64 {
    return 100 * ratio(c[@intFromEnum(miss)], c[@intFromEnum(total)]);
}

test "multiplex scaling math" {
    try std.testing.expectEqual(unity, scaleFactor(1000, 1000));
    try std.testing.expectEqual(unity, scaleFactor(1000, 1200));
    try std.testing.expectEqual(2 * unity, scaleFactor(1000, 500));
    try std.testing.expectEqual(@as(u32, 0), scaleFactor(1000, 0));
    try std.testing.expectEqual(max_scale, scaleFactor(1_000_000, 1));
    try std.testing.expectEqual(@as(u64, 80), applyScale(40, scaleFactor(1000, 500)));
    try std.testing.expectEqual(@as(u64, 100), applyScale(100, unity));
    try std.testing.expectEqual(@as(u64, 0), applyScale(100, 0));
    try std.testing.expectEqual(@as(u64, 133), applyScale(100, scaleFactor(1000, 750)));
    try std.testing.expect(!isScaled(unity));
    try std.testing.expect(!isScaled(unity + 100));
    try std.testing.expect(isScaled(2 * unity));
    try std.testing.expect(isScaled(0));
}

test "cpu lists and the hybrid PMU description parse" {
    try std.testing.expectEqual(CpuList{ .first = 0, .count = 12 }, parseCpuList("0-11\n").?);
    try std.testing.expectEqual(CpuList{ .first = 12, .count = 8 }, parseCpuList("12-19").?);
    try std.testing.expectEqual(CpuList{ .first = 0, .count = 7 }, parseCpuList("0,2-4,8-10").?);
    try std.testing.expectEqual(@as(?CpuList, null), parseCpuList("5-2"));
    try std.testing.expectEqual(@as(?CpuList, null), parseCpuList(""));
    const p = describePmu("cpu_core", "4\n", "0-11\n").?;
    const e = describePmu("cpu_atom", "10\n", "12-19\n").?;
    try std.testing.expectEqualStrings("cpu_core", p.nameSlice());
    try std.testing.expectEqual(@as(u32, 4), p.type_id);
    try std.testing.expectEqual(@as(u32, 12), p.cpus.count);
    try std.testing.expectEqual(@as(u32, 10), e.type_id);
    try std.testing.expectEqual(@as(u32, 12), e.cpus.first);
    try std.testing.expectEqual(@as(?PmuDesc, null), describePmu("cpu", "x", null));
    try std.testing.expectEqual(@as(u32, 0), describePmu("cpu", "0", null).?.cpus.count);
}

test "events map onto three groups with a pinned fixed-counter group first" {
    try std.testing.expectEqual(@as(usize, 9), event_count);
    for (specs[0..4]) |s| try std.testing.expectEqual(@as(u8, 0), s.group);
    try std.testing.expectEqual(@as(u32, 3), specs[@intFromEnum(Event.l1d_miss)].kind);
    try std.testing.expectEqual(@as(u64, 1 << 16), specs[@intFromEnum(Event.l1d_miss)].config);
    try std.testing.expectEqual(@as(u64, 3 | (1 << 16)), specs[@intFromEnum(Event.dtlb_miss)].config);
}

test "derived ratios" {
    var c = no_counts;
    c[@intFromEnum(Event.cycles)] = 200;
    c[@intFromEnum(Event.instructions)] = 300;
    c[@intFromEnum(Event.l1d_loads)] = 1000;
    c[@intFromEnum(Event.l1d_miss)] = 50;
    try std.testing.expectEqual(@as(f64, 1.5), ipc(&c));
    try std.testing.expectEqual(@as(f64, 5), percent(&c, .l1d_miss, .l1d_loads));
    try std.testing.expectEqual(@as(f64, 0), percent(&c, .llc_miss, .llc_ref));
}

test "the counters open on this machine or say why not, and a busy loop counts cycles" {
    if (!is_linux) return error.SkipZigTest;
    open();
    defer close();
    if (status() != .open) {
        try std.testing.expect(reason().len != 0);
        return error.SkipZigTest;
    }
    frameBegin();
    var x: u64 = 1;
    for (0..2_000_000) |i| x = x *% 6364136223846793005 +% i;
    std.mem.doNotOptimizeAway(x);
    const c = frameEnd() orelse return error.TestUnexpectedResult;
    try std.testing.expect(c[@intFromEnum(Event.cycles)] > 1_000_000);
    try std.testing.expect(c[@intFromEnum(Event.instructions)] > 1_000_000);
}
