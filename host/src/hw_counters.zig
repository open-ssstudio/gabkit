//! Hardware performance counters for the frame profiler: cycles, instructions, branches, L1d, last-level cache and
//! dTLB, counted in user space for the frame thread. Linux and Android only (perf_event_open); every other OS reports
//! "unavailable". Frames and scopes read the counters with `rdpmc` through the event's mmap page when the CPU allows it
//! (no syscall), else frames read the event groups with one `read` per group.
//!
//! A hybrid CPU has one PMU per core type and a thread counts only on the PMU of the core it runs on, so one event set is
//! opened per PMU and the deltas are summed. The cores have different counter sets, so on a hybrid CPU every `rdpmc` runs
//! inside an rseq critical section (`hw_rseq.c`): a thread that moves to another core type cannot execute
//! an index the new core lacks, which would fault. A group that the PMU cannot keep scheduled (E-cores have fewer counters) is
//! multiplexed by the kernel; its deltas are scaled by the time the pinned group ran over the time that group ran.
//!
//! One sampling thread: the thread that calls `open` is the only one that may call `frameBegin`, `frameEnd`,
//! `scopeBegin` and `scopeEnd` (a signal handler on it included). The events count that thread, the rseq guard uses
//! that thread's rseq area, and the frame and scope state is unsynchronised. A call from another thread gets no data
//! (N/A) and trips a debug assert.
const std = @import("std");
const builtin = @import("builtin");
const topology = @import("cache_topology.zig");

const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const PERF = linux.PERF;
/// Reading a counter in user space needs the x86 `rdpmc` instruction and the perf mmap page layout.
const rdpmc_possible = is_linux and builtin.cpu.arch == .x86_64;
const log = std.log.scoped(.gk_hw);

pub const Event = enum(u8) { cycles, instructions, branches, branch_misses, llc_ref, llc_miss, dtlb_miss, l1d_loads, l1d_miss };
pub const event_count = std.enums.values(Event).len;
pub const Counts = [event_count]u64;
pub const no_counts: Counts = @splat(0);

pub fn bit(e: Event) u16 {
    return @as(u16, 1) << @as(u4, @intCast(@intFromEnum(e)));
}

const group_count = 3;
const max_pmus = 8;
const max_depth = 64;
const no_lead: u8 = 0xff;
const all_groups: u8 = (1 << group_count) - 1;
const refresh_frames = 30;
const unity: u32 = 1 << 16;
const max_scale: u32 = 64 * unity;
const min_window_ns = 2_000_000;

const Spec = struct { kind: u32, config: u64, group: u8 };
const hw_type: u32 = @intFromEnum(PERF.TYPE.HARDWARE);
const cache_type: u32 = @intFromEnum(PERF.TYPE.HW_CACHE);
// A cache event's config is the cache id, the operation (read) in bits 8.. and the result in bits 16...
fn cacheConfig(id: PERF.COUNT.HW.CACHE, result: PERF.COUNT.HW.CACHE.RESULT) u64 {
    return @intFromEnum(id) | (@as(u64, @intFromEnum(PERF.COUNT.HW.CACHE.OP.READ)) << 8) | (@as(u64, @intFromEnum(result)) << 16);
}
fn hwConfig(c: PERF.COUNT.HW) u64 {
    return @intFromEnum(c);
}
// std has no PERF_FORMAT_* constants: group read with the enabled and running times.
const format_total_time_enabled = 1 << 0;
const format_total_time_running = 1 << 1;
const format_group = 1 << 3;
// Group 0 is pinned (it holds the fixed counters, so it always fits and is the time reference); groups 1 and 2 may
// be multiplexed on a PMU with few counters.
const specs = [event_count]Spec{
    .{ .kind = hw_type, .config = hwConfig(.CPU_CYCLES), .group = 0 }, // cycles
    .{ .kind = hw_type, .config = hwConfig(.INSTRUCTIONS), .group = 0 }, // instructions
    .{ .kind = hw_type, .config = hwConfig(.BRANCH_INSTRUCTIONS), .group = 0 }, // branches
    .{ .kind = hw_type, .config = hwConfig(.BRANCH_MISSES), .group = 0 }, // branch misses
    .{ .kind = hw_type, .config = hwConfig(.CACHE_REFERENCES), .group = 1 }, // cache references (last level)
    .{ .kind = hw_type, .config = hwConfig(.CACHE_MISSES), .group = 1 }, // cache misses (last level)
    .{ .kind = cache_type, .config = cacheConfig(.DTLB, .MISS), .group = 1 }, // dTLB read misses
    .{ .kind = cache_type, .config = cacheConfig(.L1D, .ACCESS), .group = 2 }, // L1d read accesses
    .{ .kind = cache_type, .config = cacheConfig(.L1D, .MISS), .group = 2 }, // L1d read misses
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
// Arm has armv8_pmuv3 or one PMU per cluster (armv8_pmuv3_N, armv9_*), which `scanArmPmus` finds by name.
const pmu_names = [_][]const u8{ "cpu", "cpu_core", "cpu_atom", "cpu_lowpower", "armv8_pmuv3" };

/// True for the sysfs names of Arm core PMUs.
pub fn isArmPmuName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "armv8_") or std.mem.startsWith(u8, name, "armv9_");
}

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
    /// The event that leads each group (its mmap page is the source of the group's running time in rdpmc mode); `no_lead`
    /// when the PMU opened none of the group.
    lead_e: [group_count]u8 = @splat(no_lead),
    /// The 30-frame multiplex average per event: for the `~` marker and `multiplexed`, and in a sample without exact
    /// times (`Sample.exact`) to tell a multiplexed group, whose events are then unavailable.
    scale: [event_count]u32 = @splat(unity),
    run: [group_count]u64 = @splat(0),
    prev_run: [group_count]u64 = @splat(0),
    /// The last good group reading, kept so a failed `read` leaves the counts finite (its events are marked stale).
    last: [event_count]u64 = @splat(0),
    opened: u16 = 0,
};

/// A counter sample. `running` is each group's running time in ns; `off` has bit g set when group g's leader was not
/// on a counter; `exact` has bit g set when that time is exact (a group `read`, or a page whose `cap_user_time` was set
/// when it was read: the kernel can clear it later); `stale` holds the events whose group `read` failed, so their `v` is
/// not a reading.
pub const Sample = struct {
    v: [max_pmus][event_count]u64 = undefined,
    running: [max_pmus][group_count]u64 = @splat(@splat(0)),
    off: [max_pmus]u8 = @splat(0),
    exact: [max_pmus]u8 = @splat(0),
    stale: [max_pmus]u16 = @splat(0),
};

/// The events of each group.
const group_bits = blk: {
    var out: [group_count]u16 = @splat(0);
    for (specs, 0..) |spec, e| out[spec.group] |= 1 << e;
    break :blk out;
};

var state: State = .closed;
var pmus: [max_pmus]Pmu = undefined;
var n_pmu: usize = 0;
var rdpmc_ok = false;
/// Every `rdpmc` goes through the rseq guard: the machine has more than one core PMU, so a thread can move between core types.
var guarded = false;
/// Which rseq area the guard uses (for the log line).
const RseqSource = enum { libc, own };
/// The thread pointer of the thread that called `open`: the address of a thread-local, unique among live threads.
var owner_thread: usize = 0;
threadlocal var thread_anchor: u8 = 0;

fn currentThread() usize {
    return @intFromPtr(&thread_anchor);
}

/// True on the thread that opened the counters. Any other thread gets no data; in Debug that is a caller bug and asserts
/// (tests call from another thread on purpose). Release keeps the check: correctness never rests on the assert.
inline fn onOwnerThread() bool {
    const ok = owner_thread == currentThread();
    if (comptime builtin.mode == .debug and !builtin.is_test) std.debug.assert(ok);
    return ok;
}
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
    owner_thread = currentThread();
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
    rseqTeardown();
    state = .closed;
    n_pmu = 0;
    rdpmc_ok = false;
    guarded = false;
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

/// Appends the sysfs Arm core PMUs (armv8_*, armv9_*) that list their CPUs, one per cluster on a heterogeneous chip.
fn scanArmPmus(descs: []PmuDesc, found: *usize) void {
    const dir = "/sys/bus/event_source/devices";
    const rc = linux.open(dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [2048]u8 align(8) = undefined;
    while (found.* < descs.len) {
        const got = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(got) != .SUCCESS or got == 0) return;
        var at: usize = 0;
        while (at < got and found.* < descs.len) {
            const start = at;
            const entry: *const linux.dirent64 = @ptrCast(@alignCast(&buf[start]));
            at += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&buf[start + @offsetOf(linux.dirent64, "name")])), 0);
            if (!isArmPmuName(name)) continue;
            var known = false;
            for (descs[0..found.*]) |d| known = known or std.mem.eql(u8, d.nameSlice(), name);
            if (known) continue;
            var path: [96]u8 = undefined;
            var type_buf: [32]u8 = undefined;
            var cpus_buf: [64]u8 = undefined;
            const cpus_text = topology.readFile(std.fmt.bufPrint(&path, dir ++ "/{s}/cpus", .{name}) catch continue, &cpus_buf) orelse continue;
            const type_text = topology.readFile(std.fmt.bufPrint(&path, dir ++ "/{s}/type", .{name}) catch continue, &type_buf) orelse continue;
            descs[found.*] = describePmu(name, type_text, cpus_text) orelse continue;
            found.* += 1;
        }
    }
}

/// Opens every event of every listed PMU for this thread. Fills `pmus`; returns how many PMUs opened something.
fn openPmus(descs: []const PmuDesc, extended: bool, first_err: *linux.E) usize {
    var n: usize = 0;
    for (descs) |d| {
        var p: Pmu = .{ .desc = d, .ext = if (extended) d.type_id else 0 };
        for (specs, 0..) |spec, e| {
            const group = spec.group;
            var attr: linux.perf_event_attr = .{
                .type = @enumFromInt(spec.kind),
                .config = spec.config | (p.ext << 32),
                .read_format = format_group | format_total_time_enabled | format_total_time_running,
            };
            attr.flags = .{
                .disabled = p.leader[group] < 0,
                .pinned = group == 0 and p.leader[group] < 0,
                .exclude_kernel = true,
                .exclude_hv = true,
            };
            const rc = linux.perf_event_open(&attr, 0, -1, p.leader[group], PERF.FLAG.FD_CLOEXEC);
            if (linux.errno(rc) != .SUCCESS) {
                if (first_err.* == .SUCCESS) first_err.* = linux.errno(rc);
                continue;
            }
            const fd: i32 = @intCast(rc);
            p.fd[e] = fd;
            p.opened |= @as(u16, 1) << @intCast(e);
            if (p.leader[group] < 0) p.leader[group] = fd;
        }
        if (p.opened == 0) continue;
        pmus[n] = p;
        n += 1;
    }
    return n;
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
    scanArmPmus(&descs, &found);
    // No sysfs listing (some Android builds): one plain core PMU.
    if (found == 0) {
        descs[0] = describePmu("cpu", "0", null).?;
        found = 1;
    }
    const extended = found > 1;

    var first_err: linux.E = .SUCCESS;
    n_pmu = openPmus(descs[0..found], extended, &first_err);
    if (n_pmu == 0 and extended) {
        // The kernel rejected the extended PMU types: count with the plain generic types. On a heterogeneous Arm chip
        // that counts only while the thread runs on the cluster the kernel picks for them.
        const plain = [1]PmuDesc{describePmu("cpu", "0", null).?};
        n_pmu = openPmus(&plain, false, &first_err);
        if (n_pmu != 0) log.info("hardware counters: PMU types not accepted, counting with the generic types (one cluster only)", .{});
    }
    if (n_pmu == 0) return failOpen(first_err);

    avail_mask = 0;
    var all: u16 = std.math.maxInt(u16);
    for (pmus[0..n_pmu]) |p| {
        avail_mask |= p.opened;
        all &= p.opened;
    }
    partial_mask = avail_mask & ~all;

    var user_rdpmc = rdpmc_possible;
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
    guarded = false;
    var no_rseq = false;
    var rseq_source: RseqSource = .libc;
    // More than one core PMU on the machine (`found`, not how many opened: with one PMU opened, or the generic types,
    // the thread still runs on both core types) can move the thread to a core type that lacks the index it just read.
    if (rdpmc_ok and found > 1) {
        if (rseqSetup(true)) |src| {
            guarded = true;
            rseq_source = src;
        } else {
            rdpmc_ok = false;
            no_rseq = true;
        }
    }
    for (pmus[0..n_pmu]) |*p| {
        for (p.fd, 0..) |fd, e| if (fd >= 0 and fd == p.leader[specs[e].group]) {
            p.lead_e[specs[e].group] = @intCast(e);
        };
    }

    for (pmus[0..n_pmu]) |p| for (p.leader) |leader| if (leader >= 0) {
        _ = linux.ioctl(leader, PERF.EVENT_IOC.RESET, PERF.IOC_FLAG_GROUP);
        _ = linux.ioctl(leader, PERF.EVENT_IOC.ENABLE, PERF.IOC_FLAG_GROUP);
    };
    state = .open;
    reason_len = 0;
    frame_gen = 0;
    // Prime the times (and the last readings) so the first frame scales from a real window.
    var scratch: Sample = .{};
    sampleRead(&scratch);
    log.info("hardware counters: {d} PMU{s}, {s}", .{ n_pmu, if (n_pmu == 1) "" else "s (hybrid CPU)", if (rdpmc_ok) (if (!guarded) "rdpmc" else if (rseq_source == .libc) "rdpmc (rseq guarded, glibc rseq area)" else "rdpmc (rseq guarded, own rseq area)") else if (no_rseq) "read() per frame, no per-scope counters (hybrid CPU without rseq)" else "read() per frame, no per-scope counters" });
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

inline fn rdtsc() u64 {
    if (comptime builtin.cpu.arch != .x86_64) unreachable;
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    asm volatile ("rdtsc"
        : [lo] "={eax}" (lo),
          [hi] "={edx}" (hi),
    );
    return (@as(u64, hi) << 32) | lo;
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

// rseq guard. A hybrid CPU's core types have different counter sets (this machine: 8 general counters on a P-core, 6 on an
// E-core), so `rdpmc` of an index that the page showed on one core type raises #GP (SIGSEGV) when the thread has moved to the
// other type in between. The read of the page's index and the `rdpmc` run inside one rseq critical section: the kernel
// aborts the section when the thread is preempted, migrated or signalled in it, so the instruction never runs on another core than
// the one whose index was read. The only instruction in the section that can fault is that `rdpmc`.
//
// The arming store is the last instruction before the section's start address, so a preemption, migration or signal
// right after it finds the instruction pointer inside the section and aborts it; one before it finds `rseq_cs` unarmed and
// the index is then read on whatever CPU the section runs on. No `cpu_id_start` check is needed, and there is none.
// The section has no stores, so an abort needs no cleanup. Status: 0 read, 1 nothing to read (no counter or no user access
// now: the page changed, the caller's lock check retries), 2 aborted.
const rseq_sig: u32 = 0x53053053;
const RseqCs = extern struct { version: u32 = 0, flags: u32 = 0, start_ip: u64 = 0, post_commit_offset: u64 = 0, abort_ip: u64 = 0 };
const RseqArea = extern struct { cpu_id_start: u32 = 0, cpu_id: u32 = 0, rseq_cs: u64 = 0, flags: u32 = 0, node_id: u32 = 0, mm_cid: u32 = 0, pad: u32 = 0 };
comptime {
    std.debug.assert(@sizeOf(RseqArea) == 32 and @offsetOf(RseqArea, "rseq_cs") == 8);
}

// The assembly is in src/hw_rseq.c (see there); these are the page layout facts it hard-codes.
comptime {
    if (rdpmc_possible) {
        const Caps = @FieldType(linux.perf_event_mmap_page, "capabilities");
        var caps = std.mem.zeroes(Caps);
        caps.user_rdpmc = true;
        std.debug.assert(@offsetOf(linux.perf_event_mmap_page, "index") == 12);
        std.debug.assert(@offsetOf(linux.perf_event_mmap_page, "capabilities") == 40);
        std.debug.assert(@as(u64, @bitCast(caps)) == 4);
    }
}
// Defined in src/hw_rseq.c: every module that compiles this file on x86-64 Linux needs that C source (the host module has it).
extern fn gk_hw_rdpmc_guarded(page: *const anyopaque, slot: *volatile u64, cs: *const RseqCs, out: *u64) callconv(.c) u32;
extern fn gk_hw_rseq_start() void;
extern fn gk_hw_rseq_end() void;
extern fn gk_hw_rseq_abort() void;
extern fn gk_hw_thread_pointer() usize;

var rseq_cs: RseqCs align(32) = .{};
/// The opening thread's `rseq_cs` field (its rseq area + 8), once the guard is set up.
var rseq_slot: ?*volatile u64 = null;
var rseq_own: RseqArea align(32) = .{};
/// The kernel may still write `rseq_own` for the thread that registered it. Stays true when the unregister failed (a
/// `close` on another thread), and then the area is never registered again: two threads must never share one area.
var rseq_own_registered = false;
/// Critical sections that were aborted (a preemption, migration or signal inside a read).
var rseq_aborts: u64 = 0;

pub fn rseqAborts() u64 {
    return rseq_aborts;
}

// glibc 2.35+ registers an rseq area for every thread and exports where it is.
/// Whether glibc's exported rseq area can carry the guard. `__rseq_size` is 0 when glibc did not register one. Since
/// glibc 2.40 it is the kernel's rseq feature size, not the 32-byte struct: 20 on the original ABI, 28 or 33 on newer
/// kernels (33 here), while 2.35-2.39 export 32. The guard uses only `cpu_id_start`, `cpu_id` and `rseq_cs` (bytes
/// 0-16), so any registered size from 16 up works.
fn libcRseqUsable(size: u32, offset: isize) bool {
    return size >= @offsetOf(RseqArea, "rseq_cs") + @sizeOf(u64) and offset != 0;
}

const libc_rseq_offset = if (builtin.link_libc and rdpmc_possible and !builtin.abi.isAndroid()) @extern(?*const isize, .{ .name = "__rseq_offset", .linkage = .weak }) else null;
const libc_rseq_size = if (builtin.link_libc and rdpmc_possible and !builtin.abi.isAndroid()) @extern(?*const u32, .{ .name = "__rseq_size", .linkage = .weak }) else null;

fn currentCpu() ?u32 {
    var cpu: u32 = 0;
    if (linux.errno(linux.syscall3(.getcpu, @intFromPtr(&cpu), 0, 0)) != .SUCCESS) return null;
    return cpu;
}

/// Finds glibc's rseq area for the calling thread (when `use_libc`) or registers its own, and arms the guard. Null when
/// the thread has none, or when the own area is still registered to another thread.
fn rseqSetup(use_libc: bool) ?RseqSource {
    if (comptime !rdpmc_possible) return null;
    var area: usize = 0;
    var source: RseqSource = .libc;
    if (use_libc and libc_rseq_offset != null and libc_rseq_size != null and libcRseqUsable(libc_rseq_size.?.*, libc_rseq_offset.?.*)) {
        area = @bitCast(@as(isize, @bitCast(gk_hw_thread_pointer())) +% libc_rseq_offset.?.*);
    } else if (rseq_own_registered) {
        // A registration that could not be undone (`close` ran on another thread): never reuse or re-register it.
        return null;
    } else {
        rseq_own = .{ .cpu_id = std.math.maxInt(u32) };
        const rc = linux.syscall4(.rseq, @intFromPtr(&rseq_own), @sizeOf(RseqArea), 0, rseq_sig);
        if (linux.errno(rc) != .SUCCESS) return null;
        rseq_own_registered = true;
        area = @intFromPtr(&rseq_own);
        source = .own;
    }
    if (area == 0 or area % 32 != 0) return null;
    // The area must be live for this thread: the kernel has written the CPU it runs on.
    const cpu_id: *volatile u32 = @ptrFromInt(area + @offsetOf(RseqArea, "cpu_id"));
    var live = false;
    for (0..4) |_| {
        const now = currentCpu() orelse break;
        if (cpu_id.* == now) {
            live = true;
            break;
        }
    }
    if (!live) return null;
    rseq_cs = .{
        .start_ip = @intFromPtr(&gk_hw_rseq_start),
        .post_commit_offset = @intFromPtr(&gk_hw_rseq_end) - @intFromPtr(&gk_hw_rseq_start),
        .abort_ip = @intFromPtr(&gk_hw_rseq_abort),
    };
    rseq_slot = @ptrFromInt(area + @offsetOf(RseqArea, "rseq_cs"));
    return source;
}

fn rseqTeardown() void {
    rseq_slot = null;
    if (comptime !rdpmc_possible) return;
    if (rseq_own_registered) {
        // Only the registering thread can unregister; from another thread this fails, the area stays registered to that
        // thread, and `rseq_own_registered` stays true so `rseqSetup` never hands the area to a second thread.
        const rc = linux.syscall4(.rseq, @intFromPtr(&rseq_own), @sizeOf(RseqArea), 1, rseq_sig);
        if (linux.errno(rc) == .SUCCESS) rseq_own_registered = false;
    }
}

/// What one pass of `sampleRdpmc` learned about a group's leader page.
const Leader = struct { present: bool = false, on: bool = false, user_time: bool = false, running: u64 = 0, offset: u64 = 0, mult: u32 = 0, shift: u6 = 0 };

/// One sample of every counter and every group's running time, taken in a single pass: every page's lock first, then every
/// counter (and the leaders' time fields), then ONE `rdtsc` that extends all the groups' running times to the same instant,
/// then every lock again; a changed lock or an aborted guard restarts the pass. With `user_time` a group's running time
/// is the leader's page time extended to now by the TSC (perf_event_mmap_page: the delta is added to running only while
/// the leader holds a counter); otherwise the page time lags the kernel's last scheduling event and the sample is not
/// exact. A user read of a counter takes the kernel's offset plus the live counter when the event is scheduled on this core.
fn sampleRdpmc(s: *Sample) void {
    if (comptime !rdpmc_possible) return;
    pass: while (true) {
        var seq: [max_pmus][event_count]u32 = undefined;
        for (pmus[0..n_pmu], 0..) |*p, i| for (0..event_count) |e| {
            seq[i][e] = if (p.page[e]) |pg| @atomicLoad(u32, &pg.lock, .acquire) else 0;
        };
        asm volatile ("" ::: .{ .memory = true });
        var lead: [max_pmus][group_count]Leader = @splat(@splat(.{}));
        var need_tsc = false;
        for (pmus[0..n_pmu], 0..) |*p, i| for (0..event_count) |e| {
            const pg = p.page[e] orelse {
                s.v[i][e] = 0;
                continue;
            };
            const index = pg.index;
            const width = pg.pcm_width;
            const caps = pg.capabilities;
            var count: i64 = pg.offset;
            if (caps.user_rdpmc and index != 0 and width != 0 and width <= 64) {
                var raw: u64 = 0;
                if (guarded) {
                    switch (gk_hw_rdpmc_guarded(@volatileCast(pg), rseq_slot.?, &rseq_cs, &raw)) {
                        0 => {},
                        1 => continue :pass,
                        else => {
                            rseq_aborts +%= 1;
                            continue :pass;
                        },
                    }
                } else raw = rdpmc(index - 1);
                const shift: u6 = @intCast(64 - width);
                var pmc: i64 = @bitCast(raw);
                pmc = (pmc << shift) >> shift;
                count +%= pmc;
            }
            s.v[i][e] = @bitCast(count);
            const g = specs[e].group;
            if (p.lead_e[g] == e) {
                lead[i][g] = .{
                    .present = true,
                    .on = index != 0,
                    .user_time = caps.user_time,
                    .running = pg.time_running,
                    .offset = pg.time_offset,
                    .mult = pg.time_mult,
                    .shift = @intCast(pg.time_shift & 63),
                };
                need_tsc = need_tsc or (index != 0 and caps.user_time);
            }
        };
        const cyc = if (need_tsc) rdtsc() else 0;
        for (0..n_pmu) |i| {
            s.stale[i] = 0;
            s.off[i] = 0;
            s.exact[i] = 0;
            for (0..group_count) |g| {
                const l = lead[i][g];
                var running = l.running;
                if (l.on and l.user_time) {
                    const quot = cyc >> l.shift;
                    const rem = cyc & ((@as(u64, 1) << l.shift) - 1);
                    // The kernel's offset anchors the product modulo 2^64, so the sum wraps on purpose.
                    running +%= l.offset +% quot *% l.mult +% ((rem *% l.mult) >> l.shift);
                }
                s.running[i][g] = if (l.present) running else 0;
                s.off[i] |= @as(u8, @intFromBool(!l.present or !l.on)) << @intCast(g);
                s.exact[i] |= @as(u8, @intFromBool(l.present and l.user_time)) << @intCast(g);
            }
        }
        asm volatile ("" ::: .{ .memory = true });
        for (pmus[0..n_pmu], 0..) |*p, i| for (0..event_count) |e| {
            if (p.page[e]) |pg| if (@atomicLoad(u32, &pg.lock, .acquire) != seq[i][e]) continue :pass;
        };
        return;
    }
}

/// One `read` per group: fills the counts and times and refreshes the multiplex scales from the same reading. A group
/// whose `read` fails or comes back short is marked stale, so no delta over it is reported.
fn sampleRead(s: *Sample) void {
    if (comptime !is_linux) return;
    for (pmus[0..n_pmu], 0..) |*p, i| {
        s.v[i] = p.last;
        s.stale[i] = 0;
        s.off[i] = 0;
        s.exact[i] = all_groups;
        s.running[i] = @splat(0);
        for (0..group_count) |g| {
            const leader = p.leader[g];
            if (leader < 0) continue;
            var buf: [3 + event_count]u64 = undefined;
            const got = linux.read(leader, @ptrCast(&buf), @sizeOf(@TypeOf(buf)));
            var members: usize = 0;
            for (specs, 0..) |spec, e| members += @intFromBool(spec.group == g and p.fd[e] >= 0);
            const nr: usize = if (linux.errno(got) == .SUCCESS and got >= 3 * 8) @intCast(@min(buf[0], event_count)) else 0;
            if (nr != members or got < (3 + nr) * 8) {
                s.stale[i] |= group_bits[g];
                continue;
            }
            p.run[g] = buf[2];
            s.running[i][g] = buf[2];
            var member: usize = 0;
            for (specs, 0..) |spec, e| {
                if (spec.group != g or p.fd[e] < 0) continue;
                s.v[i][e] = buf[3 + member];
                p.last[e] = buf[3 + member];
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

/// What a counted interval measured. `mask` holds the events whose `counts` are complete: an event a PMU lacks, a
/// group that was not counting for any of the interval, or one whose reading failed, is cleared for any interval in
/// which that PMU ran, so it reads as unavailable, never as 0.
pub const Delta = struct {
    counts: Counts = no_counts,
    mask: u16 = 0,

    /// Both events complete, so a ratio of them is over the same PMUs.
    pub fn has(d: Delta, a: Event, b: Event) bool {
        return d.mask & (bit(a) | bit(b)) == bit(a) | bit(b);
    }
};

const all_events: u16 = (1 << event_count) - 1;

/// Per-event deltas from `a` to `b`, summed over the PMUs that ran. With exact times (both samples) a group's count is
/// scaled to the time the PMU's pinned group 0 ran in the interval (its multiplex ratio over the interval itself, not a
/// running average), which is the frame's count on that PMU. An unmeasured value is cleared from `mask`, never guessed:
/// a group that did not run in the interval at all (group 0 included, a pinned group in error state), one whose running
/// time went backwards, one that ran under 1/64 of group 0's time, and, in a group that ran only part of the interval,
/// every event that counted nothing (a group that ran the whole interval can read a real 0). Without exact times the
/// page times lag, so nothing is scaled: a group that is off its counter at either end, or that the 30-frame average
/// says is multiplexed, is cleared.
pub fn delta(a: *const Sample, b: *const Sample) Delta {
    var out: Delta = .{ .mask = all_events };
    var ran_any = false;
    for (pmus[0..n_pmu], 0..) |*p, i| {
        const stale = a.stale[i] | b.stale[i];
        // A failed read hides whether the PMU ran, so its events are incomplete whether or not anything else moved.
        out.mask &= ~stale;
        // Group 0's time is the scale reference: when it is not exact, no group of the PMU can be scaled.
        const both_exact = a.exact[i] & b.exact[i];
        const exact: u8 = if (both_exact & 1 != 0) both_exact else 0;
        var ok = p.opened & ~stale;
        var run: [group_count]u64 = undefined;
        var ran = false;
        for (0..group_count) |g| {
            run[g] = 0;
            if (group_bits[g] & stale != 0) continue;
            const d = b.running[i][g] -% a.running[i][g];
            ran = ran or d != 0;
            // A negative running time is a torn or stale page, not a measurement.
            if (@as(i64, @bitCast(d)) < 0) ok &= ~group_bits[g] else run[g] = d;
        }
        inline for (0..event_count) |e| ran = ran or (stale >> e) & 1 == 0 and b.v[i][e] != a.v[i][e];
        if (!ran) continue;
        ran_any = true;
        var factor: [group_count]u32 = @splat(unity);
        for (0..group_count) |g| {
            if ((exact >> @intCast(g)) & 1 != 0) {
                if (run[g] == 0) {
                    ok &= ~group_bits[g];
                } else if (g != 0) {
                    // Group 0 is the reference: with no time on it there is nothing to scale to. A group that ran under
                    // 1/64 of it is too far from a measurement to scale.
                    if (run[0] == 0 or run[0] > 64 * @as(u128, run[g])) {
                        ok &= ~group_bits[g];
                        continue;
                    }
                    factor[g] = scaleFactor(run[0], run[g]);
                    if (isScaled(factor[g])) {
                        // A partly-run group that saw nothing of an event says nothing about the rest of the interval.
                        inline for (0..event_count) |e| {
                            if (specs[e].group == g and b.v[i][e] == a.v[i][e]) ok &= ~(@as(u16, 1) << e);
                        }
                    }
                }
            } else {
                if ((a.off[i] | b.off[i]) >> @intCast(g) & 1 != 0) ok &= ~group_bits[g];
                inline for (0..event_count) |e| {
                    if (specs[e].group == g and isScaled(p.scale[e])) ok &= ~(@as(u16, 1) << e);
                }
            }
        }
        inline for (0..event_count) |e| {
            const d = b.v[i][e] -% a.v[i][e];
            if (d != 0 and ok & (@as(u16, 1) << e) != 0) out.counts[e] +|= applyScale(d, factor[specs[e].group]);
        }
        out.mask &= ok;
    }
    if (!ran_any) out.mask = 0;
    return out;
}

/// Start of a frame on the frame thread: resets the scope stack and takes the baseline.
pub fn frameBegin() void {
    if (state != .open or !onOwnerThread()) return;
    stack_depth = 0;
    frame_gen +%= 1;
    sampleFrame(&frame_base);
}

/// End of the frame: the counts since `frameBegin`, or null when nothing was counted.
pub fn frameEnd() ?Delta {
    if (state != .open or !onOwnerThread()) return null;
    var now: Sample = undefined;
    sampleFrame(&now);
    const d = delta(&frame_base, &now);
    if (rdpmc_ok) {
        since_refresh += 1;
        if (since_refresh >= refresh_frames) {
            since_refresh = 0;
            var scratch: Sample = undefined;
            sampleRead(&scratch);
        }
    }
    return if (d.mask != 0) d else null;
}

pub const Slot = struct { index: u8 = 0, gen: u16 = 0 };

/// Whether `scopeBegin` can count now: x86-64 Linux with `rdpmc` working. A cheap test for callers that want to skip the
/// call (the stage scopes); false on Arm, on Android, with `rdpmc` withdrawn and before `open`.
pub inline fn scopesCount() bool {
    if (comptime !rdpmc_possible) return false;
    return state == .open and rdpmc_ok;
}

/// Per-scope counting needs rdpmc: a `read` syscall per scope would cost more than the scope.
pub inline fn scopeBegin() Slot {
    if (comptime !rdpmc_possible) return .{};
    if (state != .open or !rdpmc_ok or stack_depth == max_depth or !onOwnerThread()) return .{};
    sampleRdpmc(&stack[stack_depth]);
    stack_depth += 1;
    return .{ .index = @intCast(stack_depth), .gen = frame_gen };
}

pub inline fn scopeEnd(slot: Slot) ?Delta {
    if (comptime !rdpmc_possible) return null;
    if (slot.index == 0 or slot.gen != frame_gen or slot.index > stack_depth or !onOwnerThread()) return null;
    var now: Sample = undefined;
    sampleRdpmc(&now);
    stack_depth = slot.index - 1;
    const d = delta(&stack[stack_depth], &now);
    return if (d.mask != 0) d else null;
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
    const d = frameEnd() orelse return error.TestUnexpectedResult;
    try std.testing.expect(d.has(.cycles, .instructions));
    try std.testing.expect(d.counts[@intFromEnum(Event.cycles)] > 1_000_000);
    try std.testing.expect(d.counts[@intFromEnum(Event.instructions)] > 1_000_000);
}

test "a PMU that ran without an event, or a group that never ran, clears it from the delta mask" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    n_pmu = 2;
    pmus[0] = .{ .opened = all_events };
    pmus[1] = .{ .opened = all_events & ~bit(.l1d_miss) };
    var a: Sample = .{ .v = @splat(@splat(0)) };
    var b = a;
    const cycles = @intFromEnum(Event.cycles);
    const loads = @intFromEnum(Event.l1d_loads);
    const miss = @intFromEnum(Event.l1d_miss);
    b.v[0][cycles] = 100;
    b.v[0][loads] = 1000;
    b.v[0][miss] = 40;

    // Only the PMU that has every event ran: everything is complete.
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 40), d.counts[miss]);

    // The second PMU ran too and cannot count L1d misses: the misses are unavailable, the loads still add up.
    b.v[1][cycles] = 50;
    b.v[1][loads] = 500;
    d = delta(&a, &b);
    try std.testing.expect(d.mask & bit(.l1d_miss) == 0);
    try std.testing.expect(d.mask & bit(.l1d_loads) != 0);
    try std.testing.expect(!d.has(.l1d_miss, .l1d_loads));
    try std.testing.expect(d.has(.instructions, .cycles));
    try std.testing.expectEqual(@as(u64, 1500), d.counts[loads]);

    // A multiplexed group that never ran while its PMU did is unavailable.
    b.v[1] = @splat(0);
    pmus[0].scale[@intFromEnum(Event.llc_miss)] = 0;
    pmus[0].scale[@intFromEnum(Event.llc_ref)] = 0;
    d = delta(&a, &b);
    try std.testing.expect(d.mask & bit(.llc_miss) == 0);
    try std.testing.expect(d.mask & bit(.llc_ref) == 0);
    try std.testing.expect(d.mask & bit(.cycles) != 0);

    // No PMU ran: nothing is complete.
    d = delta(&a, &a);
    try std.testing.expectEqual(@as(u16, 0), d.mask);
}

const test_loads = @intFromEnum(Event.l1d_loads);
const test_cycles = @intFromEnum(Event.cycles);
const test_ref = @intFromEnum(Event.llc_ref);

/// One PMU with every event; the samples carry exact times (`exactSample`) unless a test clears `Sample.exact`.
fn testPmu() void {
    n_pmu = 1;
    pmus[0] = .{ .opened = all_events };
}

fn exactSample() Sample {
    return .{ .v = @splat(@splat(0)), .exact = @splat(all_groups) };
}

test "an exact group that did not run in the interval is unavailable, one that ran part of it is scaled by its own time" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = a;
    // Group 0 ran 1000 ns, the LLC group 500 ns, the L1d group none.
    b.running[0] = .{ 1000, 500, 0 };
    b.v[0][test_cycles] = 2000;
    b.v[0][test_ref] = 30;
    b.v[0][test_loads] = 0;
    var d = delta(&a, &b);
    try std.testing.expectEqual(@as(u64, 2000), d.counts[test_cycles]);
    // Partial running: 30 counted in 500 ns of 1000 ns.
    try std.testing.expectEqual(@as(u64, 60), d.counts[test_ref]);
    try std.testing.expect(d.mask & bit(.llc_ref) != 0);
    // No running time: the zero is not a measurement.
    try std.testing.expect(d.mask & bit(.l1d_loads) == 0);
    try std.testing.expect(d.mask & bit(.l1d_miss) == 0);
    try std.testing.expect(d.mask & bit(.cycles) != 0);

    // A group that ran half the interval and counted nothing is unmeasured; one that ran all of it counted a real 0.
    a = b;
    b.running[0] = .{ 1100, 550, 100 };
    b.v[0][test_cycles] = 2100;
    d = delta(&a, &b);
    try std.testing.expect(d.mask & bit(.llc_ref) == 0);
    try std.testing.expect(d.mask & bit(.llc_miss) == 0);
    try std.testing.expect(d.mask & bit(.cycles) != 0);
    try std.testing.expect(d.mask & bit(.l1d_loads) != 0);
    try std.testing.expectEqual(@as(u64, 0), d.counts[test_loads]);
    b = a;

    // The interval is the difference of the two samples, not their totals.
    a = b;
    b.running[0] = .{ 1500, 700, 100 };
    b.v[0][test_cycles] = 3000;
    b.v[0][test_ref] = 50;
    b.v[0][@intFromEnum(Event.llc_miss)] = 7;
    b.v[0][@intFromEnum(Event.dtlb_miss)] = 9;
    b.v[0][test_loads] = 5;
    b.v[0][@intFromEnum(Event.l1d_miss)] = 2;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 1000), d.counts[test_cycles]);
    try std.testing.expectEqual(@as(u64, 50), d.counts[test_ref]);
    try std.testing.expectEqual(@as(u64, 25), d.counts[test_loads]);
}

test "a pinned group 0 that did not run clears its events, and the groups that cannot scale to it" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = a;
    // Group 0 in error state: no running time, counters frozen at 0. Group 1 ran.
    b.running[0] = .{ 0, 400, 0 };
    b.v[0][test_ref] = 10;
    var d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask);

    // Nothing ran anywhere (the PMU of another core): no data.
    b.running[0] = .{ 0, 0, 0 };
    b.v[0][test_ref] = 0;
    d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask);
}

test "a group whose read failed at either end of the interval is unavailable" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = a;
    b.running[0] = .{ 1000, 1000, 1000 };
    b.v[0][test_cycles] = 500;
    b.v[0][test_loads] = 70;
    const l1d = group_bits[2];
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 70), d.counts[test_loads]);

    b.stale[0] = l1d;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~l1d, d.mask);
    try std.testing.expectEqual(@as(u64, 0), d.counts[test_loads]);
    try std.testing.expectEqual(@as(u64, 500), d.counts[test_cycles]);

    b.stale[0] = 0;
    a.stale[0] = l1d;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~l1d, d.mask);
}

test "without exact times nothing is scaled and a rotated-out group is unavailable, never 0 or scaled" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a: Sample = .{ .v = @splat(@splat(0)) };
    var b = a;
    b.v[0][test_cycles] = 100;
    b.v[0][test_ref] = 30;
    // Every leader on a counter and no multiplexing: raw counts, nothing scaled.
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 30), d.counts[test_ref]);

    // A leader off its counter at either end: unavailable (the page times lag, so a rotation cannot be measured).
    b.off[0] = 0b100;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[2], d.mask);
    try std.testing.expectEqual(@as(u64, 0), d.counts[test_loads]);
    b.off[0] = 0;
    a.off[0] = 0b010;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
    try std.testing.expectEqual(@as(u64, 0), d.counts[test_ref]);
    a.off[0] = 0;

    // The 30-frame average says the group is multiplexed: its events are unavailable, not scaled by it (nor 0).
    for (specs, 0..) |sp, e| if (sp.group == 1) {
        pmus[0].scale[e] = 2 * unity;
    };
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
    try std.testing.expectEqual(@as(u64, 0), d.counts[test_ref]);
    try std.testing.expectEqual(@as(u64, 100), d.counts[test_cycles]);
    // A group that never ran (scale 0) is unavailable too.
    for (specs, 0..) |sp, e| if (sp.group == 1) {
        pmus[0].scale[e] = 0;
    };
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
}

test "exactness is per interval: a sample whose page had no user_time makes the whole interval inexact" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = exactSample();
    // Group 1 ran half of group 0's time: scaled while both ends are exact.
    b.running[0] = .{ 1000, 500, 1000 };
    b.v[0][test_cycles] = 100;
    b.v[0][test_ref] = 30;
    b.v[0][@intFromEnum(Event.llc_miss)] = 3;
    b.v[0][@intFromEnum(Event.dtlb_miss)] = 3;
    b.v[0][test_loads] = 4;
    b.v[0][@intFromEnum(Event.l1d_miss)] = 4;
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 60), d.counts[test_ref]);
    // The kernel cleared cap_user_time before the second sample: the times lag, so nothing is scaled.
    b.exact[0] = 0b101;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 30), d.counts[test_ref]);
    b.off[0] = 0b010;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
}

test "a running time that went backwards or under 1/64 of group 0 is unavailable" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = exactSample();
    a.running[0] = .{ 1000, 1000, 1000 };
    b.running[0] = .{ 2000, 1999, 2000 };
    b.v[0][test_cycles] = 10;
    b.v[0][test_loads] = 10;
    for ([_]Event{ .llc_ref, .llc_miss, .dtlb_miss }) |e| b.v[0][@intFromEnum(e)] = 5;
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);

    // Group 1 ran 15 ns of group 0's 1000 ns (a ratio above 64): unavailable, not capped and scaled.
    b.running[0] = .{ 2000, 1015, 2000 };
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
    // Exactly 64x is still a measurement.
    b.running[0] = .{ 1000 + 640, 1010, 1000 + 640 };
    d = delta(&a, &b);
    try std.testing.expect(d.mask & group_bits[1] == group_bits[1]);

    // Group 1's time went backwards: unavailable.
    b.running[0] = .{ 2000, 900, 2000 };
    d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask & group_bits[1]);
    try std.testing.expect(d.mask & bit(.cycles) != 0);
    // Group 0's went backwards: every group that scales to it goes with it.
    b.running[0] = .{ 900, 2000, 2000 };
    d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask & (group_bits[0] | group_bits[1]));
}

test "in a partly-run group every event with a zero delta is unavailable" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    const a = exactSample();
    var b = exactSample();
    // Group 1 ran half the interval: llc_ref counted, llc_miss and dtlb_miss did not, so those two are unmeasured.
    b.running[0] = .{ 1000, 500, 1000 };
    b.v[0][test_cycles] = 100;
    b.v[0][test_ref] = 30;
    const d = delta(&a, &b);
    try std.testing.expect(d.mask & bit(.llc_ref) != 0);
    try std.testing.expectEqual(@as(u64, 60), d.counts[test_ref]);
    try std.testing.expect(d.mask & bit(.llc_miss) == 0);
    try std.testing.expect(d.mask & bit(.dtlb_miss) == 0);
    // The fully-run group 2 still reads a real 0.
    try std.testing.expect(d.mask & bit(.l1d_loads) != 0);
}

test "Arm core PMU names" {
    try std.testing.expect(isArmPmuName("armv8_pmuv3_0"));
    try std.testing.expect(isArmPmuName("armv9_cortex_a720"));
    try std.testing.expect(!isArmPmuName("cpu_core"));
    try std.testing.expect(!isArmPmuName("breakpoint"));
}

test "glibc's rseq area is accepted at every registered size the guard can use" {
    // glibc 2.40+ exports the kernel feature size: 20 (original ABI), 28, 33 (this machine); 2.35-2.39 export 32.
    for ([_]u32{ 16, 20, 28, 32, 33 }) |size| try std.testing.expect(libcRseqUsable(size, -160));
    // 0: glibc registered nothing. Below 16 the `rseq_cs` field is not covered.
    try std.testing.expect(!libcRseqUsable(0, -160));
    try std.testing.expect(!libcRseqUsable(12, -160));
    try std.testing.expect(!libcRseqUsable(32, 0));
}

test "a PMU whose every group read failed clears its events even when it looks idle" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    pmus[1] = pmus[0];
    n_pmu = 2;
    var a = exactSample();
    var b = a;
    // The thread ran 1000 ns on PMU 0 (500 cycles) and 1000 ns on PMU 1 (700 cycles), but PMU 1's group reads failed at
    // the end. Reporting 500 as complete would be wrong (the true total is 1200): unavailable.
    b.running[0] = .{ 1000, 1000, 1000 };
    b.v[0][test_cycles] = 500;
    b.running[1] = .{ 1000, 1000, 1000 };
    b.v[1][test_cycles] = 700;
    b.stale[1] = all_events;
    var d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask);
    // The same when the failed sample repeats the last good reading, so PMU 1 looks as if it never ran.
    b.running[1] = @splat(0);
    b.v[1] = @splat(0);
    d = delta(&a, &b);
    try std.testing.expectEqual(@as(u16, 0), d.mask);
    // Only group 2 of PMU 1 failed: the other groups still add up.
    b.stale[1] = group_bits[2];
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[2], d.mask);
    try std.testing.expectEqual(@as(u64, 500), d.counts[test_cycles]);
}

test "a group 0 time that is not exact makes the whole PMU inexact, so nothing is scaled to it" {
    const saved_n = n_pmu;
    const saved = pmus;
    defer {
        n_pmu = saved_n;
        pmus = saved;
    }
    testPmu();
    var a = exactSample();
    var b = exactSample();
    // Group 1 ran half of group 0's page time, but group 0's page had no cap_user_time at the first sample.
    a.exact[0] = all_groups & ~@as(u8, 1);
    b.running[0] = .{ 1000, 500, 1000 };
    b.v[0][test_cycles] = 100;
    b.v[0][test_ref] = 30;
    var d = delta(&a, &b);
    try std.testing.expectEqual(all_events, d.mask);
    try std.testing.expectEqual(@as(u64, 30), d.counts[test_ref]);
    // A leader off its counter is then unavailable, as in any inexact interval.
    b.off[0] = 0b010;
    d = delta(&a, &b);
    try std.testing.expectEqual(all_events & ~group_bits[1], d.mask);
}

test "a thread other than the one that opened the counters gets no data and leaves the frame alone" {
    if (!is_linux) return error.SkipZigTest;
    open();
    defer close();
    if (status() != .open) return error.SkipZigTest;
    frameBegin();
    const owner_slot = scopeBegin();
    const gen = frame_gen;
    const depth = stack_depth;
    const Other = struct {
        fn run(slot: Slot, frame: *?Delta, scope: *?Delta, begun: *Slot) void {
            scope.* = scopeEnd(slot);
            begun.* = scopeBegin();
            frameBegin();
            frame.* = frameEnd();
        }
    };
    var frame: ?Delta = .{};
    var scope: ?Delta = .{};
    var begun: Slot = .{ .index = 99 };
    const t = try std.Thread.spawn(.{}, Other.run, .{ owner_slot, &frame, &scope, &begun });
    t.join();
    try std.testing.expect(frame == null);
    try std.testing.expect(scope == null);
    try std.testing.expectEqual(@as(u8, 0), begun.index);
    try std.testing.expectEqual(gen, frame_gen);
    try std.testing.expectEqual(depth, stack_depth);
    // The opening thread still counts its frame.
    var x: u64 = 1;
    for (0..2_000_000) |i| x = x *% 6364136223846793005 +% i;
    std.mem.doNotOptimizeAway(x);
    if (owner_slot.index != 0) _ = scopeEnd(owner_slot);
    const own = frameEnd() orelse return error.TestUnexpectedResult;
    try std.testing.expect(own.has(.cycles, .instructions));
}

test "an own rseq area that another thread failed to unregister is never registered again" {
    if (comptime !rdpmc_possible) return error.SkipZigTest;
    defer {
        rseq_own_registered = false;
        rseq_slot = null;
    }
    // The area is registered to some other thread (the opener); `close` runs on this test's helper thread, whose
    // unregister the kernel refuses because the area is not its own.
    rseq_own_registered = true;
    const t = try std.Thread.spawn(.{}, rseqTeardown, .{});
    t.join();
    try std.testing.expect(rseq_own_registered);
    // The next setup returns before registering (a registration would first reset `rseq_own`) and arms no slot.
    rseq_own.cpu_id = 1234;
    try std.testing.expectEqual(@as(?RseqSource, null), rseqSetup(false));
    try std.testing.expectEqual(@as(u32, 1234), rseq_own.cpu_id);
    try std.testing.expect(rseq_slot == null);
}
