//! LiveApply core, sans-IO: frame encode/parse and the apply decision. Transport (the dev-only loopback listener)
//! is a later layer that feeds bytes in and writes `encodeReply` out.
//!
//! Request frame: `<id>\t<sha256hex>\n`, at most 1024 bytes including the newline. `id` is the registry name of
//! the config (table name or constants name); the hash is SHA-256, lowercase hex, of the candidate blob bytes
//! the sender expects the game to apply (the game reloads from its own source, then the hash proves both sides
//! baked the same bytes).
//!
//! Reply frame: `ack\n` or `reject\t<reason>\n`.

const std = @import("std");
const foundation = @import("gk_foundation");
const blob = @import("blob.zig");
const registry = @import("registry.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_frame = 1024;

pub const Frame = struct {
    /// Slice into the parsed buffer.
    id: []const u8,
    sha256: [32]u8,
};

pub const FrameError = error{ InvalidArgument, CapacityExceeded };

/// Bytes consumed by the first complete frame in `buf` (through the newline), or null if more input is needed.
/// A frame longer than `max_frame` is `CapacityExceeded`: drop the connection.
pub fn frameEnd(buf: []const u8) error{CapacityExceeded}!?usize {
    const limit = @min(buf.len, max_frame);
    if (std.mem.indexOfScalar(u8, buf[0..limit], '\n')) |i| return i + 1;
    if (buf.len >= max_frame) return error.CapacityExceeded;
    return null;
}

/// Parses one frame; the trailing newline is optional. `id` borrows from `line`.
pub fn parseFrame(line_in: []const u8) FrameError!Frame {
    if (line_in.len > max_frame) return error.CapacityExceeded;
    const line = std.mem.trimEnd(u8, line_in, "\n");
    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.InvalidArgument;
    const id = line[0..tab];
    const hex = line[tab + 1 ..];
    if (id.len == 0 or std.mem.indexOfAny(u8, id, "\t\r\n") != null) return error.InvalidArgument;
    if (hex.len != 64) return error.InvalidArgument;
    var h: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&h, hex) catch return error.InvalidArgument;
    return .{ .id = id, .sha256 = h };
}

pub fn encodeFrame(buf: []u8, id: []const u8, sha256: [32]u8) FrameError![]const u8 {
    if (id.len == 0 or std.mem.indexOfAny(u8, id, "\t\r\n") != null) return error.InvalidArgument;
    const hex = std.fmt.bytesToHex(sha256, .lower);
    const need = id.len + 1 + hex.len + 1;
    if (need > max_frame or need > buf.len) return error.CapacityExceeded;
    @memcpy(buf[0..id.len], id);
    buf[id.len] = '\t';
    @memcpy(buf[id.len + 1 ..][0..hex.len], &hex);
    buf[need - 1] = '\n';
    return buf[0..need];
}

pub fn hashBytes(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(bytes, &out, .{});
    return out;
}

pub const RejectReason = enum {
    suspended,
    unknown_id,
    hash_mismatch,
    schema_mismatch,
    invalid_blob,
};

pub const Decision = union(enum) {
    ack,
    reject: RejectReason,
};

/// Decides without changing anything: registry not suspended, id known, candidate hash matches the frame, and the
/// candidate's schema id equals the registered one. Full structural validation happens in `apply`.
pub fn evaluate(reg: *const registry.ConfigRegistry, frame: Frame, candidate: []const u8) Decision {
    if (reg.isSuspended()) return .{ .reject = .suspended };
    const entry = reg.find(frame.id) orelse return .{ .reject = .unknown_id };
    const h = hashBytes(candidate);
    if (!std.mem.eql(u8, &h, &frame.sha256)) return .{ .reject = .hash_mismatch };
    const info = registry.peekAny(candidate) catch return .{ .reject = .invalid_blob };
    if (info.schema_id != entry.schema_id) return .{ .reject = .schema_mismatch };
    return .ack;
}

/// `evaluate`, then reloads the entry on ack. A candidate that fails full validation becomes `invalid_blob` and
/// the registry is untouched; `detail` carries the reason.
pub fn apply(reg: *registry.ConfigRegistry, frame: Frame, candidate: []const u8, detail: *foundation.ErrorDetail) Decision {
    const d = evaluate(reg, frame, candidate);
    if (d != .ack) return d;
    _ = reg.reload(frame.id, candidate, detail) catch |e| return switch (e) {
        error.SchemaMismatch => .{ .reject = .schema_mismatch },
        error.NotFound => .{ .reject = .unknown_id },
        else => .{ .reject = .invalid_blob },
    };
    return .ack;
}

pub fn encodeReply(buf: []u8, d: Decision) error{CapacityExceeded}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (d) {
        .ack => w.writeAll("ack\n") catch return error.CapacityExceeded,
        .reject => |r| w.print("reject\t{s}\n", .{@tagName(r)}) catch return error.CapacityExceeded,
    }
    return buf[0..w.end];
}

test "frames" {
    const zeros: [64]u8 = @splat('0');
    const zzs: [64]u8 = @splat('z');
    var buf: [128]u8 = undefined;
    const h = hashBytes("hello");
    const line = try encodeFrame(&buf, "units", h);
    try std.testing.expectEqual(@as(usize, 5 + 1 + 64 + 1), line.len);
    const f = try parseFrame(line);
    try std.testing.expectEqualStrings("units", f.id);
    try std.testing.expectEqualSlices(u8, &h, &f.sha256);
    try std.testing.expectEqual(@as(?usize, line.len), try frameEnd(line));
    try std.testing.expectEqual(@as(?usize, null), try frameEnd(line[0 .. line.len - 1]));
    try std.testing.expectEqual(@as(?usize, line.len), try frameEnd(buf[0..line.len]));

    try std.testing.expectError(error.InvalidArgument, parseFrame("units\tabc\n"));
    try std.testing.expectError(error.InvalidArgument, parseFrame("\t" ++ zeros ++ "\n"));
    try std.testing.expectError(error.InvalidArgument, parseFrame("units" ++ zeros));
    try std.testing.expectError(error.InvalidArgument, parseFrame("units\t" ++ zzs ++ "\n"));
    const long: [1024]u8 = @splat('a');
    try std.testing.expectError(error.CapacityExceeded, frameEnd(&long));
    try std.testing.expectError(error.CapacityExceeded, encodeFrame(&buf, &long, h));
    try std.testing.expectError(error.InvalidArgument, encodeFrame(&buf, "a\tb", h));
}

test "apply decisions" {
    const bake = @import("bake.zig");
    const Item = struct {
        pub const key = .code;
        pub const table_name = "items";
        code: u32,
        cost: u32,
    };
    const Other = struct { x: u8 };
    const a = std.testing.allocator;
    var d: foundation.ErrorDetail = .{};
    const v1 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":5}]", &d);
    defer a.free(v1);
    const v2 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":9}]", &d);
    defer a.free(v2);
    const other = try bake.bake(Other, a, "[{\"x\":1}]", &d);
    defer a.free(other);

    var reg = registry.ConfigRegistry.init(a);
    defer reg.deinit();
    try reg.register(Item, v1, &d);

    var buf: [128]u8 = undefined;
    const ok_line = try encodeFrame(&buf, "items", hashBytes(v2));
    const ok = try parseFrame(ok_line);
    try std.testing.expectEqual(Decision.ack, evaluate(&reg, ok, v2));
    try std.testing.expectEqual(Decision{ .reject = .hash_mismatch }, evaluate(&reg, ok, v1));

    var buf2: [128]u8 = undefined;
    const bad_id = try parseFrame(try encodeFrame(&buf2, "nope", hashBytes(v2)));
    try std.testing.expectEqual(Decision{ .reject = .unknown_id }, evaluate(&reg, bad_id, v2));

    var buf3: [128]u8 = undefined;
    const wrong_schema = try parseFrame(try encodeFrame(&buf3, "items", hashBytes(other)));
    try std.testing.expectEqual(Decision{ .reject = .schema_mismatch }, evaluate(&reg, wrong_schema, other));

    reg.suspendReloads();
    try std.testing.expectEqual(Decision{ .reject = .suspended }, evaluate(&reg, ok, v2));
    reg.resumeReloads();

    try std.testing.expectEqual(Decision.ack, apply(&reg, ok, v2, &d));
    try std.testing.expectEqual(@as(u32, 9), reg.get(Item).?.row(0).cost);

    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("reject\thash_mismatch\n", try encodeReply(&out, .{ .reject = .hash_mismatch }));
    try std.testing.expectEqualStrings("ack\n", try encodeReply(&out, .ack));
}
