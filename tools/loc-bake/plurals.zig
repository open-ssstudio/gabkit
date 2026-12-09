//! Which CLDR plural rules a locale code uses. The data is generated (`plural_data.zig`, see gen_plurals.py); the
//! rules themselves are evaluated by `gk_loc` (`plural.zig`).

const std = @import("std");
const loc = @import("gk_loc");
const data = @import("plural_data.zig");

/// The rules for a locale code such as `en`, `vi-VN` or `pt-PT`: the full tag first (CLDR lists `pt_PT` apart from
/// `pt`), then the language alone. Case does not matter. Null when CLDR has no rules for the language.
pub fn rulesFor(code: []const u8) ?loc.plural.Rules {
    if (find(code)) |g| return rulesOf(g);
    const end = std.mem.indexOfAny(u8, code, "-_") orelse return null;
    return if (find(code[0..end])) |g| rulesOf(g) else null;
}

fn find(code: []const u8) ?*const data.Group {
    for (&data.groups) |*g| {
        var ids = std.mem.tokenizeScalar(u8, g.locales, ' ');
        while (ids.next()) |id| if (sameId(id, code)) return g;
    }
    return null;
}

/// `_` and `-` are the same separator, and case is ignored.
fn sameId(cldr: []const u8, code: []const u8) bool {
    if (cldr.len != code.len) return false;
    for (cldr, code) |x, y| {
        const sep = (x == '_' or x == '-') and (y == '_' or y == '-');
        if (!sep and std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

fn rulesOf(g: *const data.Group) loc.plural.Rules {
    return .{ .zero = g.zero, .one = g.one, .two = g.two, .few = g.few, .many = g.many };
}

test "locale codes find their CLDR rules" {
    const t = std.testing;
    try t.expectEqualStrings("i = 1 and v = 0", rulesFor("en").?.one);
    try t.expectEqualStrings("i = 1 and v = 0", rulesFor("en-US").?.one);
    try t.expectEqualStrings("i = 1 and v = 0", rulesFor("EN_gb").?.one);
    try t.expectEqual(@as(u8, 1 << 5), rulesFor("ja").?.mask());
    try t.expectEqual(@as(u8, 1 << 5), rulesFor("vi-VN").?.mask());
    // Brazil counts 0 and 1 as `one`; Portugal only 1.
    try t.expect(!std.mem.eql(u8, rulesFor("pt-BR").?.one, rulesFor("pt-PT").?.one));
    try t.expect(rulesFor("ru").?.few.len != 0 and rulesFor("ar").?.zero.len != 0);
    try t.expect(rulesFor("xx") == null and rulesFor("") == null);
}

test "every rule in the table parses" {
    for (data.groups) |g| try std.testing.expect(rulesOf(&g).valid());
}

test "CLDR's own samples select the category CLDR says" {
    const samples = @import("plural_samples.zig");
    const cats = [_]loc.Category{ .zero, .one, .two, .few, .many, .other };
    var checked: usize = 0;
    for (samples.samples) |s| {
        const rules = rulesOf(&data.groups[s.group]);
        inline for (.{ s.integer, s.decimal }) |list| {
            var items = std.mem.tokenizeSequence(u8, list, ", ");
            while (items.next()) |item| checked += try checkSample(rules, cats[s.category], item);
        }
    }
    // The count guards against a sample parser that silently skips everything.
    try std.testing.expect(checked > 2000);
}

/// Checks one sample item (`7`, `0~15`, `0.0~1.5`); items with a compact exponent (`1c6`) or an ellipsis are skipped.
fn checkSample(rules: loc.plural.Rules, want: loc.Category, item: []const u8) !usize {
    if (std.mem.indexOfAny(u8, item, "ce\u{2026}") != null) return 0;
    const dash = std.mem.indexOfScalar(u8, item, '~');
    const lo_text = if (dash) |d| item[0..d] else item;
    const hi_text = if (dash) |d| item[d + 1 ..] else item;
    const lo = loc.plural.Operands.parse(lo_text) orelse return error.BadSample;
    const hi = loc.plural.Operands.parse(hi_text) orelse return error.BadSample;
    // Both ends show the same number of fraction digits; walk in units of the last digit.
    var n: u64 = lo.i * std.math.pow(u64, 10, lo.v) + lo.f;
    const end: u64 = hi.i * std.math.pow(u64, 10, hi.v) + hi.f;
    var count: usize = 0;
    while (n <= end) : (n += 1) {
        const scale = std.math.pow(u64, 10, lo.v);
        const o: loc.plural.Operands = .{ .i = n / scale, .v = lo.v, .f = n % scale, .t = trimmed(n % scale), .w = width(n % scale, lo.v) };
        const got = rules.select(o);
        if (got != want) {
            std.debug.print("sample {s} (n={d} v={d}) selected {s}, CLDR says {s}\n", .{ item, n, lo.v, @tagName(got), @tagName(want) });
            return error.WrongCategory;
        }
        count += 1;
    }
    return count;
}

fn trimmed(f: u64) u64 {
    var t = f;
    while (t != 0 and t % 10 == 0) t /= 10;
    return t;
}

fn width(f: u64, v: u8) u8 {
    if (f == 0) return 0;
    var w = v;
    var t = f;
    while (t % 10 == 0) : (t /= 10) w -= 1;
    return w;
}
