const std = @import("std");
const c = @import("text_native");
const text = @import("engine.zig");
const rich = api.rich;
const api = @import("gk_ui_text_api");
const font = @import("fonts.zig");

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

pub const Shaping = struct {
    engine: *text.Engine,
    style: api.StyleId,
    source_lang: []const u8 = "",
    translation_lang: []const u8 = "",
};

const Checked = struct {
    tokens: []const rich.Token,
    parsed: ?rich.Attributed,
};

/// Result and token names borrow the arena and input strings, respectively.
pub fn validate(arena: std.mem.Allocator, source: []const u8, translation: []const u8, names: rich.Names, shaping: ?Shaping) ![]const Issue {
    return (try checkPair(arena, source, translation, names, shaping)).issues;
}

pub const Import = struct {
    issues: []const Issue,
    wire: ?[]const u8,
};

/// Validate a translation against its source and encode it only when all errors are resolved.
pub fn importWire(arena: std.mem.Allocator, source: []const u8, translation: []const u8, names: rich.Names, shaping: ?Shaping) !Import {
    const result = try checkPair(arena, source, translation, names, shaping);
    for (result.issues) |issue| {
        if (!issue.isWarning()) return .{ .issues = result.issues, .wire = null };
    }
    const wire = api.rich_wire;
    var template = result.translation.?;
    const source_links = result.source.?.links;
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
    return .{ .issues = result.issues, .wire = try wire.encode(template, try arena.alloc(u8, try wire.encodedSize(template))) };
}

fn checkPair(arena: std.mem.Allocator, source: []const u8, translation: []const u8, names: rich.Names, shaping: ?Shaping) !struct {
    issues: []const Issue,
    source: ?rich.Attributed,
    translation: ?rich.Attributed,
} {
    var issues: std.ArrayList(Issue) = .empty;
    const base = try check(arena, source, names, .source, shaping, &issues);
    const target = try check(arena, translation, names, .translation, shaping, &issues);
    if (base.parsed != null and target.parsed != null) try compare(arena, base.tokens, target.tokens, &issues);
    std.mem.sort(Issue, issues.items, {}, struct {
        fn less(_: void, a: Issue, b: Issue) bool {
            if (a.side != b.side) return a.side == .source;
            return a.offset < b.offset;
        }
    }.less);
    return .{ .issues = issues.items, .source = base.parsed, .translation = target.parsed };
}

fn check(arena: std.mem.Allocator, input: []const u8, names: rich.Names, side: Side, shaping: ?Shaping, issues: *std.ArrayList(Issue)) !Checked {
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
    if (parsed) |data| {
        const can_shape = if (shaping) |config| try checkStyles(arena, config, data, buffs.offsets.?, side, issues) else false;
        if (data.attrs.runs.len > 1) {
            const count = data.attrs.runs[data.attrs.runs.len - 1].cp_end;
            const cps = try arena.alloc(u32, count);
            const breaks = try arena.alloc(u8, count);
            const view = std.unicode.Utf8View.initUnchecked(data.text);
            var iter = view.iterator();
            for (cps) |*cp| cp.* = iter.nextCodepoint().?;
            c.set_graphemebreaks_utf32(cps.ptr, cps.len, null, breaks.ptr);

            const interior: []const bool = if (can_shape) blk: {
                const s = shaping.?;
                const marks = try arena.alloc(bool, count);
                s.engine.markLigatureBoundaries(&.{
                    .style = s.style,
                    .lang = if (side == .source) s.source_lang else s.translation_lang,
                    .text = data.text,
                    .rich = data.attrs,
                    .max_width = null,
                }, marks) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.FontLoad, error.UnknownStyle, error.InvalidAttributes => {
                        try issues.append(arena, .{ .side = side, .offset = 0, .problem = .shaping_failed });
                        break :blk &.{};
                    },
                };
                break :blk marks;
            } else &.{};
            for (data.attrs.runs[1..], 1..) |run, i| {
                const boundary = run.cp_start;
                const previous = data.attrs.styles[data.attrs.runs[i - 1].style_id];
                const current = data.attrs.styles[run.style_id];
                if (paintEqual(previous, current)) continue;
                const problem: Problem = if (breaks[boundary - 1] != c.GRAPHEMEBREAK_BREAK)
                    .grapheme_boundary
                else if (boundary < interior.len and interior[boundary])
                    .ligature_boundary
                else
                    continue;
                try issues.append(arena, .{ .side = side, .offset = buffs.offsets.?[i], .problem = problem });
            }
        }
    }
    return .{ .tokens = track.tokens.items, .parsed = parsed };
}

fn checkStyles(arena: std.mem.Allocator, cfg: Shaping, data: rich.Attributed, offsets: []const usize, side: Side, issues: *std.ArrayList(Issue)) !bool {
    if (try styleProblem(cfg, cfg.style, 1)) |problem| {
        try issues.append(arena, .{ .side = side, .offset = 0, .problem = problem });
        return false;
    }
    const results = try arena.alloc(?Problem, data.attrs.styles.len);
    for (data.attrs.styles, results) |style, *result| {
        const id = style.font_style orelse cfg.style;
        result.* = if (id == cfg.style and style.size == 1) null else try styleProblem(cfg, id, style.size);
    }

    var valid = true;
    for (data.attrs.runs, offsets[0..data.attrs.runs.len]) |run, offset| {
        if (results[run.style_id]) |problem| {
            try issues.append(arena, .{ .side = side, .offset = offset, .problem = problem });
            valid = false;
        }
    }
    return valid;
}

fn styleProblem(cfg: Shaping, id: api.StyleId, factor: f32) !?Problem {
    const spec = cfg.engine.styleSpec(id) orelse return .font_unavailable;
    const size = spec.size * cfg.engine.text_scale * factor;
    if (!font.positive(size) or size > font.max_canvas_size) return .unrepresentable_size;
    _ = cfg.engine.fonts.first(spec) catch |err| switch (err) {
        error.FontLoad => return .font_unavailable,
        else => return err,
    };
    return null;
}

fn paintEqual(a: api.RichStyle, b: api.RichStyle) bool {
    return std.mem.eql(u8, &a.tint, &b.tint) and a.size == b.size and a.link == b.link and a.fx == b.fx and
        a.bold == b.bold and a.italic == b.italic and a.underline == b.underline and a.strike == b.strike and
        a.font_style == b.font_style;
}

fn compare(arena: std.mem.Allocator, source: []const rich.Token, target: []const rich.Token, issues: *std.ArrayList(Issue)) !void {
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
