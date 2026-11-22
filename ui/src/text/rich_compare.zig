//! The part of translation validation that needs no text engine: parse each string with the strict GKRT grammar
//! and compare a translation's icons, links and arguments with its source. `rich_validate` adds shaping checks on
//! top; the localization baker (`gk-loc-bake`) uses this file alone.

const std = @import("std");
const rich = @import("rich.zig");
const wire = @import("rich_wire.zig");
const api = @import("../text_api.zig");

pub const Side = enum { source, translation };
pub const Problem = union(enum) {
    markup: rich.Reason,
    missing_token: rich.Token,
    extra_token: rich.Token,
    grapheme_boundary,
    ligature_boundary,
    font_unavailable,
    unrepresentable_size,
    shaping_failed,
};

pub const Issue = struct {
    side: Side,
    offset: usize,
    problem: Problem,

    pub fn isWarning(issue: Issue) bool {
        return switch (issue.problem) {
            .grapheme_boundary, .ligature_boundary => true,
            else => false,
        };
    }
};

pub const Checked = struct {
    tokens: []const rich.Token,
    parsed: ?rich.Attributed,
    /// The markup byte offset of each run start (parallel to the parsed runs).
    offsets: []const usize,
    buffers: rich.Buffers,
};

/// Parse one string and record parse errors and unknown names as issues. Token names borrow `input`.
pub fn checkMarkup(arena: std.mem.Allocator, input: []const u8, names: rich.Names, side: Side, issues: *std.ArrayList(Issue)) !Checked {
    const args: rich.Arguments = @splat(null);
    const capacity = try rich.Capacity.markup(input, args);
    const buffs = try capacity.alloc(arena);
    var track: rich.Tracking = .{};
    try track.tokens.ensureTotalCapacity(arena, try std.math.add(usize, capacity.depth, capacity.slots));
    try track.missing.ensureTotalCapacity(arena, capacity.depth);
    var diag: rich.Diagnostic = undefined;
    const parsed = rich.parseTracked(input, names, args, buffs, &diag, &track) catch |err| switch (err) {
        error.InvalidMarkup => blk: {
            try issues.append(arena, .{ .side = side, .offset = diag.offset, .problem = .{ .markup = diag.reason } });
            break :blk null;
        },
        error.NoSpace => return err,
    };
    for (track.missing.items) |missing| {
        try issues.append(arena, .{ .side = side, .offset = missing.offset, .problem = .{ .markup = missing.reason } });
    }
    return .{ .tokens = track.tokens.items, .parsed = parsed, .offsets = buffs.offsets.?, .buffers = buffs };
}

pub fn sortIssues(issues: []Issue) void {
    std.mem.sort(Issue, issues, {}, struct {
        fn less(_: void, a: Issue, b: Issue) bool {
            if (a.side != b.side) return a.side == .source;
            return a.offset < b.offset;
        }
    }.less);
}

pub const Pair = struct {
    issues: []const Issue,
    source: ?rich.Attributed,
    translation: ?rich.Attributed,
};

/// Check both strings and compare their icons, links and arguments. The names are not checked for existence
/// beyond what `names` holds, so callers that cannot know every icon or palette entry filter those reasons.
pub fn checkPair(arena: std.mem.Allocator, source: []const u8, translation: []const u8, names: rich.Names) !Pair {
    var issues: std.ArrayList(Issue) = .empty;
    const base = try checkMarkup(arena, source, names, .source, &issues);
    const target = try checkMarkup(arena, translation, names, .translation, &issues);
    if (base.parsed != null and target.parsed != null) try compare(arena, base.tokens, target.tokens, &issues);
    sortIssues(issues.items);
    return .{ .issues = issues.items, .source = base.parsed, .translation = target.parsed };
}

pub fn compare(arena: std.mem.Allocator, source: []const rich.Token, target: []const rich.Token, issues: *std.ArrayList(Issue)) !void {
    var counts: [3]std.StringHashMapUnmanaged(usize) = @splat(.empty);
    for (source) |token| {
        const count = try counts[@backingInt(token.kind)].getOrPut(arena, token.name);
        if (!count.found_existing) count.value_ptr.* = 0;
        count.value_ptr.* += 1;
    }
    for (target) |token| {
        const count = counts[@backingInt(token.kind)].getPtr(token.name);
        if (count != null and count.?.* > 0) {
            count.?.* -= 1;
        } else {
            try issues.append(arena, .{ .side = .translation, .offset = token.offset, .problem = .{ .extra_token = token } });
        }
    }
    // Consume the unmatched source occurrences from the end, leaving earlier copies paired.
    var i = source.len;
    while (i > 0) {
        i -= 1;
        const token = source[i];
        const count = counts[@backingInt(token.kind)].getPtr(token.name).?;
        if (count.* == 0) continue;
        count.* -= 1;
        try issues.append(arena, .{ .side = .source, .offset = token.offset, .problem = .{ .missing_token = token } });
    }
}

/// Encode a validated translation as a GKRT record whose link IDs follow the source's link order.
pub fn encodeTranslation(arena: std.mem.Allocator, source: rich.Attributed, translation: rich.Attributed) ![]const u8 {
    var template = translation;
    const source_links = source.links;
    if (source_links.len != 0) {
        var ids: std.StringHashMapUnmanaged(u16) = .empty;
        try ids.ensureTotalCapacity(arena, @intCast(source_links.len));
        for (source_links, 1..) |name, id| ids.putAssumeCapacity(name, @intCast(id));
        const styles = try arena.dupe(api.RichStyle, template.attrs.styles);
        for (styles) |*style| {
            if (style.link != 0) style.link = ids.get(template.links[style.link - 1]).?;
        }
        template.links = source_links;
        template.attrs.styles = styles;
    }
    return wire.encode(template, try arena.alloc(u8, try wire.encodedSize(template)));
}

/// Encode a single validated string as a GKRT record, for translations whose source is not at hand.
pub fn encodeAlone(arena: std.mem.Allocator, value: rich.Attributed) ![]const u8 {
    return wire.encode(value, try arena.alloc(u8, try wire.encodedSize(value)));
}
