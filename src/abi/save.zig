//! Save exports: the slot store over the runtime root (`saves/<slot>.json`, `.bak`, quarantined `.corrupt-<n>`).
//!
//! A save is a complete envelope the game wrote (docs/formats/save.md); the store validates it before touching the
//! disk and handles the backup rotation, atomic writes and quarantining of corrupt files. Slot names are
//! `[A-Za-z0-9_-]{1,64}`. Blocking variants run on the host thread; ticketed variants follow the ticket protocol in
//! io.zig and are what a frame loop should use.
//!
//! One operation per slot at a time. A slot with an operation in flight (a ticketed save, load or delete that has not
//! ended, or a blocking call from another thread) makes every further call on it return `pending` at once: the three
//! blocking calls (`gk_save_write`, `gk_save_read`, `gk_save_delete`) and the three `gk_save_begin_*` calls alike. No
//! ticket is created then and no output is written. The slot is busy from the begin call until the job ends, so a
//! ticket that polls anything but `pending` has freed its slot.

const std = @import("std");
const gk_io = @import("gk_io");
const gk_save = @import("gk_save");
const foundation = @import("gk_foundation");
const core = @import("core.zig");
const io = @import("io.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;

/// Which file a load came from.
pub const gk_save_source = enum(u32) {
    /// The slot's primary file.
    primary = 0,
    /// The primary was missing or corrupt and the `.bak` copy was used.
    backup = 1,
};

/// Describes a loaded envelope. `size` is the full envelope length even when the caller's buffer was smaller.
pub const gk_save_info = extern struct {
    source: gk_save_source,
    /// Files quarantined during this load (a corrupt primary and/or backup were renamed to `.corrupt-<n>`).
    /// Non-zero means data was lost or rolled back and the host may want to tell the player.
    quarantined: u32,
    size: u64,
};

fn slotOf(rt: ?*gk_runtime, slot: ?[*]const u8, len: usize) ?[]const u8 {
    return core.strOf(slot, len) orelse {
        _ = core.fail(rt, .invalid_argument, "null slot name with length {d}", .{len});
        return null;
    };
}

fn failErr(rt: ?*gk_runtime, what: []const u8, e: anytype) gk_status {
    return core.fail(rt, foundation.fromError(e), "{s} failed: {s}", .{ what, @errorName(e) });
}

fn oom(rt: ?*gk_runtime) gk_status {
    return core.fail(rt, .out_of_memory, "out of memory", .{});
}

/// Blocking. Writes the envelope `bytes` to `slot` (rotating the previous file to `.bak`). `corrupt_data` or
/// `version_mismatch` when the envelope does not validate; nothing on disk changes then. `pending` when the slot has
/// an operation in flight.
pub export fn gk_save_write(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize, bytes: ?[*]const u8, len: usize) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    const b = core.bytesOf(bytes, len) orelse return core.fail(rt, .invalid_argument, "null envelope with length {d}", .{len});
    c.store.save(s, b) catch |e| return failErr(rt, "save", e);
    return .ok;
}

/// Blocking. Loads `slot`, falling back to the backup when the primary is corrupt (quarantining what it skips).
/// Copies at most `buf_len` bytes; `out_info.size` is the full length. `not_found` when the slot was never saved,
/// `corrupt_data` when every file was corrupt, `pending` when the slot has an operation in flight.
pub export fn gk_save_read(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize, buf: ?[*]u8, buf_len: usize, out_info: ?*gk_save_info) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const info = out_info orelse return core.nullArg(rt, "out_info");
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    var l = c.store.load(s) catch |e| return failErr(rt, "load", e);
    defer l.deinit(c.r.allocator);
    core.copyOut(l.bytes, buf, buf_len);
    info.* = .{ .source = @enumFromInt(@backingInt(l.source)), .quarantined = l.quarantined, .size = l.bytes.len };
    return .ok;
}

/// Blocking. Removes the slot's primary and backup files (quarantined files stay). `not_found` if neither existed,
/// `pending` when the slot has an operation in flight.
pub export fn gk_save_delete(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    c.store.delete(s) catch |e| return failErr(rt, "delete", e);
    return .ok;
}

/// Ticketed `gk_save_write`; the envelope is copied before this returns. The ticket result is empty. `pending`
/// (synchronously, no ticket) when the slot has an operation in flight.
pub export fn gk_save_begin_write(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize, bytes: ?[*]const u8, len: usize, out_ticket: ?*u64) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    const b = core.bytesOf(bytes, len) orelse return core.fail(rt, .invalid_argument, "null envelope with length {d}", .{len});
    const res = io.reserveTicket(c, .raw) catch return oom(rt);
    const t = c.store.beginSave(s, b) catch |e| {
        io.abandonTicket(c, res);
        return failErr(rt, "begin save", e);
    };
    return io.ticketOut(c, res, t, out);
}

/// Ticketed `gk_save_read`. Read the outcome with `gk_save_load_result` (not `gk_io_result_read`, whose bytes carry
/// a two-byte header). `pending` (synchronously, no ticket) when the slot has an operation in flight.
pub export fn gk_save_begin_load(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize, out_ticket: ?*u64) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    const res = io.reserveTicket(c, .save_load) catch return oom(rt);
    const t = c.store.beginLoad(s) catch |e| {
        io.abandonTicket(c, res);
        return failErr(rt, "begin load", e);
    };
    return io.ticketOut(c, res, t, out);
}

/// Ticketed `gk_save_delete`. The ticket result is empty; a slot with no files fails it with `not_found`. `pending`
/// (synchronously, no ticket) when the slot has an operation in flight.
pub export fn gk_save_begin_delete(rt: ?*gk_runtime, slot: ?[*]const u8, slot_len: usize, out_ticket: ?*u64) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const out = out_ticket orelse return core.nullArg(rt, "out_ticket");
    const s = slotOf(rt, slot, slot_len) orelse return .invalid_argument;
    const res = io.reserveTicket(c, .raw) catch return oom(rt);
    const t = c.store.beginDelete(s) catch |e| {
        io.abandonTicket(c, res);
        return failErr(rt, "begin delete", e);
    };
    return io.ticketOut(c, res, t, out);
}

/// Reads the result of a `gk_save_begin_load` ticket: like `gk_save_read`, but the bytes stay in the ticket, so it
/// can be called again (for example with a larger buffer) until `gk_io_release`. `pending` while the job runs, or the
/// job's failure status (`not_found`, `corrupt_data`, ...). `invalid_argument` when `ticket` is not a save load
/// ticket (read it with `gk_io_result_read` instead).
pub export fn gk_save_load_result(rt: ?*gk_runtime, ticket: u64, buf: ?[*]u8, buf_len: usize, out_info: ?*gk_save_info) gk_status {
    const c = io.ctxOf(rt) orelse return core.fail(rt, .unsupported, "runtime has no I/O", .{});
    const info = out_info orelse return core.nullArg(rt, "out_info");
    switch (io.resultOf(c, ticket, .save_load)) {
        .status => |st| {
            if (st == .invalid_argument) return core.fail(rt, st, "ticket is not a save load", .{});
            return st;
        },
        .bytes => |raw| {
            // The load job always frames its result as [source][quarantined] + envelope.
            if (raw.len < 2) return core.fail(rt, .internal, "malformed save load result", .{});
            const source = std.enums.fromInt(gk_save_source, raw[0] & 0x0f) orelse return core.fail(rt, .internal, "malformed save load result", .{});
            const envelope = raw[2..];
            core.copyOut(envelope, buf, buf_len);
            info.* = .{ .source = source, .quarantined = raw[1], .size = envelope.len };
            return .ok;
        },
    }
}

fn testEnvelope(gpa: std.mem.Allocator, n: u32) ![]u8 {
    const Counter = gk_save.Module(struct { n: u32 = 0 }, .{ .id = "counter", .version = 1 });
    var doc = gk_save.Doc.init(gpa);
    defer doc.deinit();
    try doc.put(Counter, .{ .n = n });
    return doc.write(gpa);
}

test "blocking and ticketed save round trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try io.testRuntime(&tmp);
    defer core.gk_runtime_destroy(rt);
    const env = try testEnvelope(std.testing.allocator, 7);
    defer std.testing.allocator.free(env);

    try std.testing.expectEqual(gk_status.ok, gk_save_write(rt, "slot1", 5, env.ptr, env.len));
    var info: gk_save_info = undefined;
    var buf: [4096]u8 = undefined;
    try std.testing.expectEqual(gk_status.ok, gk_save_read(rt, "slot1", 5, &buf, buf.len, &info));
    try std.testing.expectEqual(@as(u64, env.len), info.size);
    try std.testing.expectEqual(gk_save_source.primary, info.source);
    try std.testing.expectEqualSlices(u8, env, buf[0..env.len]);
    try std.testing.expectEqual(gk_status.not_found, gk_save_read(rt, "nope", 4, &buf, buf.len, &info));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_write(rt, "../x", 4, env.ptr, env.len));
    try std.testing.expectEqual(gk_status.corrupt_data, gk_save_write(rt, "bad", 3, "not json", 8));

    var t: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_save_begin_write(rt, "slot2", 5, env.ptr, env.len, &t));
    try io.waitDone(rt, t); // the slot is free again once the ticket stops polling pending
    try std.testing.expectEqual(gk_status.ok, io.gk_io_release(rt, t));
    try std.testing.expectEqual(gk_status.ok, gk_save_begin_load(rt, "slot2", 5, &t));
    try io.waitDone(rt, t);
    @memset(&buf, 0);
    try std.testing.expectEqual(gk_status.ok, gk_save_load_result(rt, t, &buf, buf.len, &info));
    try std.testing.expectEqualSlices(u8, env, buf[0..env.len]);
    try std.testing.expectEqual(gk_status.ok, gk_save_load_result(rt, t, null, 0, &info));
    try std.testing.expectEqual(@as(u64, env.len), info.size);
    // A load ticket is not a raw ticket, and a raw ticket is not a load.
    var total: usize = 0;
    try std.testing.expectEqual(gk_status.invalid_argument, io.gk_io_result_read(rt, t, &buf, buf.len, &total));
    try std.testing.expectEqual(gk_status.ok, gk_save_load_result(rt, t, &buf, 0, &info));
    try std.testing.expectEqual(gk_status.ok, io.gk_io_release(rt, t));

    try std.testing.expectEqual(gk_status.ok, gk_save_begin_delete(rt, "slot2", 5, &t));
    try io.waitDone(rt, t);
    try std.testing.expectEqual(gk_status.ok, io.gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_load_result(rt, t, &buf, buf.len, &info));
    try std.testing.expectEqual(gk_status.ok, io.gk_io_release(rt, t));
    try std.testing.expectEqual(gk_status.ok, gk_save_delete(rt, "slot1", 5));
    try std.testing.expectEqual(gk_status.not_found, gk_save_delete(rt, "slot1", 5));
}

fn liveTickets(rt: *gk_runtime) usize {
    var n: usize = 0;
    for (core.runtimeOf(rt).?.handles.items) |slot| {
        if (slot.kind == .ticket) n += 1;
    }
    return n;
}

test "a busy slot refuses every call with pending, creates no ticket and frees on release" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try io.testRuntime(&tmp);
    defer core.gk_runtime_destroy(rt);
    const env = try testEnvelope(std.testing.allocator, 3);
    defer std.testing.allocator.free(env);
    try std.testing.expectEqual(gk_status.ok, gk_save_write(rt, "busy", 4, env.ptr, env.len));

    // Hold the slot directly (as a job in flight would): deterministic, no timing involved.
    const c = io.ctxOf(rt).?;
    try c.store.acquire("busy");
    var info: gk_save_info = undefined;
    var buf: [64]u8 = undefined;
    var t: u64 = 0xdead;
    try std.testing.expectEqual(gk_status.pending, gk_save_write(rt, "busy", 4, env.ptr, env.len));
    try std.testing.expectEqual(gk_status.pending, gk_save_read(rt, "busy", 4, &buf, buf.len, &info));
    try std.testing.expectEqual(gk_status.pending, gk_save_delete(rt, "busy", 4));
    try std.testing.expectEqual(gk_status.pending, gk_save_begin_write(rt, "busy", 4, env.ptr, env.len, &t));
    try std.testing.expectEqual(gk_status.pending, gk_save_begin_load(rt, "busy", 4, &t));
    try std.testing.expectEqual(gk_status.pending, gk_save_begin_delete(rt, "busy", 4, &t));
    try std.testing.expectEqual(@as(u64, 0xdead), t); // never written
    try std.testing.expectEqual(@as(usize, 0), liveTickets(rt)); // no ticket was left behind
    c.store.release("busy");

    // Free again: a ticketed delete runs to a final status that is never `pending`.
    try std.testing.expectEqual(gk_status.ok, gk_save_begin_delete(rt, "busy", 4, &t));
    try io.waitDone(rt, t);
    try std.testing.expectEqual(gk_status.ok, io.gk_io_poll(rt, t));
    try std.testing.expectEqual(gk_status.ok, io.gk_io_release(rt, t));

    // Null out pointers are refused before anything starts.
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_begin_delete(rt, "busy", 4, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_begin_load(rt, "busy", 4, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_begin_write(rt, "busy", 4, env.ptr, env.len, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_read(rt, "busy", 4, &buf, buf.len, null));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_save_load_result(rt, 1, &buf, buf.len, null));
    try std.testing.expectEqual(gk_status.ok, gk_save_write(rt, "busy", 4, env.ptr, env.len)); // slot not left busy
}

test "destroying a runtime with tickets in flight and unread results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rt = try io.testRuntime(&tmp);
    const env = try testEnvelope(std.testing.allocator, 1);
    defer std.testing.allocator.free(env);
    var t: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_save_begin_write(rt, "a", 1, env.ptr, env.len, &t));
    var t2: u64 = 0;
    try std.testing.expectEqual(gk_status.ok, gk_save_begin_write(rt, "b", 1, env.ptr, env.len, &t2));
    try io.waitDone(rt, t2); // settled, never released
    core.gk_runtime_destroy(rt);
}

pub const meta = struct {
    pub const params = .{
        .gk_save_write = .{"rt", "slot", "slot_len", "bytes", "len"},
        .gk_save_read = .{"rt", "slot", "slot_len", "buf", "buf_len", "out_info"},
        .gk_save_delete = .{"rt", "slot", "slot_len"},
        .gk_save_begin_write = .{"rt", "slot", "slot_len", "bytes", "len", "out_ticket"},
        .gk_save_begin_load = .{"rt", "slot", "slot_len", "out_ticket"},
        .gk_save_begin_delete = .{"rt", "slot", "slot_len", "out_ticket"},
        .gk_save_load_result = .{"rt", "ticket", "buf", "buf_len", "out_info"},
    };
    pub const docs = .{
        .gk_save_write = "Blocking. Writes the envelope `bytes` to `slot` (rotating the previous file to `.bak`). `corrupt_data` or `version_mismatch` when the envelope does not validate; nothing on disk changes then. `pending` when the slot has an operation in flight.",
        .gk_save_read = "Blocking. Loads `slot`, falling back to the backup when the primary is corrupt (quarantining what it skips). Copies at most `buf_len` bytes; `out_info.size` is the full length. `not_found` when the slot was never saved, `corrupt_data` when every file was corrupt, `pending` when the slot has an operation in flight.",
        .gk_save_delete = "Blocking. Removes the slot's primary and backup files (quarantined files stay). `not_found` if neither existed, `pending` when the slot has an operation in flight.",
        .gk_save_begin_write = "Ticketed `gk_save_write`; the envelope is copied before this returns. The ticket result is empty. `pending` (synchronously, no ticket) when the slot has an operation in flight.",
        .gk_save_begin_load = "Ticketed `gk_save_read`. Read the outcome with `gk_save_load_result` (not `gk_io_result_read`, whose bytes carry a two-byte header). `pending` (synchronously, no ticket) when the slot has an operation in flight.",
        .gk_save_begin_delete = "Ticketed `gk_save_delete`. The ticket result is empty; a slot with no files fails it with `not_found`. `pending` (synchronously, no ticket) when the slot has an operation in flight.",
        .gk_save_load_result = "Reads the result of a `gk_save_begin_load` ticket: like `gk_save_read`, but the bytes stay in the ticket, so it can be called again (for example with a larger buffer) until `gk_io_release`. `pending` while the job runs, or the job's failure status (`not_found`, `corrupt_data`, ...). `invalid_argument` when `ticket` is not a save load ticket (read it with `gk_io_result_read` instead).",
    };
};
