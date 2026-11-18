//! Config exports: blob validation and peeking, a schema-free registry over raw blobs, and the LiveApply protocol.
//!
//! Typed tables stay in the game (their schemas are Zig types); what the host can do without them is verify a
//! baked blob's header and content hash, read its schema id and content version, keep the set of loaded blobs under
//! stable names, fingerprint them (the aggregate version a replay stamps), and run hot reload decisions. The
//! registry here validates at header level (magic, sizes, content hash) only: a blob whose rows do not match the
//! game's schema is caught when the game loads it through its own typed registry.
//!
//! Ownership: the registry copies every blob it is given; the host's buffers are never retained. The registry is a
//! `u64` handle (see core.zig): `gk_config_registry_create(rt, out_handle)`, `rt` first on every call, `stale_handle`
//! for a destroyed, wrong-kind or foreign handle.

const std = @import("std");
const gk_config = @import("gk_config");
const foundation = @import("gk_foundation");
const core = @import("core.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;
const blob = gk_config.blob;

pub const gk_config_kind = enum(u32) {
    /// A baked table blob (`GKCB`).
    table = 1,
    /// A baked constants blob (`GKCN`).
    constants = 2,
};

pub const gk_config_info = extern struct {
    kind: gk_config_kind,
    reserved: u32,
    /// Schema (or constants shape) id: the identity the game's typed schema must match.
    schema_id: u64,
    /// Content version: the XXH3-64 content hash. Changes whenever the data changes.
    content_version: u64,
};

fn isConstants(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], &gk_config.constants.magic);
}

/// Header-level check shared by `gk_config_validate` and the registry: magic, sizes and the content hash. `bytes`
/// must be 8-byte aligned (constants blobs read integers in place).
fn validateBlob(bytes: []const u8, detail: *foundation.ErrorDetail) gk_config.LoadError!void {
    if (isConstants(bytes)) return gk_config.constants.validate(bytes, detail);
    const h = blob.parseHeader(bytes) catch |e| {
        detail.set("bad config blob header ({s})", .{@errorName(e)});
        return e;
    };
    if (blob.contentHash(bytes) != h.content_hash) {
        detail.set("config content hash mismatch", .{});
        return error.CorruptData;
    }
}

fn bytesArg(rt: ?*gk_runtime, ptr: ?[*]const u8, len: usize) ?[]const u8 {
    return core.bytesOf(ptr, len) orelse {
        _ = core.fail(rt, .invalid_argument, "null buffer with length {d}", .{len});
        return null;
    };
}

/// Checks a blob's header, sizes and content hash (any alignment). `corrupt_data`, `version_mismatch` or
/// `invalid_argument` with the reason in `gk_last_error`. Does not know the game's schema.
pub export fn gk_config_validate(rt: ?*gk_runtime, bytes: ?[*]const u8, len: usize) gk_status {
    const b = bytesArg(rt, bytes, len) orelse return .invalid_argument;
    const r = core.runtimeOf(rt);
    const alloc = if (r) |x| x.allocator else core.default_allocator;
    const copy = alloc.alignedAlloc(u8, .@"8", b.len) catch return core.fail(rt, .out_of_memory, "out of memory", .{});
    defer alloc.free(copy);
    @memcpy(copy, b);
    var scratch: foundation.ErrorDetail = .{};
    const detail = if (r) |x| &x.detail else &scratch;
    validateBlob(copy, detail) catch |e| return foundation.fromError(e);
    return .ok;
}

/// Reads the identity of a table or constants blob from its header without hashing the content (see
/// `gk_config_validate` for that). `corrupt_data` when it is neither.
pub export fn gk_config_peek(rt: ?*gk_runtime, bytes: ?[*]const u8, len: usize, out: ?*gk_config_info) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = bytesArg(rt, bytes, len) orelse return .invalid_argument;
    const info = gk_config.registry.peekAny(b) catch return core.fail(rt, .corrupt_data, "not a config blob", .{});
    out_p.* = .{
        .kind = if (isConstants(b)) .constants else .table,
        .reserved = 0,
        .schema_id = info.schema_id,
        .content_version = info.content_hash,
    };
    return .ok;
}

/// A set of named raw blobs. Not thread-safe. A `u64` handle.
const Reg = struct {
    allocator: std.mem.Allocator,
    reg: gk_config.ConfigRegistry,
};

fn regOf(rt: ?*gk_runtime, h: u64) ?*Reg {
    return core.handleGet(Reg, rt, .config_registry, h);
}

fn destroyReg(a: std.mem.Allocator, p: *anyopaque) void {
    const r: *Reg = @ptrCast(@alignCast(p));
    r.reg.deinit();
    a.destroy(r);
}

/// `out_handle` is 0 on failure (out of memory, or a null `rt`).
pub export fn gk_config_registry_create(rt: ?*gk_runtime, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const h = r.allocator.create(Reg) catch return core.oom(rt);
    h.* = .{ .allocator = r.allocator, .reg = gk_config.ConfigRegistry.init(r.allocator) };
    return core.handlePublish(r, rt, .config_registry, h, destroyReg, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_config_registry_destroy(rt: ?*gk_runtime, reg: u64) gk_status {
    return core.handleDestroy(rt, .config_registry, reg);
}

/// Validates (header level) and stores a copy of the blob under `name`. `already_exists` for a taken name.
pub export fn gk_config_register(rt: ?*gk_runtime, reg: u64, name: ?[*]const u8, name_len: usize, bytes: ?[*]const u8, len: usize) gk_status {
    const g = regOf(rt, reg) orelse return .stale_handle;
    const n = bytesArg(rt, name, name_len) orelse return .invalid_argument;
    const b = bytesArg(rt, bytes, len) orelse return .invalid_argument;
    var scratch: foundation.ErrorDetail = .{};
    const detail = if (core.runtimeOf(rt)) |r| &r.detail else &scratch;
    g.reg.registerRaw(n, b, validateBlob, detail) catch |e| return foundation.fromError(e);
    return .ok;
}

pub const gk_config_reload_result = enum(u32) {
    /// Bytes replaced, version bumped.
    applied = 0,
    /// The registry is suspended: the candidate was validated and is held until `gk_config_resume`.
    deferred = 1,
    /// Same content version as the current blob; nothing changed.
    unchanged = 2,
};

/// Validates `bytes` and replaces the blob registered as `name` (or holds it while suspended). The registry is
/// untouched on any error: `not_found`, `corrupt_data`, `version_mismatch`.
pub export fn gk_config_reload(rt: ?*gk_runtime, reg: u64, name: ?[*]const u8, name_len: usize, bytes: ?[*]const u8, len: usize, out: ?*gk_config_reload_result) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const n = bytesArg(rt, name, name_len) orelse return .invalid_argument;
    const b = bytesArg(rt, bytes, len) orelse return .invalid_argument;
    var scratch: foundation.ErrorDetail = .{};
    const detail = if (core.runtimeOf(rt)) |r| &r.detail else &scratch;
    const res = g.reg.reload(n, b, detail) catch |e| return foundation.fromError(e);
    out_p.* = @enumFromInt(@backingInt(res));
    return .ok;
}

/// Content version of the blob registered as `name`. `not_found` for an unknown name.
pub export fn gk_config_version(rt: ?*gk_runtime, reg: u64, name: ?[*]const u8, name_len: usize, out: ?*u64) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const n = core.strOf(name, name_len) orelse return .invalid_argument;
    out_p.* = g.reg.version(n) orelse return .not_found;
    return .ok;
}

/// Number of applied reloads of `name` since it was registered.
pub export fn gk_config_generation(rt: ?*gk_runtime, reg: u64, name: ?[*]const u8, name_len: usize, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const n = core.strOf(name, name_len) orelse return .invalid_argument;
    out_p.* = g.reg.generation(n) orelse return .not_found;
    return .ok;
}

/// Order-independent fingerprint of every registered blob (replays stamp it). 0 for an empty registry.
pub export fn gk_config_aggregate_version(rt: ?*gk_runtime, reg: u64, out: ?*u64) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    out_p.* = g.reg.aggregateVersion();
    return .ok;
}

/// Copies the registered blob into `buf` (at most `len` bytes; a null `buf` counts as length 0) and stores its full
/// size in `out_total`.
pub export fn gk_config_read(rt: ?*gk_runtime, reg: u64, name: ?[*]const u8, name_len: usize, buf: ?[*]u8, len: usize, out_total: ?*usize) gk_status {
    const out_total_p = out_total orelse return core.nullArg(rt, "out_total");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const n = core.strOf(name, name_len) orelse return .invalid_argument;
    const b = g.reg.blobBytes(n) orelse return .not_found;
    core.copyOut(b, buf, len);
    out_total_p.* = b.len;
    return .ok;
}

/// While suspended, reloads are validated and held instead of applied.
pub export fn gk_config_suspend(rt: ?*gk_runtime, reg: u64) gk_status {
    const g = regOf(rt, reg) orelse return .stale_handle;
    g.reg.suspendReloads();
    return .ok;
}

/// Lifts the suspension and applies every held reload.
pub export fn gk_config_resume(rt: ?*gk_runtime, reg: u64) gk_status {
    const g = regOf(rt, reg) orelse return .stale_handle;
    g.reg.resumeReloads();
    return .ok;
}

// ---- LiveApply ----------------------------------------------------------------------------------------------------

/// A parsed frame. The id is a slice of the line that was parsed, given as an offset so the struct carries no
/// pointer.
pub const gk_live_frame = extern struct {
    id_offset: u32,
    id_len: u32,
    sha256: [32]u8,
};

/// The outcome of a LiveApply decision. Only ever produced by GabKit; the host passes it back as a plain `u32`
/// (`gk_live_reply`), where an unknown value is `invalid_argument`.
pub const gk_live_decision = enum(u32) {
    ack = 0,
    reject_suspended = 1,
    reject_unknown_id = 2,
    reject_hash_mismatch = 3,
    reject_schema_mismatch = 4,
    reject_invalid_blob = 5,
};

pub const live_max_frame = gk_config.live_apply.max_frame;

fn decisionOf(d: gk_config.live_apply.Decision) gk_live_decision {
    return switch (d) {
        .ack => .ack,
        .reject => |r| switch (r) {
            .suspended => .reject_suspended,
            .unknown_id => .reject_unknown_id,
            .hash_mismatch => .reject_hash_mismatch,
            .schema_mismatch => .reject_schema_mismatch,
            .invalid_blob => .reject_invalid_blob,
        },
    };
}

fn toDecision(d: gk_live_decision) gk_config.live_apply.Decision {
    return switch (d) {
        .ack => .ack,
        .reject_suspended => .{ .reject = .suspended },
        .reject_unknown_id => .{ .reject = .unknown_id },
        .reject_hash_mismatch => .{ .reject = .hash_mismatch },
        .reject_schema_mismatch => .{ .reject = .schema_mismatch },
        .reject_invalid_blob => .{ .reject = .invalid_blob },
    };
}

/// Frame framing for a receive buffer: `ok` with the bytes of the first complete frame (through its newline) in
/// `out_len`, `pending` when more input is needed, `capacity_exceeded` when the frame is longer than 1024 bytes
/// (drop the connection).
pub export fn gk_live_frame_end(buf: ?[*]const u8, len: usize, out_len: ?*usize) gk_status {
    const out_len_p = out_len orelse return core.nullArg(null, "out_len");
    const b = core.bytesOf(buf, len) orelse return .invalid_argument;
    const end = gk_config.live_apply.frameEnd(b) catch return .capacity_exceeded;
    out_len_p.* = end orelse return .pending;
    return .ok;
}

/// Parses `<id>\t<sha256 hex>\n` (the newline is optional). `invalid_argument` for a malformed frame.
pub export fn gk_live_parse_frame(rt: ?*gk_runtime, line: ?[*]const u8, len: usize, out: ?*gk_live_frame) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = bytesArg(rt, line, len) orelse return .invalid_argument;
    const f = gk_config.live_apply.parseFrame(b) catch |e| return core.fail(rt, foundation.fromError(e), "bad LiveApply frame: {s}", .{@errorName(e)});
    out_p.* = .{ .id_offset = @intCast(@intFromPtr(f.id.ptr) - @intFromPtr(b.ptr)), .id_len = @intCast(f.id.len), .sha256 = f.sha256 };
    return .ok;
}

/// Writes a frame for `id` and `sha256` (a pointer to 32 bytes) into `buf`; `out_len` is its length. `capacity_exceeded`
/// when it does not fit, with `out_len` set to the length the frame needs (the snprintf convention; a frame above 1024
/// bytes never fits anywhere); `invalid_argument` for an empty id or one containing tab or newline.
pub export fn gk_live_encode_frame(rt: ?*gk_runtime, id: ?[*]const u8, id_len: usize, sha256: ?[*]const u8, buf: ?[*]u8, len: usize, out_len: ?*usize) gk_status {
    const sha256_p = sha256 orelse return core.nullArg(rt, "sha256");
    const out_len_p = out_len orelse return core.nullArg(rt, "out_len");
    const i = bytesArg(rt, id, id_len) orelse return .invalid_argument;
    const frame = gk_config.live_apply.encodeFrame(core.outBytes(buf, len), i, sha256_p[0..32].*) catch |e| {
        if (e == error.CapacityExceeded) out_len_p.* = i.len + 1 + 64 + 1;
        return core.fail(rt, foundation.fromError(e), "cannot encode frame: {s}", .{@errorName(e)});
    };
    out_len_p.* = frame.len;
    return .ok;
}

/// SHA-256 of a candidate blob (the hash a frame carries), written to `out` (32 bytes).
pub export fn gk_live_sha256(rt: ?*gk_runtime, bytes: ?[*]const u8, len: usize, out: ?[*]u8) gk_status {
    const dst = out orelse return core.fail(rt, .invalid_argument, "null output buffer", .{});
    const b = bytesArg(rt, bytes, len) orelse return .invalid_argument;
    dst[0..32].* = gk_config.live_apply.hashBytes(b);
    return .ok;
}

fn frameOf(id: ?[*]const u8, id_len: usize, sha256: [*]const u8) ?gk_config.live_apply.Frame {
    const i = core.strOf(id, id_len) orelse return null;
    return .{ .id = i, .sha256 = sha256[0..32].* };
}

/// Decides whether a candidate blob would be accepted, changing nothing: registry not suspended, id known,
/// candidate hash equal to the frame's, candidate schema equal to the registered one. The decision is stored in
/// `out`.
pub export fn gk_live_evaluate(rt: ?*gk_runtime, reg: u64, id: ?[*]const u8, id_len: usize, sha256: ?[*]const u8, candidate: ?[*]const u8, len: usize, out: ?*gk_live_decision) gk_status {
    const sha256_p = sha256 orelse return core.nullArg(rt, "sha256");
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const f = frameOf(id, id_len, sha256_p) orelse return core.fail(rt, .invalid_argument, "null id with length {d}", .{id_len});
    const c = bytesArg(rt, candidate, len) orelse return .invalid_argument;
    out_p.* = decisionOf(gk_config.live_apply.evaluate(&g.reg, f, c));
    return .ok;
}

/// `gk_live_evaluate`, then reloads the entry on `ack`. A candidate that fails validation is
/// `reject_invalid_blob` with the reason in `gk_last_error`, and the registry is untouched.
pub export fn gk_live_apply(rt: ?*gk_runtime, reg: u64, id: ?[*]const u8, id_len: usize, sha256: ?[*]const u8, candidate: ?[*]const u8, len: usize, out: ?*gk_live_decision) gk_status {
    const sha256_p = sha256 orelse return core.nullArg(rt, "sha256");
    const out_p = out orelse return core.nullArg(rt, "out");
    const g = regOf(rt, reg) orelse return .stale_handle;
    const f = frameOf(id, id_len, sha256_p) orelse return core.fail(rt, .invalid_argument, "null id with length {d}", .{id_len});
    const c = bytesArg(rt, candidate, len) orelse return .invalid_argument;
    var scratch: foundation.ErrorDetail = .{};
    const detail = if (core.runtimeOf(rt)) |r| &r.detail else &scratch;
    out_p.* = decisionOf(gk_config.live_apply.apply(&g.reg, f, c, detail));
    return .ok;
}

/// Writes the wire reply for a `gk_live_decision` value (`ack\n` or `reject\t<reason>\n`, UTF-8, no NUL) as far as it
/// fits (a null `buf` counts as length 0) and stores its full length in `out_len`. `decision` is a plain `u32`;
/// a value that is not a `gk_live_decision` is `invalid_argument`.
pub export fn gk_live_reply(rt: ?*gk_runtime, decision: u32, buf: ?[*]u8, len: usize, out_len: ?*usize) gk_status {
    const out_len_p = out_len orelse return core.nullArg(rt, "out_len");
    const d = std.enums.fromInt(gk_live_decision, decision) orelse return core.fail(rt, .invalid_argument, "unknown LiveApply decision {d}", .{decision});
    var tmp: [64]u8 = undefined;
    const text = gk_config.live_apply.encodeReply(&tmp, toDecision(d)) catch return core.fail(rt, .internal, "cannot encode reply", .{});
    core.copyOut(text, buf, len);
    out_len_p.* = text.len;
    return .ok;
}

// ---- tests --------------------------------------------------------------------------------------------------------

fn testBlob(gpa: std.mem.Allocator, payload: []const u8, schema_id: u64) ![]align(8) u8 {
    // Smallest valid table blob: header only, zero tables, empty pool.
    const out = try gpa.alignedAlloc(u8, .@"8", blob.header_size);
    @memset(out, 0);
    @memcpy(out[0..4], &blob.magic);
    std.mem.writeInt(u16, out[4..6], blob.format_version, .little);
    std.mem.writeInt(u16, out[6..8], blob.header_size, .little);
    blob.wr64(out, 16, schema_id);
    blob.wr32(out, 24, blob.header_size);
    blob.wr32(out, 32, blob.header_size);
    blob.wr32(out, 36, blob.header_size);
    _ = payload;
    blob.wr64(out, 8, blob.contentHash(out));
    return out;
}

test "validate, peek and corrupt blobs" {
    const a = std.testing.allocator;
    const b = try testBlob(a, "", 42);
    defer a.free(b);
    try std.testing.expectEqual(gk_status.ok, gk_config_validate(null, b.ptr, b.len));
    var info: gk_config_info = undefined;
    try std.testing.expectEqual(gk_status.ok, gk_config_peek(null, b.ptr, b.len, &info));
    try std.testing.expectEqual(gk_config_kind.table, info.kind);
    try std.testing.expectEqual(@as(u64, 42), info.schema_id);
    try std.testing.expectEqual(blob.contentHash(b), info.content_version);

    b[20] ^= 1; // schema id is covered by the hash
    try std.testing.expectEqual(gk_status.corrupt_data, gk_config_validate(null, b.ptr, b.len));
    try std.testing.expectEqual(gk_status.corrupt_data, gk_config_validate(null, "junk", 4));
    try std.testing.expectEqual(gk_status.corrupt_data, gk_config_peek(null, "junk", 4, &info));
}

fn expectOk(st: gk_status) !void {
    try std.testing.expectEqual(gk_status.ok, st);
}

test "registry, aggregate version and LiveApply" {
    const a = std.testing.allocator;
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    const v1 = try testBlob(a, "", 7);
    defer a.free(v1);
    // A candidate of another schema id: same shape, so it validates but must be rejected by LiveApply.
    const other = try testBlob(a, "", 8);
    defer a.free(other);

    var reg: u64 = 0;
    try expectOk(gk_config_registry_create(rt, &reg));
    var agg: u64 = 99;
    try expectOk(gk_config_aggregate_version(rt, reg, &agg));
    try std.testing.expectEqual(@as(u64, 0), agg);
    try expectOk(gk_config_register(rt, reg, "units", 5, v1.ptr, v1.len));
    try std.testing.expectEqual(gk_status.already_exists, gk_config_register(rt, reg, "units", 5, v1.ptr, v1.len));
    var ver: u64 = 0;
    try expectOk(gk_config_version(rt, reg, "units", 5, &ver));
    try std.testing.expectEqual(blob.contentHash(v1), ver);
    try std.testing.expectEqual(gk_status.not_found, gk_config_version(rt, reg, "zzz", 3, &ver));
    try expectOk(gk_config_aggregate_version(rt, reg, &agg));
    try std.testing.expect(agg != 0);
    var total: usize = 0;
    try expectOk(gk_config_read(rt, reg, "units", 5, null, 4096, &total));
    try std.testing.expectEqual(v1.len, total);

    // LiveApply: a candidate with another schema id is rejected, the same blob is a no-op ack.
    var d: gk_live_decision = undefined;
    var h: [32]u8 = undefined;
    try expectOk(gk_live_sha256(rt, other.ptr, other.len, &h));
    try expectOk(gk_live_evaluate(rt, reg, "units", 5, &h, other.ptr, other.len, &d));
    try std.testing.expectEqual(gk_live_decision.reject_schema_mismatch, d);
    try expectOk(gk_live_evaluate(rt, reg, "nope", 4, &h, other.ptr, other.len, &d));
    try std.testing.expectEqual(gk_live_decision.reject_unknown_id, d);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_live_evaluate(rt, reg, "units", 5, &h, null, 3, &d));
    var h1: [32]u8 = undefined;
    try expectOk(gk_live_sha256(rt, v1.ptr, v1.len, &h1));
    try expectOk(gk_live_evaluate(rt, reg, "units", 5, &h, v1.ptr, v1.len, &d));
    try std.testing.expectEqual(gk_live_decision.reject_hash_mismatch, d);
    try expectOk(gk_live_apply(rt, reg, "units", 5, &h1, v1.ptr, v1.len, &d));
    try std.testing.expectEqual(gk_live_decision.ack, d);
    try expectOk(gk_config_suspend(rt, reg));
    try expectOk(gk_live_evaluate(rt, reg, "units", 5, &h1, v1.ptr, v1.len, &d));
    try std.testing.expectEqual(gk_live_decision.reject_suspended, d);
    try expectOk(gk_config_resume(rt, reg));

    var frame_buf: [128]u8 = undefined;
    var n: usize = 0;
    try expectOk(gk_live_encode_frame(rt, "units", 5, &h1, &frame_buf, frame_buf.len, &n));
    // Too small: `out_len` says how much room the frame needs, like snprintf.
    var need: usize = 0;
    try std.testing.expectEqual(gk_status.capacity_exceeded, gk_live_encode_frame(rt, "units", 5, &h1, &frame_buf, 10, &need));
    try std.testing.expectEqual(n, need);
    try std.testing.expectEqual(gk_status.capacity_exceeded, gk_live_encode_frame(rt, "units", 5, &h1, null, 0, &need));
    try std.testing.expectEqual(n, need);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_live_encode_frame(rt, "units", 5, null, &frame_buf, frame_buf.len, &need));
    var end: usize = 0;
    try expectOk(gk_live_frame_end(&frame_buf, n, &end));
    try std.testing.expectEqual(n, end);
    try std.testing.expectEqual(gk_status.pending, gk_live_frame_end(&frame_buf, n - 1, &end));
    var f: gk_live_frame = undefined;
    try expectOk(gk_live_parse_frame(rt, &frame_buf, n, &f));
    try std.testing.expectEqualStrings("units", frame_buf[f.id_offset..][0..f.id_len]);
    try std.testing.expectEqualSlices(u8, &h1, &f.sha256);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_live_parse_frame(rt, "units\tzz\n", 9, &f));

    var reply: [32]u8 = undefined;
    var rn: usize = 0;
    try expectOk(gk_live_reply(rt, @intFromEnum(gk_live_decision.reject_hash_mismatch), &reply, reply.len, &rn));
    try std.testing.expectEqualStrings("reject\thash_mismatch\n", reply[0..rn]);
    try expectOk(gk_live_reply(rt, @intFromEnum(gk_live_decision.ack), null, 64, &rn));
    try std.testing.expectEqual(@as(usize, 4), rn);
    // An unknown decision from the host is refused, never reinterpreted.
    try std.testing.expectEqual(gk_status.invalid_argument, gk_live_reply(rt, 6, &reply, reply.len, &rn));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_live_reply(rt, 0xFFFF_FFFF, &reply, reply.len, &rn));

    try expectOk(gk_config_registry_destroy(rt, reg));
    try std.testing.expectEqual(gk_status.stale_handle, gk_config_registry_destroy(rt, reg));
    try std.testing.expectEqual(gk_status.stale_handle, gk_config_version(rt, reg, "units", 5, &ver));
}

pub const meta = struct {
    pub const params = .{
        .gk_config_validate = .{"rt", "bytes", "len"},
        .gk_config_peek = .{"rt", "bytes", "len", "out"},
        .gk_config_registry_create = .{"rt", "out_handle"},
        .gk_config_registry_destroy = .{"rt", "reg"},
        .gk_config_register = .{"rt", "reg", "name", "name_len", "bytes", "len"},
        .gk_config_reload = .{"rt", "reg", "name", "name_len", "bytes", "len", "out"},
        .gk_config_version = .{"rt", "reg", "name", "name_len", "out"},
        .gk_config_generation = .{"rt", "reg", "name", "name_len", "out"},
        .gk_config_aggregate_version = .{"rt", "reg", "out"},
        .gk_config_read = .{"rt", "reg", "name", "name_len", "buf", "len", "out_total"},
        .gk_config_suspend = .{"rt", "reg"},
        .gk_config_resume = .{"rt", "reg"},
        .gk_live_frame_end = .{"buf", "len", "out_len"},
        .gk_live_parse_frame = .{"rt", "line", "len", "out"},
        .gk_live_encode_frame = .{"rt", "id", "id_len", "sha256", "buf", "len", "out_len"},
        .gk_live_sha256 = .{"rt", "bytes", "len", "out"},
        .gk_live_evaluate = .{"rt", "reg", "id", "id_len", "sha256", "candidate", "len", "out"},
        .gk_live_apply = .{"rt", "reg", "id", "id_len", "sha256", "candidate", "len", "out"},
        .gk_live_reply = .{"rt", "decision", "buf", "len", "out_len"},
    };
    pub const docs = .{
        .gk_config_validate = "Checks a blob's header, sizes and content hash (any alignment). `corrupt_data`, `version_mismatch` or `invalid_argument` with the reason in `gk_last_error`. Does not know the game's schema.",
        .gk_config_peek = "Reads the identity of a table or constants blob from its header without hashing the content (see `gk_config_validate` for that). `corrupt_data` when it is neither.",
        .gk_config_registry_create = "`out_handle` is 0 on failure (out of memory, or a null `rt`).",
        .gk_config_registry_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_config_register = "Validates (header level) and stores a copy of the blob under `name`. `already_exists` for a taken name.",
        .gk_config_reload = "Validates `bytes` and replaces the blob registered as `name` (or holds it while suspended). The registry is untouched on any error: `not_found`, `corrupt_data`, `version_mismatch`.",
        .gk_config_version = "Content version of the blob registered as `name`. `not_found` for an unknown name.",
        .gk_config_generation = "Number of applied reloads of `name` since it was registered.",
        .gk_config_aggregate_version = "Order-independent fingerprint of every registered blob (replays stamp it). 0 for an empty registry.",
        .gk_config_read = "Copies the registered blob into `buf` (at most `len` bytes; a null `buf` counts as length 0) and stores its full size in `out_total`.",
        .gk_config_suspend = "While suspended, reloads are validated and held instead of applied.",
        .gk_config_resume = "Lifts the suspension and applies every held reload.",
        .gk_live_frame_end = "Frame framing for a receive buffer: `ok` with the bytes of the first complete frame (through its newline) in `out_len`, `pending` when more input is needed, `capacity_exceeded` when the frame is longer than 1024 bytes (drop the connection).",
        .gk_live_parse_frame = "Parses `<id>\\t<sha256 hex>\\n` (the newline is optional). `invalid_argument` for a malformed frame.",
        .gk_live_encode_frame = "Writes a frame for `id` and `sha256` (a pointer to 32 bytes) into `buf`; `out_len` is its length. `capacity_exceeded` when it does not fit, with `out_len` set to the length the frame needs (the snprintf convention; a frame above 1024 bytes never fits anywhere); `invalid_argument` for an empty id or one containing tab or newline.",
        .gk_live_sha256 = "SHA-256 of a candidate blob (the hash a frame carries), written to `out` (32 bytes).",
        .gk_live_evaluate = "Decides whether a candidate blob would be accepted, changing nothing: registry not suspended, id known, candidate hash equal to the frame's, candidate schema equal to the registered one. The decision is stored in `out`.",
        .gk_live_apply = "`gk_live_evaluate`, then reloads the entry on `ack`. A candidate that fails validation is `reject_invalid_blob` with the reason in `gk_last_error`, and the registry is untouched.",
        .gk_live_reply = "Writes the wire reply for a `gk_live_decision` value (`ack\\n` or `reject\\t<reason>\\n`, UTF-8, no NUL) as far as it fits (a null `buf` counts as length 0) and stores its full length in `out_len`. `decision` is a plain `u32`; a value that is not a `gk_live_decision` is `invalid_argument`.",
    };
};
