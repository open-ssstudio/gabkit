const std = @import("std");

/// The longest URL `open` takes, in bytes.
pub const max_len = 2048;

/// What `open` can refuse.
pub const Error = error{
    /// Not an `http://` or `https://` URL with a host, too long, or holding a space, a control character or a byte outside ASCII.
    InvalidUrl,
    /// The system found nothing to open it with, or has no browser.
    Unavailable,
};

/// Opens a web page in the player's browser, for links such as Privacy, Terms and Support (SDL_OpenURL). Only `http` and `https` are
/// opened: the URL is data the game may have read from a file or a server, and other schemes start other apps. Percent-encode
/// anything outside ASCII. Call it from the frame thread. The game is paused by the browser coming forward, as with any app switch.
pub fn open(url: []const u8) Error!void {
    if (!valid(url)) return error.InvalidUrl;
    var buf: [max_len + 1]u8 = undefined;
    @memcpy(buf[0..url.len], url);
    buf[url.len] = 0;
    const sdl = @import("sdl");
    if (!sdl.SDL_OpenURL(@ptrCast(&buf))) return error.Unavailable;
}

/// Whether `open` accepts the URL.
pub fn valid(url: []const u8) bool {
    if (url.len > max_len) return false;
    const rest = if (startsWithNoCase(url, "https://")) url[8..] else if (startsWithNoCase(url, "http://")) url[7..] else return false;
    if (rest.len == 0 or rest[0] == '/' or rest[0] == '?' or rest[0] == '#') return false;
    for (url) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}

fn startsWithNoCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

test "only http and https URLs with a host are valid" {
    try std.testing.expect(valid("https://example.com/privacy"));
    try std.testing.expect(valid("http://example.com"));
    try std.testing.expect(valid("HTTPS://Example.com/a?b=c#d"));
    try std.testing.expect(!valid(""));
    try std.testing.expect(!valid("https://"));
    try std.testing.expect(!valid("https:///path"));
    try std.testing.expect(!valid("file:///etc/passwd"));
    try std.testing.expect(!valid("javascript:alert(1)"));
    try std.testing.expect(!valid("intent://x#Intent;scheme=a;end"));
    try std.testing.expect(!valid("mailto:a@b.c"));
    try std.testing.expect(!valid("example.com"));
    try std.testing.expect(!valid("https://example.com/a b"));
    try std.testing.expect(!valid("https://example.com/\nx"));
    try std.testing.expect(!valid("https://example.com/\x00"));
    try std.testing.expect(!valid("https://exämple.com"));
    try std.testing.expect(!valid("https://" ++ &@as([max_len]u8, @splat('a'))));
}
