//! I/O exports: tickets and file operations over the runtime's `gk_io.Runtime`.
//!
//! Ticket protocol (every asynchronous call in the ABI follows it):
//!   1. a `*_begin_*` call returns a ticket (`u64`, never 0) in its `out_ticket` argument;
//!   2. the host calls `gk_io_poll` until it stops returning `pending` (`ok` means done, anything else is the
//!      failure status of the job);
//!   3. the host reads the result with `gk_io_result_read` (or a typed reader such as `gk_save_load_result`);
//!   4. the host calls `gk_io_release` exactly once.
//!
//! Result ownership: the result bytes belong to GabKit and stay valid, readable any number of times, until
//! `gk_io_release` (or `gk_runtime_destroy`). The host never receives a pointer to them; `gk_io_result_read` copies
//! into a caller buffer and reports the full size, so a first call with `len` 0 sizes the buffer (the snprintf
//! convention used by `gk_last_error`). A host that never releases a ticket leaks its result until the runtime is
//! destroyed. Releasing is safe in any state: a still-running job is canceled (blocking) and its result dropped.
//!
//! `gk_io_poll` is what moves a finished job's result from the I/O runtime into its ticket entry, so it must be
//! called at least once before the result can be read. A released or unknown ticket reports `stale_handle`, also
//! from `gk_io_release` and `gk_io_cancel`. Each ticket carries a kind (raw file result or save load): the typed
//! readers refuse the other kind with `invalid_argument` instead of guessing from the bytes.
//! All calls come from the runtime's single host thread; the jobs themselves run on worker threads.

const std = @import("std");
const gk_io = @import("gk_io");
const gk_save = @import("gk_save");
const foundation = @import("gk_foundation");
const core = @import("core.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;

pub const Ctx = struct { r: *core.Runtime, io: *gk_io.Runtime, store: *gk_save.Store };

/// The runtime and its I/O runtime, or null after recording why not.
pub fn ctxOf(rt: ?*gk_runtime) ?Ctx {
    const r = core.runtimeOf(rt) orelse return null;
    const io = r.io orelse {
        r.detail.set("runtime was created without a root directory", .{});
        return null;
    };
    return .{ .r = r, .io = io, .store = r.store.? };
}

/// Registers a ticket of `kind` before its job starts, so that recording the job's ticket cannot fail. Pass the result
/// to `ticketOut` once the job runs, or to `abandonTicket` when it did not start.
pub fn reserveTicket(c: Ctx, kind: core.TicketKind) error{OutOfMemory}!core.NewTicket {
    return core.ticketNew(c.r, kind);
}

pub fn abandonTicket(c: Ctx, res: core.NewTicket) void {
    core.ticketDrop(c.r, res.handle);
}

/// Binds the started job `t` to the reserved ticket and hands the ticket handle to the host.
pub fn ticketOut(c: Ctx, res: core.NewTicket, t: gk_io.Ticket, out: *u64) gk_status {
    const v: u64 = @backingInt(t);
    if (std.debug.runtime_safety) {
        // A gk_io ticket is owned by exactly one table entry.
        for (c.r.handles.items) |slot| {
            if (slot.kind != .ticket) continue;
            const e: *core.TicketEntry = @ptrCast(@alignCast(slot.ptr.?));
            std.debug.assert(e.io != v);
        }
    }
    res.entry.io = v;
    out.* = res.handle;
    return .ok;
}

/// A status that must never be stored as a final result: `pending` means "still running", so a job that ended with
/// it (or a `gk_io` ticket the table lost) is reported as `internal`.
fn finalStatus(st: gk_status) gk_status {
    return if (st == .pending or st == .stale_handle) .internal else st;
}

/// Polls `entry`'s job; the first time it is no longer pending its result is moved into the entry. Nothing here
/// allocates, so a finished job's result cannot be lost to out of memory. The status is never `stale_handle`.
pub fn settle(c: Ctx, entry: *core.TicketEntry) gk_status {
    if (entry.settled) return entry.status;
    const ticket: gk_io.Ticket = @fromBackingInt(entry.io);
    switch (c.io.poll(ticket)) {
        .pending => return .pending,
        .failed => |st| {
            _ = c.io.take(ticket) catch {};
            entry.settled = true;
            entry.status = finalStatus(st);
            return entry.status;
        },
        .done => {
            const bytes = c.io.take(ticket) catch |e| {
                entry.settled = true;
                entry.status = finalStatus(foundation.fromError(e));
                return entry.status;
            };
            entry.settled = true;
            entry.status = .ok;
            entry.bytes = bytes;
            return .ok;
        },
    }
}

/// The settled result of ticket `t` when the job succeeded and the ticket is of `kind`; otherwise the status to return.
pub fn resultOf(c: Ctx, t: u64, kind: core.TicketKind) union(enum) { bytes: []const u8, status: gk_status } {
    const entry = core.ticketIn(c.r, t) orelse return .{ .status = .stale_handle };
    const st = settle(c, entry);
    if (st != .ok) return .{ .status = st };
    if (entry.kind != kind) return .{ .status = .invalid_argument };
    return .{ .bytes = entry.bytes };
}

/// Non-blocking. `ok`: finished successfully, `pending`: still running, anything else: the job's failure status
/// (`canceled` after `gk_io_cancel`) or `stale_handle` for a released or unknown ticket. Repeated polls of a
/// finished ticket return the same status.
pub export fn gk_io_poll(rt: ?*gk_runtime, ticket: u64) gk_status {
    const c = ctxOf(rt) orelse return .unsupported;
    const entry = core.ticketIn(c.r, ticket) orelse return .stale_handle;
    return settle(c, entry);
}

/// Requests cancellation and waits for the job to stop (blocking). Afterwards the ticket polls `canceled` and its
/// result is dropped, even when the job had already finished. Does not release the ticket. `stale_handle` for an
/// unknown ticket.
pub export fn gk_io_cancel(rt: ?*gk_runtime, ticket: u64) gk_status {
    const c = ctxOf(rt) orelse return .unsupported;
    const entry = core.ticketIn(c.r, ticket) orelse return .stale_handle;
    if (entry.settled) {
        c.r.allocator.free(entry.bytes);
        entry.bytes = &.{};
        entry.status = .canceled;
        return .ok;
    }
    c.io.cancel(@fromBackingInt(entry.io));
    return .ok;
}

/// Frees the ticket and its result; the ticket value is stale afterwards, so a second release (or any unknown
/// ticket) returns `stale_handle` and frees nothing. Any state: a running job is canceled first (blocking).
pub export fn gk_io_release(rt: ?*gk_runtime, ticket: u64) gk_status {
    const c = ctxOf(rt) orelse return .unsupported;
    const entry = core.ticketIn(c.r, ticket) orelse return .stale_handle;
    if (!entry.settled) c.io.release(@fromBackingInt(entry.io));
    core.ticketDrop(c.r, ticket);
    return .ok;
}

/// Copies the result bytes of a finished raw ticket (read, write, delete) into `buf` (at most `len`; a null `buf`
/// counts as length 0) and stores the full result size in `out_total`. Returns `ok` when the job succeeded (compare
/// `out_total` with `len` to detect truncation), `pending` while it runs, or the job's failure status. A save load
/// ticket is `invalid_argument`: use `gk_save_load_result`.
pub export fn gk_io_result_read(rt: ?*gk_runtime, ticket: u64, buf: ?[*]u8, len: usize, out_total: ?*usize) gk_status {
    const c = ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const total = out_total orelse return core.nullArg(rt, "out_total");
    switch (resultOf(c, ticket, .raw)) {
        .status => |st| {
            if (st == .invalid_argument) return core.fail(rt, st, "ticket is not a raw I/O ticket", .{});
            return st;
        },
        .bytes => |b| {
            core.copyOut(b, buf, len);
            total.* = b.len;
            return .ok;
        },
    }
}

fn pathArg(rt: ?*gk_runtime, path: ?[*]const u8, len: usize) ?[]const u8 {
    const p = core.strOf(path, len) orelse {
        _ = core.fail(rt, .invalid_argument, "null path with length {d}", .{len});
        return null;
    };
    return p;
}

fn beginFail(rt: ?*gk_runtime, what: []const u8, e: anyerror) gk_status {
    return core.fail(rt, foundation.fromError(e), "{s} failed: {s}", .{ what, @errorName(e) });
}

/// Starts reading `path` (relative to the runtime root, no `..`). The ticket result is the file's bytes.
pub export fn gk_io_begin_read(rt: ?*gk_runtime, path: ?[*]const u8, path_len: usize, out_ticket: ?*u64) gk_status {
    const c = ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const p = pathArg(rt, path, path_len) orelse return .invalid_argument;
    const res = reserveTicket(c, .raw) catch return core.oom(rt);
    const t = c.io.beginRead(p) catch |e| {
        abandonTicket(c, res);
        return beginFail(rt, "begin read", e);
    };
    return ticketOut(c, res, t, out);
}

/// Starts an atomic write (temp file, sync, rename; parent directories are created). `data` is copied before this
/// returns. The ticket result is empty.
pub export fn gk_io_begin_write(rt: ?*gk_runtime, path: ?[*]const u8, path_len: usize, data: ?[*]const u8, data_len: usize, out_ticket: ?*u64) gk_status {
    const c = ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const p = pathArg(rt, path, path_len) orelse return .invalid_argument;
    const d = core.bytesOf(data, data_len) orelse return core.fail(rt, .invalid_argument, "null data with length {d}", .{data_len});
    const res = reserveTicket(c, .raw) catch return core.oom(rt);
    const t = c.io.beginWrite(p, d) catch |e| {
        abandonTicket(c, res);
        return beginFail(rt, "begin write", e);
    };
    return ticketOut(c, res, t, out);
}

/// Starts deleting `path`. A missing file fails the ticket with `not_found`. The ticket result is empty.
pub export fn gk_io_begin_delete(rt: ?*gk_runtime, path: ?[*]const u8, path_len: usize, out_ticket: ?*u64) gk_status {
    const c = ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const p = pathArg(rt, path, path_len) orelse return .invalid_argument;
    const res = reserveTicket(c, .raw) catch return core.oom(rt);
    const t = c.io.beginDelete(p) catch |e| {
        abandonTicket(c, res);
        return beginFail(rt, "begin delete", e);
    };
    return ticketOut(c, res, t, out);
}

pub fn testRuntime(tmp: *std.testing.TmpDir) !*gk_runtime {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    const rt = core.gk_runtime_create(&.{ .struct_size = @sizeOf(core.gk_runtime_options), .flags = 0, .root_dir = &buf, .root_dir_len = n });
    return rt orelse error.TestUnexpectedResult;
}

pub fn waitDone(rt: *gk_runtime, t: u64) !void {
    var spins: usize = 0;
    while (gk_io_poll(rt, t) == .pending) : (spins += 1) {
        if (spins > 5_000_000) return error.Timeout;
        std.atomic.spinLoopHint();
    }
}

test "write, poll, read back, release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRuntime(&tmp);
    defer core.gk_runtime_destroy(rt);

    var t: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_io_begin_write(rt, "a/b.txt", 7, "hello", 5, &t));
    try waitDone(rt, t);
    try std.testing.expectEqual(gk_status.ok, gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_release(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_cancel(rt, t));

    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(rt, "a/b.txt", 7, &t));
    try waitDone(rt, t);
    var total: usize = 0;
    try std.testing.expectEqual(gk_status.ok, gk_io_result_read(rt, t, null, 0, &total));
    try std.testing.expectEqual(@as(usize, 5), total);
    // A null buffer counts as length 0 whatever `len` says.
    try std.testing.expectEqual(gk_status.ok, gk_io_result_read(rt, t, null, 64, &total));
    try std.testing.expectEqual(@as(usize, 5), total);
    var buf: [3]u8 = undefined;
    try std.testing.expectEqual(gk_status.ok, gk_io_result_read(rt, t, &buf, buf.len, &total));
    try std.testing.expectEqualStrings("hel", &buf);
    try std.testing.expectEqual(@as(usize, 5), total);
    try std.testing.expectEqual(gk_status.ok, gk_io_release(rt, t));

    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(rt, "missing", 7, &t));
    try waitDone(rt, t);
    try std.testing.expectEqual(gk_status.not_found, gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.not_found, gk_io_result_read(rt, t, null, 0, &total));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(rt, t));

    try std.testing.expectEqual(gk_status.ok, gk_io_begin_delete(rt, "a/b.txt", 7, &t));
    try waitDone(rt, t);
    try std.testing.expectEqual(gk_status.ok, gk_io_cancel(rt, t));
    try std.testing.expectEqual(gk_status.canceled, gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(rt, t));
}

test "a runtime without a root directory has no I/O" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var t: u64 = 0;
    try std.testing.expectEqual(gk_status.unsupported, gk_io_begin_read(rt, "x", 1, &t));
    try std.testing.expectEqual(gk_status.unsupported, gk_io_poll(rt, 1));
    try std.testing.expectEqual(gk_status.unsupported, gk_io_release(rt, 1));
}

test "escaping paths are refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try testRuntime(&tmp);
    defer core.gk_runtime_destroy(rt);
    var t: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(rt, "../x", 4, &t));
    try waitDone(rt, t);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(rt, t));
}

test "tickets are tagged per runtime and null out pointers are refused" {
    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    const a = try testRuntime(&tmp_a);
    defer core.gk_runtime_destroy(a);
    const b = try testRuntime(&tmp_b);
    defer core.gk_runtime_destroy(b);
    var ta: u64 = 0;
    var tb: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(a, "x", 1, &ta));
    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(b, "x", 1, &tb));
    // Both are the first ticket of a fresh runtime, so only the runtime tag tells them apart.
    try std.testing.expect(ta != tb);
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_poll(b, ta));
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_cancel(b, ta));
    try std.testing.expectEqual(gk_status.stale_handle, gk_io_release(b, ta));
    try waitDone(a, ta);
    try waitDone(b, tb);
    try std.testing.expectEqual(gk_status.ok, gk_io_release(a, ta));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(b, tb));

    try std.testing.expectEqual(gk_status.invalid_argument, gk_io_begin_read(a, "x", 1, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_io_begin_write(a, "x", 1, "y", 1, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_io_begin_delete(a, "x", 1, null));
    try std.testing.expectEqual(gk_status.ok, gk_io_begin_read(a, "x", 1, &ta));
    try waitDone(a, ta);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_io_result_read(a, ta, null, 0, null));
    try std.testing.expectEqual(gk_status.ok, gk_io_release(a, ta));
}

pub const meta = struct {
    pub const params = .{
        .gk_io_poll = .{"rt", "ticket"},
        .gk_io_cancel = .{"rt", "ticket"},
        .gk_io_release = .{"rt", "ticket"},
        .gk_io_result_read = .{"rt", "ticket", "buf", "len", "out_total"},
        .gk_io_begin_read = .{"rt", "path", "path_len", "out_ticket"},
        .gk_io_begin_write = .{"rt", "path", "path_len", "data", "data_len", "out_ticket"},
        .gk_io_begin_delete = .{"rt", "path", "path_len", "out_ticket"},
    };
    pub const docs = .{
        .gk_io_poll = "Non-blocking. `ok`: finished successfully, `pending`: still running, anything else: the job's failure status (`canceled` after `gk_io_cancel`) or `stale_handle` for a released or unknown ticket. Repeated polls of a finished ticket return the same status.",
        .gk_io_cancel = "Requests cancellation and waits for the job to stop (blocking). Afterwards the ticket polls `canceled` and its result is dropped, even when the job had already finished. Does not release the ticket. `stale_handle` for an unknown ticket.",
        .gk_io_release = "Frees the ticket and its result; the ticket value is stale afterwards, so a second release (or any unknown ticket) returns `stale_handle` and frees nothing. Any state: a running job is canceled first (blocking).",
        .gk_io_result_read = "Copies the result bytes of a finished raw ticket (read, write, delete) into `buf` (at most `len`; a null `buf` counts as length 0) and stores the full result size in `out_total`. Returns `ok` when the job succeeded (compare `out_total` with `len` to detect truncation), `pending` while it runs, or the job's failure status. A save load ticket is `invalid_argument`: use `gk_save_load_result`.",
        .gk_io_begin_read = "Starts reading `path` (relative to the runtime root, no `..`). The ticket result is the file's bytes.",
        .gk_io_begin_write = "Starts an atomic write (temp file, sync, rename; parent directories are created). `data` is copied before this returns. The ticket result is empty.",
        .gk_io_begin_delete = "Starts deleting `path`. A missing file fails the ticket with `not_found`. The ticket result is empty.",
    };
};
