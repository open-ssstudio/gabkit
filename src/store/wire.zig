//! The wire contract with the game server (docs/store.md "Wire contract"): request body builder and response
//! interpretation. JSON, version 1. Responses parse into a caller-provided scratch buffer; nothing allocates.

const std = @import("std");
const types = @import("types.zig");

pub const version: u32 = 1;

pub const RequestFields = struct {
    platform: types.Platform,
    package_name: []const u8,
    product_id: []const u8,
    transaction_id: []const u8,
    kind: types.ProductKind,
    origin: types.Origin,
    payload: []const u8,
};

pub fn payloadFieldName(platform: types.Platform) []const u8 {
    return switch (platform) {
        .google_play => "purchase_token",
        .app_store => "signed_transaction",
        .fake => "fake_token",
    };
}

/// Writes the validation request body into `out`. No account id is sent: the server reads the account token from the
/// signed receipt and compares it with the authenticated session.
pub fn writeRequest(out: []u8, f: RequestFields) error{BufferTooSmall}![]const u8 {
    var w = std.Io.Writer.fixed(out);
    write(&w, f) catch return error.BufferTooSmall;
    return w.buffered();
}

fn write(w: *std.Io.Writer, f: RequestFields) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("v");
    try s.write(version);
    try s.objectField("platform");
    try s.write(f.platform.wireName());
    try s.objectField("product_id");
    try s.write(f.product_id);
    try s.objectField("transaction_id");
    try s.write(f.transaction_id);
    try s.objectField("kind");
    try s.write(f.kind.wireName());
    try s.objectField("origin");
    try s.write(f.origin.wireName());
    if (f.platform == .google_play) {
        try s.objectField("package");
        try s.write(f.package_name);
    }
    try s.objectField(payloadFieldName(f.platform));
    try s.write(f.payload);
    try s.endObject();
}

pub const WireGrant = struct {
    id: []const u8,
    quantity: u32 = 1,
    expires_at_ms: ?i64 = null,
};

const WireResponse = struct {
    v: ?u32 = null,
    status: []const u8 = "",
    transaction_id: []const u8 = "",
    product_id: []const u8 = "",
    grant_id: []const u8 = "",
    already_granted: bool = false,
    entitlements: []const WireGrant = &.{},
    reason: []const u8 = "",
    retry_after_ms: ?u64 = null,
};

pub const Valid = struct {
    transaction_id: []const u8,
    product_id: []const u8,
    grant_id: []const u8,
    already_granted: bool,
    entitlements: []const WireGrant,
};

/// What a validation response means. Strings borrow from the response body or the scratch buffer.
pub const Verdict = union(enum) {
    valid: Valid,
    /// An explicit server rejection. The only way an order is ever rejected.
    invalid: types.InvalidReason,
    /// Anything else: transport failure, auth expiry, rate limit, 5xx, an unreadable or unexpected body. The hint is
    /// the server's `retry_after_ms`.
    retry: ?u64,
};

fn transient(http_status: u16) bool {
    return http_status == 0 or http_status == 401 or http_status == 408 or http_status == 425 or
        http_status == 429 or http_status >= 500;
}

/// Maps an HTTP status (0 for a transport failure) and body to a verdict. A rejection needs an explicit
/// `"status":"invalid"` from the server: a 404 from a misconfigured route or a captive portal page only retries, so a
/// paid purchase is never discarded by accident.
pub fn parseValidation(scratch: []u8, http_status: u16, body: []const u8) Verdict {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const parsed = std.json.parseFromSliceLeaky(WireResponse, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch
        return .{ .retry = null };
    // A response without the protocol version is not ours (a proxy page, a different service): retry.
    if ((parsed.v orelse 0) != version) return .{ .retry = null };
    const is_success = http_status >= 200 and http_status < 300;
    if (std.mem.eql(u8, parsed.status, "valid")) {
        if (!is_success) return .{ .retry = null };
        // A grant needs the ids it is about and the server's idempotency handle; anything less is a protocol fault.
        if (parsed.transaction_id.len == 0 or parsed.product_id.len == 0 or parsed.grant_id.len == 0)
            return .{ .retry = null };
        return .{ .valid = .{
            .transaction_id = parsed.transaction_id,
            .product_id = parsed.product_id,
            .grant_id = parsed.grant_id,
            .already_granted = parsed.already_granted,
            .entitlements = parsed.entitlements,
        } };
    }
    if (std.mem.eql(u8, parsed.status, "invalid")) {
        if (transient(http_status)) return .{ .retry = null };
        return .{ .invalid = types.InvalidReason.fromWire(parsed.reason) };
    }
    return .{ .retry = parsed.retry_after_ms };
}

const WireRevocation = struct {
    v: ?u32 = null,
    transaction_id: []const u8 = "",
    product_id: []const u8 = "",
    reason: []const u8 = "",
    entitlement_ids: []const []const u8 = &.{},
};

/// Parses the server's revocation message (docs/store.md "Refunds and revocations"). Slices borrow from `body` or
/// `scratch`.
pub fn parseRevocation(scratch: []u8, body: []const u8) error{Malformed}!types.Revocation {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const p = std.json.parseFromSliceLeaky(WireRevocation, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch
        return error.Malformed;
    if (p.v) |v| if (v != version) return error.Malformed;
    if (p.transaction_id.len == 0 and p.product_id.len == 0) return error.Malformed;
    return .{
        .transaction_id = p.transaction_id,
        .product_id = p.product_id,
        .reason = types.RevokeReason.fromWire(p.reason),
        .entitlements = p.entitlement_ids,
    };
}
