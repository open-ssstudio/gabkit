//! Case-insensitive fuzzy matching for the console: a subsequence score for ranked completion, and an edit distance for
//! "did you mean". No allocation; both work on fixed stack buffers.
const std = @import("std");

/// Characters after which the next one starts a word: `fog.density`, `give_gold`, `a-b`, `crates#0`.
fn isSeparator(c: u8) bool {
    return switch (c) {
        '.', '_', '-', ' ', '#', '/' => true,
        else => false,
    };
}

fn startsWord(text: []const u8, i: usize) bool {
    if (i == 0) return true;
    const prev = text[i - 1];
    return isSeparator(prev) or (std.ascii.isLower(prev) and std.ascii.isUpper(text[i]));
}

/// How well `query` matches `candidate`, or null when the query's characters do not appear in order. Higher is better.
/// An empty query matches everything with score 0. Matches that start the candidate, run together and begin words
/// score highest, and an exact match (ignoring case) beats a longer candidate that starts with the same text.
pub fn score(query: []const u8, candidate: []const u8) ?i32 {
    if (query.len == 0) return 0;
    if (query.len > candidate.len) return null;
    // The earliest end of a match, then the tightest start for that end: the window that gets scored.
    var matched: usize = 0;
    var end: usize = 0;
    for (candidate, 0..) |c, i| {
        if (std.ascii.toLower(c) != std.ascii.toLower(query[matched])) continue;
        matched += 1;
        if (matched == query.len) {
            end = i + 1;
            break;
        }
    }
    if (matched != query.len) return null;
    var start = end;
    matched = query.len;
    while (matched != 0) {
        start -= 1;
        if (std.ascii.toLower(candidate[start]) == std.ascii.toLower(query[matched - 1])) matched -= 1;
    }
    var total: i32 = 0;
    var previous: ?usize = null;
    matched = 0;
    for (start..end) |i| {
        if (matched == query.len or std.ascii.toLower(candidate[i]) != std.ascii.toLower(query[matched])) continue;
        matched += 1;
        total += 16;
        if (previous) |p| {
            total += if (p + 1 == i) 12 else -@as(i32, @intCast(@min(i - p - 1, 6)));
        }
        if (startsWord(candidate, i)) total += 10;
        previous = i;
    }
    total += if (start == 0) 24 else -@as(i32, @intCast(@min(start, 8)));
    if (candidate.len == query.len) total += 40;
    total -= @as(i32, @intCast(@min(candidate.len - query.len, 20)));
    return total;
}

const max_distance_bytes = 32;

/// The edit distance between two short strings, ignoring case, where swapping two neighbouring characters costs one.
/// Null when either is longer than 32 bytes: such text is never a typo of a command name.
pub fn distance(a: []const u8, b: []const u8) ?usize {
    if (a.len > max_distance_bytes or b.len > max_distance_bytes) return null;
    var rows: [3][max_distance_bytes + 1]usize = undefined;
    var older: usize = 0;
    var previous: usize = 1;
    var current: usize = 2;
    for (0..b.len + 1) |j| rows[previous][j] = j;
    for (1..a.len + 1) |i| {
        rows[current][0] = i;
        for (1..b.len + 1) |j| {
            const ca = std.ascii.toLower(a[i - 1]);
            const cb = std.ascii.toLower(b[j - 1]);
            const cost: usize = if (ca == cb) 0 else 1;
            var best = @min(rows[previous][j] + 1, rows[current][j - 1] + 1, rows[previous][j - 1] + cost);
            if (i > 1 and j > 1 and ca == std.ascii.toLower(b[j - 2]) and std.ascii.toLower(a[i - 2]) == cb)
                best = @min(best, rows[older][j - 2] + 1);
            rows[current][j] = best;
        }
        const rotated = older;
        older = previous;
        previous = current;
        current = rotated;
    }
    return rows[previous][b.len];
}

test "devtools console fuzzy score ranks prefixes and word starts above scattered matches" {
    const t = std.testing;
    try t.expect(score("xyz", "give") == null);
    try t.expect(score("giv", "give").? > score("giv", "forgive").?);
    try t.expect(score("gg", "give_gold").? > score("gg", "gauge").?);
    try t.expect(score("GIVE", "give").? > score("give", "give_gold").?);
    try t.expect(score("fd", "fog.density").? > score("fd", "foggy_ground").?);
    try t.expectEqual(@as(?i32, 0), score("", "anything"));
    try t.expect(score("Dens", "fog.density") != null);
}

test "devtools console fuzzy distance counts a swap as one edit and ignores case" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 0), distance("Give", "give"));
    try t.expectEqual(@as(?usize, 1), distance("gvie", "give"));
    try t.expectEqual(@as(?usize, 1), distance("givve", "give"));
    try t.expectEqual(@as(?usize, 3), distance("abc", "xyz"));
    try t.expectEqual(@as(?usize, 4), distance("", "give"));
    const long: [40]u8 = @splat('a');
    try t.expectEqual(@as(?usize, null), distance(&long, "a"));
}
