//! What the host's live control and `gk-ctl` agree on, with nothing but std so the CLI can import it: the protocol
//! limits, the discovery file and the token. See docs/formats/agent-control.md.
const std = @import("std");

/// Protocol version, also the discovery file's `.version`.
pub const version = 1;
/// Longest request line in bytes, without the newline. A longer line gets an error reply and is dropped.
pub const max_line = 64 * 1024;
/// A token is 128 random bits as lower-case hex.
pub const token_len = 32;

/// `<out>/gk-ctl/<name>-<pid>.zon`: how a client finds a running game.
pub const Discovery = struct {
    version: u32 = version,
    port: u16,
    token: []const u8,
    pid: u32,
    name: []const u8,
};

pub fn writeDiscovery(w: *std.Io.Writer, d: Discovery) std.Io.Writer.Error!void {
    try std.zon.stringify.serialize(d, .{}, w);
    try w.writeByte('\n');
}

/// Results live in `arena`. An unsupported `.version` is an error too.
pub fn parseDiscovery(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: [:0]const u8) error{ OutOfMemory, ParseZon, UnsupportedVersion }!Discovery {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const d = try std.zon.parse.fromSlice(Discovery, .{ .gpa = gpa, .arena = arena, .source = source, .diagnostics = &diagnostics, .ignore_unknown_fields = true });
    if (d.version != version) return error.UnsupportedVersion;
    return d;
}

/// Compares in constant time for tokens of the right length; the length itself is not secret.
pub fn tokenEql(got: []const u8, want: []const u8) bool {
    if (got.len != token_len or want.len != token_len) return false;
    return std.crypto.timing_safe.eql([token_len]u8, got[0..token_len].*, want[0..token_len].*);
}

/// Fills `out` with 128 bits from the OS CSPRNG as hex. This is not game randomness.
pub fn newToken(io: std.Io, out: *[token_len]u8) std.Io.RandomSecureError!void {
    var bytes: [token_len / 2]u8 = undefined;
    try io.randomSecure(&bytes);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

/// `s` without a UTF-8 sequence that its end cuts in the middle: the result of a truncation that may have split one.
pub fn trimUtf8(s: []const u8) []const u8 {
    var i = s.len;
    var back: usize = 0;
    while (i > 0 and back < 3 and s[i - 1] & 0xC0 == 0x80) : (back += 1) i -= 1;
    if (i == 0) return s;
    const lead = s[i - 1];
    const want: usize = if (lead >= 0xF0) 4 else if (lead >= 0xE0) 3 else if (lead >= 0xC0) 2 else 1;
    return if (want > s.len - (i - 1)) s[0 .. i - 1] else s;
}

/// The name with every byte outside `[A-Za-z0-9_-]` replaced by `_`, cut to `buf`.
pub fn fileSafe(buf: []u8, name: []const u8) []const u8 {
    const n = @min(buf.len, name.len);
    for (buf[0..n], name[0..n]) |*d, c| d.* = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
    return buf[0..n];
}

test "a discovery file round-trips and a future version is refused" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeDiscovery(&w, .{ .port = 4021, .token = "0123456789abcdef0123456789abcdef", .pid = 77, .name = "GabKit example" });
    const text = try std.testing.allocator.dupeSentinel(u8, w.buffered(), 0);
    defer std.testing.allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = try parseDiscovery(std.testing.allocator, arena.allocator(), text);
    try std.testing.expectEqual(@as(u16, 4021), d.port);
    try std.testing.expectEqual(@as(u32, 77), d.pid);
    try std.testing.expectEqualStrings("GabKit example", d.name);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", d.token);
    try std.testing.expectError(error.UnsupportedVersion, parseDiscovery(std.testing.allocator, arena.allocator(), ".{ .version = 2, .port = 1, .token = \"x\", .pid = 1, .name = \"n\" }"));
    try std.testing.expectError(error.ParseZon, parseDiscovery(std.testing.allocator, arena.allocator(), ".{ .port = 1 }"));
}

test "tokens compare by content and length only" {
    const t = "0123456789abcdef0123456789abcdef";
    try std.testing.expect(tokenEql(t, t));
    try std.testing.expect(!tokenEql("0123456789abcdef0123456789abcdee", t));
    try std.testing.expect(!tokenEql(t[0..31], t));
    try std.testing.expect(!tokenEql("", t));
    var token: [token_len]u8 = undefined;
    try newToken(std.Io.Threaded.global_single_threaded.io(), &token);
    for (token) |c| try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c));
    var other: [token_len]u8 = undefined;
    try newToken(std.Io.Threaded.global_single_threaded.io(), &other);
    try std.testing.expect(!tokenEql(&token, &other));
}

test "a truncated UTF-8 sequence is trimmed and whole ones are kept" {
    const e = "\xc3\xa9";
    try std.testing.expectEqualStrings("ab", trimUtf8("ab"));
    try std.testing.expectEqualStrings("ab", trimUtf8("ab\xc3"));
    try std.testing.expectEqualStrings("ab" ++ e, trimUtf8("ab" ++ e));
    try std.testing.expectEqualStrings("ab", trimUtf8("ab\xe2\x82"));
    try std.testing.expectEqualStrings("ab", trimUtf8("ab\xf0\x9f\x98"));
    try std.testing.expectEqualStrings("\xe2\x82\xac", trimUtf8("\xe2\x82\xac"));
    try std.testing.expectEqualStrings("", trimUtf8("\xc3"));
    try std.testing.expectEqualStrings("", trimUtf8(""));
}

test "a game name becomes a file-safe name" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("a_b-c_d_", fileSafe(&buf, "a b-c/d.zon"));
}
