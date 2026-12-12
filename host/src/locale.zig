//! The device's language settings, for choosing a game language on the first launch (docs/loc.md "Choosing the first language").
const std = @import("std");
const sdl = @import("sdl");

/// The most preferred languages kept. SDL itself reads at most about 20.
pub const max_tags = 8;
/// The longest tag kept, in bytes. A longer one is cut.
pub const max_tag_len = 24;

/// The player's languages, most preferred first, from the operating system (`SDL_GetPreferredLocales`).
/// A tag is `language` or `language_COUNTRY` (`vi`, `en_US`, `pt_BR`). On Apple systems a script stays in the language
/// (`zh-Hant_TW`).
pub const Preferred = struct {
    /// The tags, read through `get`.
    tags: [max_tags][max_tag_len]u8 = undefined,
    /// The length of each tag in `tags`.
    lens: [max_tags]u8 = @splat(0),
    /// How many tags there are, at most `max_tags`.
    count: u8 = 0,

    /// The `i`th tag, `i < count`.
    pub fn get(p: *const Preferred, i: usize) []const u8 {
        return p.tags[i][0..p.lens[i]];
    }

    /// Adds `language` and `country` as one tag, normalising the codes Java still reports in their old form.
    pub fn add(p: *Preferred, language: []const u8, country: []const u8) void {
        if (p.count == max_tags or language.len == 0) return;
        var w: std.Io.Writer = .fixed(&p.tags[p.count]);
        w.writeAll(legacy(language)) catch {};
        if (country.len != 0) w.print("_{s}", .{country}) catch {};
        p.lens[p.count] = @intCast(w.end);
        p.count += 1;
    }

    /// The index in `codes` of the game language that suits the player best, or null when none does. For each preferred tag,
    /// from the first: a code equal to the whole tag, then the code equal to its language, then any code of that language.
    /// Codes compare without case, and `-` equals `_` (`pt-BR` is `pt_BR`).
    pub fn pick(p: *const Preferred, codes: []const []const u8) ?usize {
        for (0..p.count) |i| {
            const tag = p.get(i);
            for (codes, 0..) |code, c| if (same(code, tag)) return c;
            const lang = primary(tag);
            for (codes, 0..) |code, c| if (same(code, lang)) return c;
            for (codes, 0..) |code, c| if (same(primary(code), lang)) return c;
        }
        return null;
    }
};

/// Android's Java reports Indonesian, Hebrew and Yiddish as `in`, `iw` and `ji`.
fn legacy(language: []const u8) []const u8 {
    const old = [_][2][]const u8{ .{ "in", "id" }, .{ "iw", "he" }, .{ "ji", "yi" } };
    for (old) |pair| if (std.mem.eql(u8, language, pair[0])) return pair[1];
    return language;
}

fn primary(tag: []const u8) []const u8 {
    return tag[0 .. std.mem.indexOfAny(u8, tag, "_-") orelse tag.len];
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx = if (x == '-') '_' else std.ascii.toLower(x);
        const ny = if (y == '-') '_' else std.ascii.toLower(y);
        if (nx != ny) return false;
    }
    return true;
}

/// Asks the system for the player's languages. Empty when the platform does not say. Call it once at start: it may be slow
/// (Android calls into Java), and the list changes only when the player edits the system settings. Needs no `sdl.Init`.
pub fn preferred() Preferred {
    var p: Preferred = .{};
    var n: c_int = 0;
    const list = sdl.SDL_GetPreferredLocales(&n) orelse return p;
    defer sdl.SDL_free(@ptrCast(list));
    for (0..@intCast(n)) |i| {
        const loc = list[i] orelse break;
        p.add(std.mem.span(loc.*.language), if (loc.*.country) |c| std.mem.span(c) else "");
    }
    return p;
}

/// Writes `preferred()` for `gk-ctl get locale`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const p = preferred();
    try w.writeAll("{\"preferred\":[");
    for (0..p.count) |i| try w.print("{s}\"{s}\"", .{ if (i == 0) "" else ",", p.get(i) });
    try w.writeAll("]}");
}

test "locale: SDL reads the preferred languages in order" {
    // The hint stands in for the system setting on every platform.
    try std.testing.expect(sdl.SDL_SetHint(sdl.SDL_HINT_PREFERRED_LOCALES, "vi_VN, en_US,pt"));
    defer _ = sdl.SDL_ResetHint(sdl.SDL_HINT_PREFERRED_LOCALES);
    const p = preferred();
    try std.testing.expectEqual(@as(u8, 3), p.count);
    try std.testing.expectEqualStrings("vi_VN", p.get(0));
    try std.testing.expectEqualStrings("en_US", p.get(1));
    try std.testing.expectEqualStrings("pt", p.get(2));
}

test "locale: no preferred language gives an empty list" {
    try std.testing.expect(sdl.SDL_SetHint(sdl.SDL_HINT_PREFERRED_LOCALES, " "));
    defer _ = sdl.SDL_ResetHint(sdl.SDL_HINT_PREFERRED_LOCALES);
    try std.testing.expectEqual(@as(u8, 0), preferred().count);
}

test "locale: pick maps tags to the game's codes" {
    var p: Preferred = .{};
    p.add("vi", "VN");
    p.add("en", "US");
    try std.testing.expectEqual(@as(?usize, 1), p.pick(&.{ "en", "vi" }));
    try std.testing.expectEqual(@as(?usize, 0), p.pick(&.{ "vi_VN", "vi" }));
    try std.testing.expectEqual(@as(?usize, 1), p.pick(&.{ "en", "VI-vn" }));
    // The language alone beats another country of it, and any country of it beats nothing.
    try std.testing.expectEqual(@as(?usize, 1), p.pick(&.{ "vi_XX", "vi" }));
    try std.testing.expectEqual(@as(?usize, 0), p.pick(&.{ "vi_XX", "de" }));
    // A later tag is tried only when an earlier one finds nothing.
    try std.testing.expectEqual(@as(?usize, 0), p.pick(&.{ "en", "de" }));
    try std.testing.expectEqual(@as(?usize, null), p.pick(&.{ "de", "fr" }));
    try std.testing.expectEqual(@as(?usize, null), (Preferred{}).pick(&.{"en"}));
}

test "locale: Java's old language codes and long tags" {
    var p: Preferred = .{};
    p.add("in", "ID");
    p.add("zh-Hant", "TW");
    p.add("", "XX");
    try std.testing.expectEqual(@as(u8, 2), p.count);
    try std.testing.expectEqualStrings("id_ID", p.get(0));
    try std.testing.expectEqual(@as(?usize, 0), p.pick(&.{"id"}));
    try std.testing.expectEqual(@as(?usize, 1), p.pick(&.{ "zh_CN", "zh_Hant_TW" }));
}
