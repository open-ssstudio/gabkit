//! ABI core: version, runtime context, handle table, ticket table and last-error detail.
//!
//! Allocator decision: every allocation the ABI makes (handle objects, ticket results, I/O jobs, save slots) goes
//! through one allocator per runtime, `std.heap.c_allocator` (libc malloc/free). malloc is thread-safe, which the
//! I/O worker threads need, adds no threadlocal of its own and returns memory to the process. It replaces the earlier
//! page-granular `page_allocator`, which cost a whole page per handle box. `std.heap.smp_allocator` was rejected
//! because it uses a threadlocal, and bionic only loads a TLS segment from a shared object on API 29+. Every target
//! links libc (desktop Linux through build.zig, Android through the NDK sysroot, Apple through libSystem). Subsystems
//! that need many small allocations carve them from an arena over `rt.allocator`.
//!
//! Handles: `gk_runtime` itself is a raw pointer (it is the root; use after `gk_runtime_destroy` is undefined
//! behavior, and `gk_runtime_destroy(null)` is a no-op). Every other object, tickets included, is a `u64` handle
//! resolved through the runtime's handle table together with a kind tag:
//!
//!     bits 63..52  runtime tag   (12 bits)
//!     bits 51..32  generation    (20 bits, 1 ..= 0xFFFFF)
//!     bits 31..0   slot index    (32 bits)
//!
//! Every live runtime owns a distinct tag (taken from a process-wide pool of 4096, rotating so a recent tag is not
//! reused at once; `gk_runtime_create` returns null when all 4096 are live), so a handle used with another live runtime
//! never resolves. A destroyed, never-issued, foreign or wrong-kind handle (or a null runtime) resolves to nothing and
//! the call returns `stale_handle`; double destroy returns `stale_handle` and frees nothing. Generations start at 1
//! (so the value 0 is never live) and a slot is retired for good when its generation reaches the maximum, so a handle
//! value is never reissued by one runtime. `gk_runtime_destroy` destroys every handle still live.
//!
//! Host callbacks (the `time_type` function) must not call back into GabKit for the handle that invoked them: such a
//! call returns `pending`. `gk_runtime_destroy` called from inside any callback is ignored.

const std = @import("std");
const foundation = @import("gk_foundation");
const gk_io = @import("gk_io");
const gk_save = @import("gk_save");

pub const gk_status = foundation.Status;

/// The allocator behind every runtime. Also used by the few calls that run without a runtime.
pub const default_allocator = std.heap.c_allocator;

/// Opaque runtime context. Created by `gk_runtime_create`, passed to every call that can fail or allocate.
/// One thread at a time.
pub const gk_runtime = opaque {};

/// Creation options. `struct_size` is `sizeof(gk_runtime_options)` as the host compiled it, so the struct can grow
/// without breaking older hosts: a host built against the 8-byte v1 layout (`struct_size` 8) gets a runtime without
/// I/O. `flags` is reserved and must be 0.
pub const gk_runtime_options = extern struct {
    struct_size: u32,
    flags: u32,
    /// v2. Writable root directory for all file and save I/O (UTF-8, created if missing, not NUL-terminated).
    /// Relative paths resolve against the process working directory, so mobile hosts pass an absolute app-data path.
    /// Null or empty: the runtime has no I/O and every `gk_io_*` / `gk_save_*` call returns `unsupported`.
    root_dir: ?[*]const u8 = null,
    root_dir_len: usize = 0,
};

/// `struct_size` of the original options layout (no root directory).
pub const options_v1_size = 8;

/// The library version, packed by `gk_version` as `major << 16 | minor << 8 | patch`.
pub const version_major: u8 = 0;
pub const version_minor: u8 = 2;
pub const version_patch: u8 = 0;

/// What a ticket's result bytes are. Typed readers refuse tickets of another kind with `invalid_argument`.
pub const TicketKind = enum(u8) {
    /// File bytes (read) or an empty result (write, delete, save write, save delete): `gk_io_result_read`.
    raw,
    /// `[source u8 (low nibble) | trust (high nibble)][quarantined u8]` + envelope bytes: `gk_save_load_result`, which reads
    /// the source only.
    save_load,
};

/// A ticket the host holds (handle kind `.ticket`). Created by the `*_begin_*` call before the job starts (so nothing
/// needs memory when a job finishes) and freed by `gk_io_release`.
pub const TicketEntry = struct {
    kind: TicketKind,
    /// The `gk_io` ticket of the job; 0 until the job has started.
    io: u64 = 0,
    /// The job's result was taken from `gk_io` (`status` and `bytes` are valid).
    settled: bool = false,
    status: gk_status = .ok,
    bytes: []u8 = &.{},
};

/// What a handle points at. Handles of one kind never resolve as another.
pub const HandleKind = enum(u8) {
    none = 0,
    config_registry,
    input_tracker,
    button,
    tweens,
    path,
    view_nav,
    popup_nav,
    ttl_table,
    asset_cache,
    ticket,
};

pub const DestroyFn = *const fn (allocator: std.mem.Allocator, ptr: *anyopaque) void;

const HandleSlot = struct {
    generation: u32 = 1,
    kind: HandleKind = .none,
    ptr: ?*anyopaque = null,
    destroy: ?DestroyFn = null,
    next_free: u32 = no_slot,
};

const no_slot = std.math.maxInt(u32);

pub const tag_bits = 12;
pub const generation_bits = 20;
pub const max_generation: u32 = (1 << generation_bits) - 1;
const tag_count = 1 << tag_bits;

// Process-wide pool of runtime tags: one bit per tag, set while a live runtime owns it.
// 32-bit words: 32-bit targets have no 64-bit atomic read-modify-write.
var tags_in_use: [tag_count / 32]std.atomic.Value(u32) = @splat(.init(0));
var tag_hint: std.atomic.Value(u32) = .init(0);

fn tagAcquire() ?u16 {
    const start = tag_hint.fetchAdd(1, .monotonic);
    for (0..tag_count) |i| {
        const t: u32 = (start +% @as(u32, @intCast(i))) % tag_count;
        const mask = @as(u32, 1) << @intCast(t % 32);
        if (tags_in_use[t / 32].fetchOr(mask, .acq_rel) & mask == 0) return @intCast(t);
    }
    return null;
}

fn tagRelease(t: u16) void {
    const mask = @as(u32, 1) << @intCast(t % 32);
    _ = tags_in_use[t / 32].fetchAnd(~mask, .acq_rel);
}

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    detail: foundation.ErrorDetail,
    /// This runtime's handle tag (see the module comment).
    tag: u16,
    /// Null when the host gave no root directory.
    io: ?*gk_io.Runtime = null,
    /// Slot store over `io`; heap-allocated because it must stay at a fixed address. Non-null iff `io` is.
    store: ?*gk_save.Store = null,
    handles: std.ArrayList(HandleSlot) = .empty,
    free_handle: u32 = no_slot,
    /// Number of host callbacks currently running inside a call on this runtime; `gk_runtime_destroy` is refused
    /// while it is non-zero.
    in_callback: u32 = 0,
};

pub fn runtimeOf(rt: ?*gk_runtime) ?*Runtime {
    return @ptrCast(@alignCast(rt));
}

/// Records `status` and a message on the runtime (when there is one) and returns the status.
pub fn fail(rt: ?*gk_runtime, status: gk_status, comptime fmt: []const u8, args: anytype) gk_status {
    if (runtimeOf(rt)) |r| r.detail.set(fmt, args);
    return status;
}

// ---- handle table ---------------------------------------------------------------------------------------------------

fn pack(tag: u16, generation: u32, index: u32) u64 {
    return @as(u64, tag) << (generation_bits + 32) | @as(u64, generation) << 32 | index;
}

/// Registers `ptr` (owned by the table from now on; freed through `destroy`) and returns its handle. On error the
/// caller still owns `ptr`.
pub fn handleNew(r: *Runtime, kind: HandleKind, ptr: *anyopaque, destroy: DestroyFn) error{OutOfMemory}!u64 {
    std.debug.assert(kind != .none);
    var index = r.free_handle;
    if (index == no_slot) {
        if (r.handles.items.len >= no_slot) return error.OutOfMemory;
        index = @intCast(r.handles.items.len);
        try r.handles.append(r.allocator, .{});
    } else {
        r.free_handle = r.handles.items[index].next_free;
    }
    const slot = &r.handles.items[index];
    std.debug.assert(slot.kind == .none and slot.generation != 0 and slot.generation <= max_generation);
    slot.kind = kind;
    slot.ptr = ptr;
    slot.destroy = destroy;
    slot.next_free = no_slot;
    return pack(r.tag, slot.generation, index);
}

/// Finishes a `*_create`: registers `ptr` and writes its handle to `out`. On out of memory `destroy` frees the object
/// (it must cope with a fully initialised one) and the status is returned.
pub fn handlePublish(r: *Runtime, rt: ?*gk_runtime, kind: HandleKind, ptr: *anyopaque, destroy: DestroyFn, out: *u64) gk_status {
    out.* = handleNew(r, kind, ptr, destroy) catch {
        destroy(r.allocator, ptr);
        return fail(rt, .out_of_memory, "out of memory", .{});
    };
    return .ok;
}

pub fn oom(rt: ?*gk_runtime) gk_status {
    return fail(rt, .out_of_memory, "out of memory", .{});
}

fn slotOf(r: *Runtime, kind: HandleKind, h: u64) ?*HandleSlot {
    if (@as(u12, @truncate(h >> (generation_bits + 32))) != r.tag) return null;
    const index: u32 = @truncate(h);
    if (index >= r.handles.items.len) return null;
    const slot = &r.handles.items[index];
    if (slot.kind != kind or slot.generation != @as(u20, @truncate(h >> 32))) return null;
    return slot;
}

/// The object behind handle `h` of `kind`, or null when `h` is stale, never issued, of another kind or of another
/// runtime, or `rt` is null.
pub fn handleGet(comptime T: type, rt: ?*gk_runtime, kind: HandleKind, h: u64) ?*T {
    const r = runtimeOf(rt) orelse return null;
    const slot = slotOf(r, kind, h) orelse return null;
    return @ptrCast(@alignCast(slot.ptr));
}

/// Destroys the object behind `h`; `stale_handle` (and nothing freed) when `h` does not resolve.
pub fn handleDestroy(rt: ?*gk_runtime, kind: HandleKind, h: u64) gk_status {
    const r = runtimeOf(rt) orelse return .stale_handle;
    const slot = slotOf(r, kind, h) orelse return .stale_handle;
    releaseSlot(r, slot, @truncate(h));
    return .ok;
}

fn releaseSlot(r: *Runtime, slot: *HandleSlot, index: u32) void {
    slot.destroy.?(r.allocator, slot.ptr.?);
    slot.kind = .none;
    slot.ptr = null;
    slot.destroy = null;
    // A slot whose generation is spent is retired: it never re-enters the free list, so no handle value repeats.
    if (slot.generation >= max_generation) return;
    slot.generation += 1;
    slot.next_free = r.free_handle;
    r.free_handle = index;
}

fn destroyTicket(allocator: std.mem.Allocator, p: *anyopaque) void {
    const e: *TicketEntry = @ptrCast(@alignCast(p));
    allocator.free(e.bytes);
    allocator.destroy(e);
}

/// Allocates a ticket entry of `kind` and registers it, before the job starts. Call `abandonTicket` when the job
/// does not start. The returned handle is the value the host gets.
pub const NewTicket = struct { entry: *TicketEntry, handle: u64 };

pub fn ticketNew(r: *Runtime, kind: TicketKind) error{OutOfMemory}!NewTicket {
    const e = try r.allocator.create(TicketEntry);
    e.* = .{ .kind = kind };
    const h = handleNew(r, .ticket, e, destroyTicket) catch {
        r.allocator.destroy(e);
        return error.OutOfMemory;
    };
    return .{ .entry = e, .handle = h };
}

/// The ticket entry behind handle `h`, or null when it is stale, foreign or not a ticket.
pub fn ticketIn(r: *Runtime, h: u64) ?*TicketEntry {
    const slot = slotOf(r, .ticket, h) orelse return null;
    return @ptrCast(@alignCast(slot.ptr));
}

/// Drops a ticket made by `ticketNew` whose job did not start (or that was freed by `gk_io_release`).
pub fn ticketDrop(r: *Runtime, h: u64) void {
    const slot = slotOf(r, .ticket, h) orelse return;
    releaseSlot(r, slot, @truncate(h));
}

/// `invalid_argument` for a required pointer argument that is null.
pub fn nullArg(rt: ?*gk_runtime, comptime name: []const u8) gk_status {
    return fail(rt, .invalid_argument, "null pointer argument `" ++ name ++ "`", .{});
}

// ---- runtime ----------------------------------------------------------------------------------------------------------

/// Packed library version: `major << 16 | minor << 8 | patch`.
pub export fn gk_version() u32 {
    return @as(u32, version_major) << 16 | @as(u32, version_minor) << 8 | version_patch;
}

/// Returns null when `opts` is malformed (`struct_size` below the v1 size, or reserved `flags` set) or memory is
/// exhausted. There is no runtime yet to carry a detail message in that case.
pub export fn gk_runtime_create(opts: ?*const gk_runtime_options) ?*gk_runtime {
    var root: []const u8 = "";
    if (opts) |o| {
        if (o.struct_size < options_v1_size or o.flags != 0) return null;
        if (o.struct_size >= @sizeOf(gk_runtime_options)) {
            if (o.root_dir_len != 0) {
                const p = o.root_dir orelse return null;
                root = p[0..o.root_dir_len];
            }
        }
    }
    const allocator = default_allocator;
    const tag = tagAcquire() orelse return null;
    const rt = allocator.create(Runtime) catch {
        tagRelease(tag);
        return null;
    };
    rt.* = .{ .allocator = allocator, .detail = .{}, .tag = tag };
    if (root.len != 0) {
        const io = gk_io.Runtime.create(allocator, root, .{}) catch {
            tagRelease(tag);
            allocator.destroy(rt);
            return null;
        };
        const store = allocator.create(gk_save.Store) catch {
            io.destroy();
            tagRelease(tag);
            allocator.destroy(rt);
            return null;
        };
        store.* = gk_save.Store.init(io, gk_save.store.default_dir);
        rt.io = io;
        rt.store = store;
    }
    return @ptrCast(rt);
}

/// Accepts null. Cancels running I/O, frees every ticket result and destroys every handle still live. The pointer
/// is invalid afterwards: using a destroyed runtime is undefined behavior (the one place without a stale check).
/// Ignored (nothing is destroyed) when called from inside a host callback.
pub export fn gk_runtime_destroy(rt: ?*gk_runtime) void {
    const r = runtimeOf(rt) orelse return;
    if (r.in_callback != 0) return;
    // Every job must end before the store goes (job cleanup frees slots in it) and the store before `io` (it frees
    // through `io.gpa`): release the tickets still running, which cancels them and runs their cleanup.
    for (r.handles.items, 0..) |*slot, i| {
        if (slot.kind != .ticket) continue;
        const e: *TicketEntry = @ptrCast(@alignCast(slot.ptr.?));
        if (!e.settled and e.io != 0) if (r.io) |io| io.release(@fromBackingInt(e.io));
        releaseSlot(r, slot, @intCast(i));
    }
    if (r.store) |st| {
        st.deinit();
        r.allocator.destroy(st);
    }
    if (r.io) |io| io.destroy();
    for (r.handles.items, 0..) |*slot, i| {
        if (slot.kind != .none) releaseSlot(r, slot, @intCast(i));
    }
    r.handles.deinit(r.allocator);
    tagRelease(r.tag);
    r.allocator.destroy(r);
}

/// The slice behind an input `ptr`/`len`; a null `ptr` is valid only with `len == 0` (otherwise null: the caller
/// reports `invalid_argument`).
pub fn bytesOf(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (ptr) |p| return p[0..len];
    return if (len == 0) &.{} else null;
}

/// UTF-8 string argument: like `bytesOf`.
pub const strOf = bytesOf;

/// Output buffer `ptr`/`len`: a null `ptr` counts as length 0, whatever `len` says.
pub fn outBytes(ptr: ?[*]u8, len: usize) []u8 {
    const p = ptr orelse return &.{};
    return p[0..len];
}

/// Copies as much of `src` as fits into the output buffer (see `outBytes`).
pub fn copyOut(src: []const u8, buf: ?[*]u8, len: usize) void {
    const dst = outBytes(buf, len);
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
}

/// Copies the last failure message (UTF-8, not NUL-terminated) into `buf` as far as it fits and returns its full
/// length, so a result above `len` means truncation. Failing calls set it; successful calls leave it alone.
pub export fn gk_last_error(rt: ?*const gk_runtime, buf: ?[*]u8, len: usize) usize {
    const r = runtimeOf(@constCast(rt)) orelse return 0;
    return r.detail.copyTo(outBytes(buf, len));
}

test "runtime lifecycle and error detail" {
    const rt = gk_runtime_create(null).?;
    defer gk_runtime_destroy(rt);
    try std.testing.expectEqual(@as(usize, 0), gk_last_error(rt, null, 0));
    _ = fail(rt, .invalid_argument, "bad {s} {d}", .{ "x", 3 });
    var buf: [64]u8 = undefined;
    const n = gk_last_error(rt, &buf, buf.len);
    try std.testing.expectEqualStrings("bad x 3", buf[0..n]);
    try std.testing.expectEqual(@as(usize, 7), gk_last_error(rt, &buf, 3));
    try std.testing.expectEqual(@as(usize, 0), gk_last_error(null, &buf, buf.len));
}

test "create rejects malformed options" {
    try std.testing.expect(gk_runtime_create(&.{ .struct_size = 4, .flags = 0 }) == null);
    try std.testing.expect(gk_runtime_create(&.{ .struct_size = 8, .flags = 1 }) == null);
    const rt = gk_runtime_create(&.{ .struct_size = 64, .flags = 0 }).?;
    gk_runtime_destroy(rt);
    gk_runtime_destroy(null);
}

test "a v1-sized options struct ignores the root directory fields" {
    const o: gk_runtime_options = .{ .struct_size = options_v1_size, .flags = 0, .root_dir = "/nonexistent/never", .root_dir_len = 18 };
    const rt = gk_runtime_create(&o).?;
    defer gk_runtime_destroy(rt);
    try std.testing.expect(runtimeOf(rt).?.io == null);
}

fn testDestroy(a: std.mem.Allocator, p: *anyopaque) void {
    a.destroy(@as(*u32, @ptrCast(@alignCast(p))));
}

test "handle table: kinds, generations, recycling and runtime teardown" {
    const rt = gk_runtime_create(null).?;
    defer gk_runtime_destroy(rt);
    const r = runtimeOf(rt).?;
    const one = try r.allocator.create(u32);
    const h1 = try handleNew(r, .button, one, testDestroy);
    try std.testing.expect(h1 != 0);
    try std.testing.expect(handleGet(u32, rt, .button, h1) != null);
    try std.testing.expect(handleGet(u32, rt, .tweens, h1) == null); // wrong kind
    try std.testing.expect(handleGet(u32, null, .button, h1) == null);
    try std.testing.expectEqual(gk_status.stale_handle, handleDestroy(rt, .tweens, h1));
    try std.testing.expectEqual(gk_status.ok, handleDestroy(rt, .button, h1));
    try std.testing.expectEqual(gk_status.stale_handle, handleDestroy(rt, .button, h1)); // double destroy

    // The freed slot is reused with a new generation, so the old value stays dead.
    const two = try r.allocator.create(u32);
    const h2 = try handleNew(r, .button, two, testDestroy);
    try std.testing.expectEqual(@as(u32, @truncate(h1)), @as(u32, @truncate(h2)));
    try std.testing.expect(h1 != h2);
    try std.testing.expect(handleGet(u32, rt, .button, h1) == null);
    try std.testing.expect(handleGet(u32, rt, .button, h2) != null);
    // Garbage values never resolve.
    try std.testing.expect(handleGet(u32, rt, .button, 0) == null);
    try std.testing.expect(handleGet(u32, rt, .button, std.math.maxInt(u64)) == null);
    // `h2` and this one are destroyed by gk_runtime_destroy.
    const three = try r.allocator.create(u32);
    _ = try handleNew(r, .path, three, testDestroy);
}

test "a slot is retired when its generation is spent" {
    const rt = gk_runtime_create(null).?;
    defer gk_runtime_destroy(rt);
    const r = runtimeOf(rt).?;
    const first = try handleNew(r, .button, try r.allocator.create(u32), testDestroy);
    try std.testing.expectEqual(gk_status.ok, handleDestroy(rt, .button, first));
    r.handles.items[0].generation = max_generation - 1;

    const a = try handleNew(r, .button, try r.allocator.create(u32), testDestroy);
    try std.testing.expectEqual(gk_status.ok, handleDestroy(rt, .button, a));
    const b = try handleNew(r, .button, try r.allocator.create(u32), testDestroy); // last generation of slot 0
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @truncate(b)));
    try std.testing.expectEqual(max_generation, @as(u32, @truncate(b >> 32)) & max_generation);
    try std.testing.expectEqual(gk_status.ok, handleDestroy(rt, .button, b));
    try std.testing.expect(r.free_handle == no_slot); // retired, not on the free list
    const c = try handleNew(r, .button, try r.allocator.create(u32), testDestroy);
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @truncate(c))); // a new slot
    for ([_]u64{ first, a, b }) |old| try std.testing.expect(handleGet(u32, rt, .button, old) == null);
    try std.testing.expect(handleGet(u32, rt, .button, c) != null);
}

test "every live runtime has its own tag, and foreign handles never resolve" {
    const n = 1 << tag_bits;
    const rts = try std.testing.allocator.alloc(*gk_runtime, n);
    defer std.testing.allocator.free(rts);
    const hs = try std.testing.allocator.alloc(u64, n);
    defer std.testing.allocator.free(hs);
    var made: usize = 0;
    defer for (rts[0..made]) |rt| gk_runtime_destroy(rt);
    var seen: [n]bool = @splat(false);
    while (made < n) : (made += 1) {
        const rt = gk_runtime_create(null) orelse return error.TestUnexpectedResult;
        rts[made] = rt;
        const r = runtimeOf(rt).?;
        try std.testing.expect(!seen[r.tag]); // distinct while all are live
        seen[r.tag] = true;
        hs[made] = try handleNew(r, .button, try r.allocator.create(u32), testDestroy);
    }
    // Every runtime starts at generation 1, slot 0: only the tag tells the handles apart.
    for (hs[0..n], 0..) |h, i| {
        for ([_]usize{ i, (i + 1) % n, (i + n - 1) % n, (i * 7 + 3) % n }) |j| {
            try std.testing.expectEqual(i == j, handleGet(u32, rts[j], .button, h) != null);
        }
    }
    try std.testing.expect(gk_runtime_create(null) == null); // all 4096 tags are live
    gk_runtime_destroy(rts[5]);
    rts[5] = rts[n - 1];
    made -= 1;
    const again = gk_runtime_create(null) orelse return error.TestUnexpectedResult; // a freed tag comes back
    gk_runtime_destroy(again);
}

test "version packs" {
    try std.testing.expectEqual(@as(u32, 0x000200), gk_version());
}
