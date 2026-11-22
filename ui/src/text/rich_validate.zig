const std = @import("std");
const c = @import("text_native");
const text = @import("engine.zig");
const rich = api.rich;
const api = @import("gk_ui_text_api");
const font = @import("fonts.zig");

const compare_core = api.rich_compare;
pub const Side = compare_core.Side;
pub const Problem = compare_core.Problem;
pub const Issue = compare_core.Issue;

pub const Shaping = struct {
    engine: *text.Engine,
    style: api.StyleId,
    source_lang: []const u8 = "",
    translation_lang: []const u8 = "",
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
    return .{ .issues = result.issues, .wire = try compare_core.encodeTranslation(arena, result.source.?, result.translation.?) };
}

fn checkPair(arena: std.mem.Allocator, source: []const u8, translation: []const u8, names: rich.Names, shaping: ?Shaping) !struct {
    issues: []const Issue,
    source: ?rich.Attributed,
    translation: ?rich.Attributed,
} {
    var issues: std.ArrayList(Issue) = .empty;
    const base = try check(arena, source, names, .source, shaping, &issues);
    const target = try check(arena, translation, names, .translation, shaping, &issues);
    if (base.parsed != null and target.parsed != null) try compare_core.compare(arena, base.tokens, target.tokens, &issues);
    compare_core.sortIssues(issues.items);
    return .{ .issues = issues.items, .source = base.parsed, .translation = target.parsed };
}

fn check(arena: std.mem.Allocator, input: []const u8, names: rich.Names, side: Side, shaping: ?Shaping, issues: *std.ArrayList(Issue)) !compare_core.Checked {
    const checked = try compare_core.checkMarkup(arena, input, names, side, issues);
    const parsed = checked.parsed;
    const buffs = checked.buffers;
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
    return checked;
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
